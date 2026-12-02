import Darwin
import Foundation
import SQLite3

nonisolated enum LocalSearchFailure: LocalizedError {
    case unavailable, invalidSnapshot, database, changedSnapshot
    var errorDescription: String? {
        switch self {
        case .unavailable: "The local search index is not ready. Refresh it before searching."
        case .invalidSnapshot: "The search index did not pass verification. Retry the sync."
        case .database: "The local search index could not be read or saved."
        case .changedSnapshot: "The search index changed. Search again to refresh these results."
        }
    }
}

nonisolated struct LocalSearchIndexStatus: Sendable {
    let generation: UUID
    let count: Int
    let updatedAt: Date
}

/// Owns a separate account database. Staging never replaces accepted results until every source reaches a valid EOF.
actor LocalSearchIndex {
    private let directory: URL
    private struct Stage {
        let scope: MediaAccountScope
        let run: UUID
        let file: URL
        let database: LocalSearchDatabase
        let permit: LocalMediaSavePermit
    }

    private var stage: Stage?
    private var acceptedSources = Set<LocalSearchIndexSource>()
    init(directory: URL? = nil) {
        self.directory = directory ?? URL.applicationSupportDirectory.appending(path: "Remmich/LibraryIndex/Accounts", directoryHint: .isDirectory)
    }

    private func file(_ scope: MediaAccountScope) -> URL {
        directory.appending(path: scope.cacheNamespace, directoryHint: .isDirectory).appending(path: "search.sqlite")
    }

    private func current(_ permit: LocalMediaSavePermit) throws {
        guard try permit.writeIfCurrent({}) else { throw CancellationError() }
    }

    private func owned(_ run: UUID) throws -> Stage {
        try Task.checkCancellation()
        guard let stage, stage.run == run else { throw CancellationError() }
        try current(stage.permit); return stage
    }

    #if DEBUG
        /// Explicit device-cohort IDs may use a fresh, same-owner official asset response.
        /// This never inserts into or certifies the canonical timeline index.
        nonisolated static func acceptanceAssetSummary(_ data: Data, id: UUID, ownerID: UUID, kind: TimelineMediaKind) throws -> TimelineAssetSummary {
            guard let item = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  item["isOffline"] as? Bool == false else { throw LocalSearchFailure.invalidSnapshot }
            let summary = try LocalSearchRecord(item).summary
            guard UUID(uuidString: summary.id) == id, UUID(uuidString: summary.ownerID) == ownerID,
                  [TimelineMediaKind.image, .video].contains(kind), summary.mediaKind == kind else { throw LocalSearchFailure.invalidSnapshot }
            return summary
        }
    #endif

    func begin(scope: MediaAccountScope, run: UUID, permit: LocalMediaSavePermit) throws {
        try Task.checkCancellation(); try current(permit)
        guard AccountStorageLayout.isValidNamespace(scope.cacheNamespace) else { throw LocalSearchFailure.invalidSnapshot }
        if let old = stage {
            stage = nil; try? FileManager.default.removeItem(at: old.file)
        }
        if FileManager.default.fileExists(atPath: file(scope).path) {
            _ = try status(LocalSearchDatabase(file(scope), create: false))
        }
        let accepted = file(scope), staging = accepted.deletingLastPathComponent().appending(path: "search-staging-\(run.uuidString).sqlite")
        var db: LocalSearchDatabase?
        guard try permit.writeIfCurrent({
            try FileManager.default.createDirectory(at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)
            db = try LocalSearchDatabase(staging, create: true)
        }), let db else { throw CancellationError() }
        acceptedSources = []
        stage = Stage(scope: scope, run: run, file: staging, database: db, permit: permit)
        try db.execute("CREATE TABLE assets(id TEXT PRIMARY KEY NOT NULL,doc TEXT NOT NULL,summary TEXT NOT NULL,capture REAL NOT NULL,captureWall REAL NOT NULL,exposureSeconds REAL,ocr TEXT NOT NULL DEFAULT '',albumCount INTEGER NOT NULL DEFAULT 0); CREATE TABLE tags(id TEXT PRIMARY KEY,value TEXT NOT NULL); CREATE TABLE relations(kind TEXT NOT NULL,id TEXT PRIMARY KEY,asset TEXT NOT NULL,text TEXT NOT NULL); CREATE TABLE status(generation TEXT NOT NULL,count INTEGER NOT NULL,updated REAL NOT NULL);")
    }

    /// Returns IDs only to the in-process cursor validator; these are never logged.
    func appendMetadata(_ data: Data, run: UUID) throws -> [String] {
        let s = try owned(run)
        guard let page = try JSONSerialization.jsonObject(with: data) as? [String: Any], let assets = page["assets"] as? [String: Any], let items = assets["items"] as? [[String: Any]], items.count <= 1000 else { throw LocalSearchFailure.invalidSnapshot }
        var ids: [String] = []
        try s.database.execute("BEGIN IMMEDIATE")
        do {
            for item in items {
                try Task.checkCancellation()
                let record = try LocalSearchRecord(item)
                try s.database.execute("INSERT INTO assets(id,doc,summary,capture,captureWall,exposureSeconds) VALUES(?,?,?,CAST(? AS REAL),CAST(? AS REAL),CAST(? AS REAL))", [record.summary.id, record.document, String(decoding: JSONEncoder().encode(record.summary), as: UTF8.self), String(record.summary.capturedAt.timeIntervalSince1970), String(record.captureWall.timeIntervalSince1970), record.exposureSeconds.map { String($0) }])
                ids.append(record.summary.id)
            }
            try current(s.permit); try s.database.execute("COMMIT")
        } catch { try? s.database.execute("ROLLBACK"); throw error }
        return ids
    }

    func appendTags(_ data: Data, run: UUID) throws -> [String] {
        let s = try owned(run)
        guard let tags = try JSONSerialization.jsonObject(with: data) as? [[String: Any]], tags.count <= 100_000 else { throw LocalSearchFailure.invalidSnapshot }
        var ids: [String] = []
        for tag in tags {
            guard let id = tag["id"] as? String, UUID(uuidString: id) != nil, let value = tag["value"] as? String else { throw LocalSearchFailure.invalidSnapshot }
            try s.database.execute("INSERT INTO tags(id,value) VALUES(?,?)", [id.lowercased(), value]); ids.append(id.lowercased())
        }
        return ids
    }

    /// Upserts/deletes follow stream order, including deletes; only a valid terminal frame allows publication.
    func appendRelations(_ events: [LocalSearchRelation], run: UUID) throws {
        let s = try owned(run); try s.database.execute("BEGIN IMMEDIATE")
        do {
            for event in events {
                if event.deleted {
                    try s.database.execute("DELETE FROM relations WHERE id=?", [event.key])
                } else {
                    try s.database.execute("INSERT INTO relations(kind,id,asset,text) VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET asset=excluded.asset,text=excluded.text", [event.kind, event.key, event.assetID, event.text])
                }
            }
            try current(s.permit); try s.database.execute("COMMIT")
        } catch { try? s.database.execute("ROLLBACK"); throw error }
    }

    /// Restart only the incomplete OCR source; accepted metadata and album/tag flags stay staged.
    func resetOCRRelations(run: UUID) throws {
        let s = try owned(run)
        try current(s.permit)
        try s.database.execute("DELETE FROM relations WHERE kind='ocr'")
        acceptedSources.remove(.relations)
    }

    func acceptSource(_ source: LocalSearchIndexSource, run: UUID) throws {
        _ = try owned(run); acceptedSources.insert(source)
    }

    func publish(run: UUID) throws -> LocalSearchIndexStatus {
        guard acceptedSources == Set(LocalSearchIndexSource.allCases) else { throw LocalSearchFailure.invalidSnapshot }
        var s: Stage? = try owned(run)
        guard let scope = s?.scope, let path = s?.file, let permit = s?.permit else { throw CancellationError() }
        let generation = UUID(), updated = Date()
        try s!.database.execute("CREATE INDEX relations_asset ON relations(asset,kind); UPDATE assets SET ocr=coalesce((SELECT group_concat(text,' ') FROM relations WHERE asset=assets.id AND kind='ocr'),''); UPDATE assets SET albumCount=(SELECT count(*) FROM relations WHERE asset=assets.id AND kind='album'); CREATE INDEX capture_sort ON assets(capture DESC,id); ")
        let count = try Int(s!.database.rows("SELECT count(*) FROM assets").first?.first ?? "") ?? 0
        try s!.database.execute("INSERT INTO status(generation,count,updated) VALUES(?,CAST(? AS INTEGER),CAST(? AS REAL))", [generation.uuidString, String(count), String(updated.timeIntervalSince1970)])
        try current(permit); try Task.checkCancellation()
        stage = nil; s = nil // close SQLite before atomically replacing its single-file accepted database
        guard try permit.writeIfCurrent({ guard rename(path.path, file(scope).path) == 0 else { throw LocalSearchFailure.database } }) else { throw CancellationError() }
        return .init(generation: generation, count: count, updatedAt: updated)
    }

    func abort(run: UUID) {
        guard let s = stage, s.run == run else { return }
        stage = nil; try? FileManager.default.removeItem(at: s.file)
    }

    func status(scope: MediaAccountScope, permit: LocalMediaSavePermit) throws -> LocalSearchIndexStatus? {
        try current(permit)
        guard FileManager.default.fileExists(atPath: file(scope).path) else { return nil }
        let db = try LocalSearchDatabase(file(scope), create: false)
        return try status(db)
    }

    private func status(_ db: LocalSearchDatabase) throws -> LocalSearchIndexStatus {
        guard try db.rows("PRAGMA user_version").first?.first == "1" else { throw LocalSearchFailure.invalidSnapshot }
        let rows = try db.rows("SELECT generation,count,updated FROM status")
        guard rows.count == 1, rows[0].count == 3, let gen = UUID(uuidString: rows[0][0]), let count = Int(rows[0][1]), count >= 0, let seconds = Double(rows[0][2]), seconds.isFinite else { throw LocalSearchFailure.invalidSnapshot }
        return .init(generation: gen, count: count, updatedAt: Date(timeIntervalSince1970: seconds))
    }

    func search(_ query: NativeSearchQuery, continuation: NativeSearchContinuation?, scope: MediaAccountScope, permit: LocalMediaSavePermit) throws -> NativeSearchPage {
        try Task.checkCancellation(); try current(permit)
        guard FileManager.default.fileExists(atPath: file(scope).path) else { throw LocalSearchFailure.unavailable }
        let db = try LocalSearchDatabase(file(scope), create: false), accepted = try status(db)
        var offset = 0
        if let continuation {
            guard case let .cursor(token) = continuation else { throw LocalSearchFailure.changedSnapshot }
            let parts = token.split(separator: ":")
            guard parts.count == 3, parts[0] == "local", parts[1] == Substring(accepted.generation.uuidString), let next = Int(parts[2]), next >= 0 else { throw LocalSearchFailure.changedSnapshot }
            offset = next
        }
        let tags = try db.rows("SELECT id,value FROM tags")
        let paths = Dictionary(uniqueKeysWithValues: tags.map { ($0[0], $0[1]) })
        let sql = try LocalSearchSQL(query, tagPaths: paths)
        let rows = try db.rows("SELECT summary FROM assets WHERE \(sql.predicate) ORDER BY capture DESC,id LIMIT 101 OFFSET ?", sql.arguments + [String(offset)])
        let assets = try rows.prefix(100).map { try JSONDecoder().decode(TimelineAssetSummary.self, from: Data($0[0].utf8)) }
        try current(permit); try Task.checkCancellation()
        return .init(assets: assets, continuation: rows.count > 100 ? .cursor("local:\(accepted.generation.uuidString):\(offset + 100)") : nil)
    }
}

