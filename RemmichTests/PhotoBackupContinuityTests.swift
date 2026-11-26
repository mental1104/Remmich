import Foundation
import SQLite3
import Testing
@testable import Remmich

@Suite("Official backup continuity")
struct PhotoBackupContinuityTests {
    @Test(arguments: [false, true]) @MainActor func cachedHashesDoNotAuthorizeHistoricalReupload(_ newAlreadyOnServer: Bool) async throws {
        let hash = Data(repeating: 5, count: 20).base64EncodedString()
        let exchange = ChecksumLookupExchange(method: "POST", path: "assets/bulk-upload-check", status: 200, json: "", responseJSON: { request in
            let body = try #require(request.body)
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: [[String: String]]])
            let items = try #require(object["assets"])
            #expect(items.count == 1)
            #expect(items[0]["checksum"] == String(repeating: "05", count: 20))
            let id = try #require(items[0]["id"])
            return "{\"results\":[{\"id\":\"\(id)\",\"action\":\"reject\",\"reason\":\"duplicate\",\"assetId\":\"10000000-0000-4000-8000-000000000001\",\"isTrashed\":false}]}"
        })
        let complete = #"{"type":"SyncCompleteV1","data":{},"ack":"SyncCompleteV1|11111111-1111-4111-8111-111111111111"}"# + "\n"
        let existing = #"{"type":"AssetMetadataV1","data":{"assetId":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","key":"mobile-app","value":{"iCloudId":"cloud-new"}},"ack":"AssetMetadataV1|22222222-2222-4222-8222-222222222222"}"# + "\n"
        let http = ChecksumLookupHTTPFixture(exchanges: [exchange,
                                                         .init(method: "GET", path: "sync/ack", status: 200, json: "[]"),
                                                         .init(method: "POST", path: "sync/stream", status: 200, json: (newAlreadyOnServer ? existing : "") + complete, contentType: "application/jsonlines+json")])
        defer { http.close() }
        let scope = try #require(http.manager.backupScope)
        let root = FileManager.default.temporaryDirectory.appending(path: "Continuity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "official.sqlite")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try makeExport(url, owner: scope.userID, hash: hash)
        let store = PhotoBackupHistoryStore(directory: root.appending(path: "history"))
        let baseline = try await store.importExport(url, scope: scope, adoptedAt: Date(timeIntervalSince1970: 200))
        #expect(baseline.records.count == 1)
        #expect(baseline.records[0].checksum == hash)
        let sources = ["old", "old-gap", "new", "changed"].map { id in
            PhotoBackupSource(localID: id, modifiedAt: Date(timeIntervalSince1970: id == "old" ? 100 : 300), kind: .photo)
        }
        let reader = PhotoKitLocalPhotoMetadataReader(assets: { ids in
            ids.map { id in snapshot(id, modified: id == "old" ? 100 : 300, created: id == "new" ? 300 : 50) }
        }, cloudIDs: { ids in Dictionary(uniqueKeysWithValues: ids.map { ($0, LocalPhotoCloudIdentity.resolved("cloud-" + $0)) }) })
        let checker = PhotoBackupContinuityChecker(historyStore: store, reader: reader)
        let client = try #require(http.manager.client)
        let result = try await checker.decisions(for: sources, scope: scope, client: client, check: {})
        #expect(result[sources[0]] == .existing)
        #expect(result[sources[1]] == .review)
        #expect(result[sources[2]] == (newAlreadyOnServer ? .review : .uploadNew))
        #expect(result[sources[3]] == .review)
        var journal = PhotoBackupJournal(namespace: scope.cacheNamespace)
        try journal.enqueue(sources)
        try journal.applyContinuityDecisions(result)
        #expect(journal.jobs.map(\.stage) == [.existing, .failed, newAlreadyOnServer ? .failed : .queued, .failed])
        #expect(journal.jobs.allSatisfy { $0.attempts == 0 })
        #expect(journal.jobs[0].primaryAssetID == nil) // No fabricated upload receipt.
        #expect(await http.script.requests().count == 3) // Metadata and cached hash only; no asset/media POST.
        let before = try Data(contentsOf: url)
        let imported = try await store.importExport(url, scope: scope)
        #expect(imported.records.count == 1)
        #expect(try Data(contentsOf: url) == before)
    }

    @Test @MainActor func rejectsOtherAccountsAndMissingBaseline() async throws {
        let http = ChecksumLookupHTTPFixture(exchanges: [])
        defer { http.close() }
        let scope = try #require(http.manager.backupScope)
        let root = FileManager.default.temporaryDirectory.appending(path: "ContinuityReject-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "official.sqlite")
        try makeExport(file, owner: "different-account", hash: Data(repeating: 1, count: 20).base64EncodedString())
        let store = PhotoBackupHistoryStore(directory: root.appending(path: "history"))
        await #expect(throws: PhotoBackupContinuityError.self) { try await store.importExport(file, scope: scope) }
        let client = try #require(http.manager.client)
        let checker = PhotoBackupContinuityChecker(historyStore: store)
        await #expect(throws: PhotoBackupContinuityError.self) { try await checker.decisions(for: [], scope: scope, client: client, check: {}) }
        #expect(await http.script.requests().isEmpty)
    }

    @Test func unknownAttemptsStayHeldEvenWhenNewDecisionWasSupplied() throws {
        let source = PhotoBackupSource(localID: "unknown", modifiedAt: Date(), kind: .photo)
        var journal = PhotoBackupJournal(namespace: "fixture")
        try journal.enqueue([source])
        let id = try #require(journal.jobs.first?.id)
        try journal.update(id) { try $0.begin(); $0.pause(); $0.queueForVerification() }
        try journal.applyContinuityDecisions([source: .uploadNew])
        #expect(journal.jobs.first?.stage == .failed)
        #expect(journal.jobs.first?.failure == .historyNeedsReview)
    }

    @Test(arguments: ["accept", "trashed", "failure", "cancelled"])
    @MainActor func neverTreatsAbsentUnknownOrCancelledChecksAsUploadPermission(_ mode: String) async throws {
        let exchange = ChecksumLookupExchange(method: "POST", path: "assets/bulk-upload-check", status: mode == "failure" ? 503 : 200, json: "{}", responseJSON: { request in
            let body = try #require(request.body)
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: [[String: String]]])
            let id = try #require(object["assets"]?.first?["id"])
            if mode == "trashed" {
                return "{\"results\":[{\"id\":\"\(id)\",\"action\":\"reject\",\"reason\":\"duplicate\",\"assetId\":\"10000000-0000-4000-8000-000000000001\",\"isTrashed\":true}]}"
            }
            return "{\"results\":[{\"id\":\"\(id)\",\"action\":\"accept\"}]}"
        })
        let http = ChecksumLookupHTTPFixture(exchanges: [exchange]); defer { http.close() }
        let scope = try #require(http.manager.backupScope), client = try #require(http.manager.client)
        let root = FileManager.default.temporaryDirectory.appending(path: "ContinuityHeld-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appending(path: "export.sqlite")
        try makeExport(url, owner: scope.userID, hash: Data(repeating: 2, count: 20).base64EncodedString())
        let store = PhotoBackupHistoryStore(directory: root.appending(path: "history"))
        _ = try await store.importExport(url, scope: scope)
        let source = PhotoBackupSource(localID: "old", modifiedAt: Date(timeIntervalSince1970: 100), kind: .photo)
        let reader = PhotoKitLocalPhotoMetadataReader(assets: { _ in [snapshot("old", modified: 100, created: 50)] }, cloudIDs: { _ in [:] })
        let checker = PhotoBackupContinuityChecker(historyStore: store, reader: reader)
        if mode == "failure" || mode == "cancelled" {
            await #expect(throws: (any Error).self) {
                try await checker.decisions(for: [source], scope: scope, client: client, check: {
                    if mode == "cancelled" {
                        throw CancellationError()
                    }
                })
            }
        } else {
            let result = try await checker.decisions(for: [source], scope: scope, client: client, check: {})
            #expect(result[source] == .review)
        }
    }
}

