import Foundation
import SQLite3

/// Copies only identifiers, cached digests and version metadata, never auth/settings/media.
/// Source is immutable/read-only and scanned without indexes: the user's export has broken indexes.
actor PhotoBackupHistoryStore {
    private let directory: URL
    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Remmich/BackupHistory", directoryHint: .isDirectory)
    }

    func load(scope: MediaAccountScope) throws -> PhotoBackupHistory? {
        let file = file(scope)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let history = try JSONDecoder().decode(PhotoBackupHistory.self, from: Data(contentsOf: file))
        guard history.version == 1, history.namespace == scope.cacheNamespace, history.adoptedAt.timeIntervalSince1970.isFinite else {
            throw PhotoBackupContinuityError.invalidExport
        }
        return history
    }

    func importExport(_ url: URL, scope: MediaAccountScope, adoptedAt: Date = Date()) throws -> PhotoBackupHistory {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        // Do not read an active database without its WAL. The supported input is an exported snapshot.
        guard !FileManager.default.fileExists(atPath: url.path + "-wal") else { throw PhotoBackupContinuityError.invalidExport }
        let history = try Self.readExport(url, scope: scope, adoptedAt: adoptedAt)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(history)
        try data.write(to: file(scope), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file(scope).path)
        return history
    }

    private func file(_ scope: MediaAccountScope) -> URL {
        directory.appending(path: scope.cacheNamespace + ".json")
    }

    static func readExport(_ url: URL, scope: MediaAccountScope, adoptedAt: Date) throws -> PhotoBackupHistory {
        var db: OpaquePointer?
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.queryItems = [.init(name: "mode", value: "ro"), .init(name: "immutable", value: "1")]
        guard sqlite3_open_v2(components.string!, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db
        else {
            if let db {
                sqlite3_close(db)
            }; throw PhotoBackupContinuityError.invalidExport
        }
        defer { sqlite3_close(db) }
        func rows(_ sql: String, _ visit: (OpaquePointer) throws -> Void) throws {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw PhotoBackupContinuityError.invalidExport }
            defer { sqlite3_finalize(statement) }
            while true {
                try Task.checkCancellation()
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE {
                    break
                }
                guard status == SQLITE_ROW else { throw PhotoBackupContinuityError.invalidExport }
                try visit(statement)
            }
        }
        func text(_ s: OpaquePointer, _ column: Int32) -> String? {
            guard sqlite3_column_type(s, column) == SQLITE_TEXT, let bytes = sqlite3_column_text(s, column) else { return nil }
            return String(cString: bytes)
        }
        func date(_ s: OpaquePointer, _ column: Int32) -> Date? {
            guard let value = text(s, column) else { return nil }
            return try? Date.ISO8601FormatStyle(includingFractionalSeconds: value.contains(".")).parse(value)
        }
        var accounts: [String] = []
        try rows("SELECT id FROM auth_user_entity NOT INDEXED") {
            s in if let id = text(s, 0) {
                accounts.append(id)
            }
        }
        guard accounts.count == 1, accounts[0].lowercased() == scope.userID.lowercased() else { throw PhotoBackupContinuityError.wrongAccount }
        struct Remote { let hash: String; let owner: String }
        var remote: [String: Remote] = [:]
        try rows("SELECT id,checksum,owner_id,deleted_at FROM remote_asset_entity NOT INDEXED") { s in
            if let id = text(s, 0), let hash = text(s, 1), let owner = text(s, 2),
               owner.lowercased() == scope.userID.lowercased(), sqlite3_column_type(s, 3) == SQLITE_NULL
            {
                guard remote[id] == nil else { throw PhotoBackupContinuityError.invalidExport }
                remote[id] = .init(hash: hash, owner: owner)
            }
        }
        var cloud: [String: Set<String>] = [:]
        try rows("SELECT asset_id,cloud_id FROM remote_asset_cloud_id_entity NOT INDEXED") { s in
            if let id = text(s, 0), remote[id] != nil, let key = text(s, 1), !key.isEmpty {
                cloud[key, default: []].insert(id)
            }
        }
        var records: [PhotoBackupHistory.Record] = []
        var localIDs: Set<String> = []
        try rows("SELECT id,i_cloud_id,checksum,updated_at,created_at,type,width,height FROM local_asset_entity NOT INDEXED") { s in
            guard let id = text(s, 0), !id.isEmpty, localIDs.insert(id).inserted,
                  let modified = date(s, 3), let created = date(s, 4) else { throw PhotoBackupContinuityError.invalidExport }
            let cloudID = text(s, 1), checksum = text(s, 2)
            let candidates = cloudID.flatMap { cloud[$0] } ?? []
            let conflict = candidates.count > 1 || candidates.contains { remote[$0]?.hash != checksum }
            records.append(.init(localID: id, cloudID: cloudID, checksum: checksum, modified: modified, created: created,
                                 type: Int(sqlite3_column_int(s, 5)), width: Int(sqlite3_column_int(s, 6)), height: Int(sqlite3_column_int(s, 7)), conflict: conflict))
        }
        guard !records.isEmpty else { throw PhotoBackupContinuityError.invalidExport }
        var warning = false
        try rows("PRAGMA quick_check(1)") { s in warning = warning || text(s, 0) != "ok" }
        return .init(version: 1, namespace: scope.cacheNamespace, adoptedAt: adoptedAt, records: records, indexWarning: warning)
    }
}