nonisolated enum LocalSearchIndexSource: CaseIterable, Hashable, Sendable { case timeline, archive, tags, relations }

nonisolated struct LocalSearchRelation: Sendable {
    let kind: String
    let key: String
    let assetID: String
    let text: String
    let deleted: Bool
}

private nonisolated struct LocalSearchRecord {
    let document: String
    let summary: TimelineAssetSummary
    let captureWall: Date
    let exposureSeconds: Double?
    init(_ item: [String: Any]) throws {
        func date(_ key: String) throws -> Date {
            guard let value = item[key] as? String, let result = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value)) ?? (try? Date.ISO8601FormatStyle().parse(value)) else { throw LocalSearchFailure.invalidSnapshot }
            return result
        }
        guard let id = item["id"] as? String, UUID(uuidString: id) != nil, let owner = item["ownerId"] as? String, UUID(uuidString: owner) != nil,
              let type = item["type"] as? String, ["IMAGE", "VIDEO", "AUDIO", "OTHER"].contains(type), let favorite = item["isFavorite"] as? Bool,
              let visibility = item["visibility"] as? String, ["timeline", "archive"].contains(visibility), item["isTrashed"] as? Bool == false,
              item["originalFileName"] is String, item["originalPath"] is String, item["people"] is [[String: Any]] else { throw LocalSearchFailure.invalidSnapshot }
        let captured = try date("fileCreatedAt"), created = try date("createdAt"); captureWall = try date("localDateTime")
        let exif = item["exifInfo"] as? [String: Any]
        let width = (item["width"] as? NSNumber)?.doubleValue ?? 1, height = (item["height"] as? NSNumber)?.doubleValue ?? 1
        let kind: TimelineMediaKind = switch type { case "IMAGE":.image;case "VIDEO":.video;case "AUDIO":.audio;default:.other }
        summary = .init(id: id.lowercased(), ownerID: owner, capturedAt: captured, uploadedAt: created, localOffsetHours: captureWall.timeIntervalSince(captured) / 3600, mediaKind: kind, durationMilliseconds: (item["duration"] as? NSNumber)?.intValue, aspectRatio: max(1, width) / max(1, height), isFavorite: favorite, visibility: visibility == "archive" ? .archive : .timeline, livePhotoVideoID: item["livePhotoVideoId"] as? String, stack: nil, projectionType: exif?["projectionType"] as? String, thumbhash: item["thumbhash"] as? String, thumbnailRevision: max(created, captured), place: TimelinePlace(city: exif?["city"] as? String, country: exif?["country"] as? String))
        document = try String(decoding: JSONSerialization.data(withJSONObject: item, options: [.sortedKeys]), as: UTF8.self)
        let exposure = exif?["exposureTime"]
        if let value = exposure as? NSNumber {
            exposureSeconds = value.doubleValue
        } else if let value = exposure as? String {
            let parts = value.split(separator: "/").compactMap { Double($0) }
            exposureSeconds = parts.count == 2 && parts[1] > 0 ? parts[0] / parts[1] : Double(value)
        } else {
            exposureSeconds = nil
        }
    }
}