private func makeExport(_ url: URL, owner: String, hash: String) throws {
    var db: OpaquePointer?
    try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    // Values are synthetic fixed test data, never user input.
    let sql = """
    CREATE TABLE auth_user_entity(id TEXT);
    INSERT INTO auth_user_entity VALUES('\(owner)');
    CREATE TABLE local_asset_entity(id TEXT,i_cloud_id TEXT,checksum TEXT,updated_at TEXT,created_at TEXT,type INTEGER,width INTEGER,height INTEGER);
    INSERT INTO local_asset_entity VALUES('old','cloud-old','\(hash)','1970-01-01T00:01:40.000Z','1970-01-01T00:00:50.000Z',1,400,300);
    CREATE TABLE remote_asset_entity(id TEXT,checksum TEXT,owner_id TEXT,deleted_at TEXT);
    CREATE TABLE remote_asset_cloud_id_entity(asset_id TEXT,cloud_id TEXT);
    """
    try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
}

private func snapshot(_ id: String, modified: Double, created: Double) -> LocalPhotoSnapshot {
    .init(identity: .init(localIdentifier: id, modificationDate: Date(timeIntervalSince1970: modified), mediaKind: .image),
          creationDate: Date(timeIntervalSince1970: created), adjustmentTime: nil, hasAdjustments: false, latitude: nil, longitude: nil,
          pixelWidth: 400, pixelHeight: 300, duration: 0, mediaSubtypes: 0, resources: [], cloudIdentity: .unavailable)
}