/// Actor-confined synchronous SQLite handle. No connection escapes LocalSearchIndex.
private final nonisolated class LocalSearchDatabase {
    private var handle: OpaquePointer?
    init(_ file: URL, create: Bool) throws {
        let flags = create ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX : SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(file.path, &handle, flags, nil) == SQLITE_OK else { sqlite3_close(handle); handle = nil; throw LocalSearchFailure.database }
        sqlite3_busy_timeout(handle, 3000)
        if create {
            try execute("PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL; PRAGMA user_version=1;")
        }
    }

    deinit { sqlite3_close(handle) }
    func execute(_ sql: String, _ args: [String?] = []) throws {
        if args.isEmpty {
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw LocalSearchFailure.database }; return
        }
        let statement = try prepare(sql, args); defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw LocalSearchFailure.database }
    }

    func rows(_ sql: String, _ args: [String] = []) throws -> [[String]] {
        let statement = try prepare(sql, args.map { Optional($0) }); defer { sqlite3_finalize(statement) }
        var result: [[String]] = []
        while true {
            try Task.checkCancellation()
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE {
                return result
            }
            guard code == SQLITE_ROW else { throw LocalSearchFailure.database }
            result.append((0 ..< sqlite3_column_count(statement)).map { index in sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "" })
        }
    }

    private func prepare(_ sql: String, _ args: [String?]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw LocalSearchFailure.database }
        guard Int(sqlite3_bind_parameter_count(statement)) == args.count else { sqlite3_finalize(statement); throw LocalSearchFailure.database }
        for (index, arg) in args.enumerated() {
            let code: Int32 = if let arg {
                arg.withCString { sqlite3_bind_text(statement, Int32(index + 1), $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            } else {
                sqlite3_bind_null(statement, Int32(index + 1))
            }
            guard code == SQLITE_OK else { sqlite3_finalize(statement); throw LocalSearchFailure.database }
        }
        return statement
    }
}
