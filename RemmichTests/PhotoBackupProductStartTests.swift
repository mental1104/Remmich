import Foundation
import Photos
import SQLite3
import Testing
@testable import Remmich

@Suite("Backup product start")
struct PhotoBackupProductStartTests {
    @Test func safeScanKeepsFailuresUnknownsCancelledAndCompletedSeparate() throws {
        let sources = ["failed", "unknown", "cancelled", "completed", "safe"].map {
            PhotoBackupSource(localID: $0, modifiedAt: nil, kind: .photo)
        }
        var journal = PhotoBackupJournal(namespace: "synthetic")
        try journal.enqueue(sources)
        let ids = journal.jobs.map(\.id)
        try journal.update(ids[0]) { $0.fail(.network) } // Even a failure before export must stay a failure.
        try journal.update(ids[1]) { try $0.begin(); $0.pause() }
        try journal.update(ids[2]) { $0.cancel() }
        try journal.update(ids[3]) { try $0.begin(); try $0.exported(); try $0.recordPrimary(UUID(), duplicate: false); try $0.confirmVerifiedReceipt() }
        let fresh = PhotoBackupSource(localID: "fresh", modifiedAt: nil, kind: .photo)
        let changedUnknown = PhotoBackupSource(localID: "unknown", modifiedAt: Date(), kind: .photo)
        let scan = try PhotoBackupAlbumSelection(included: ["all"], excluded: []).scan([
            .init(id: "all", assets: (sources.filter { $0.localID != "unknown" } + [fresh, changedUnknown]).map { .init(source: $0, capturedAt: nil) }),
        ])
        try journal.applySafeAlbumScan(scan, allowCloud: false)
        #expect(journal.jobs.map(\.stage) == [.failed, .paused, .cancelled, .completed, .queued, .queued])
        #expect(journal.jobs[0].failure == .network)
        #expect(journal.jobs[1].attempts == 1)
        #expect(journal.jobs.last?.source == fresh)
        #expect(PhotoBackupUnattemptedSummary(jobs: journal.jobs).eligibleJobIDs.count == 2)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["scanner-failure", "save-failure", "account-change", "cancelled", "automatic", "success", "selected-retry", "excluded-retry"])
    @MainActor func startsOnlyAfterVerifiedScanAndRetainedOwnership(_ mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ProductStart-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteLibraryIndexStore(databaseURL: root.appending(path: "index.sqlite"))
        let endpoint = try #require(URL(string: "https://product-start-\(UUID().uuidString.lowercased()).invalid/api"))
        let session = AccountSession(apiURL: endpoint, accessToken: "synthetic", userID: "fixture", userEmail: "fixture@example.invalid", name: "Fixture", isAdmin: false, serverVersion: .init(major: 3, minor: 4, patch: 2, prerelease: nil))
        let scope = MediaAccountScope(session: session)
        try await store.prepare(scope: scope)
        let source = PhotoBackupSource(localID: "safe", modifiedAt: nil, kind: .photo)
        var journal = PhotoBackupJournal(namespace: scope.cacheNamespace)
        let selection = try PhotoBackupAlbumSelection(included: ["all"], excluded: mode == "excluded-retry" ? ["exclude"] : [])
        let initial: [PhotoBackupAlbumSnapshot] = [.init(id: "all", assets: [.init(source: source, capturedAt: nil)])]
            + (mode == "excluded-retry" ? [.init(id: "exclude", assets: [])] : [])
        let scan = try selection.scan(initial)
        try journal.applySafeAlbumScan(scan, allowCloud: false)
        if mode == "automatic" {
            try journal.setForegroundAutomaticEnabled(true)
        }
        if mode.hasSuffix("-retry"), let id = journal.jobs.first?.id {
            try journal.update(id) { $0.fail(.network) }
        }
        try await store.savePhotoBackups(journal, scope: scope)
        let manager = LibraryManagementController()
        manager.configure(session: session, endpoint: endpoint)
        let exporter = ProductStartExporter()
        let holder = ProductStartHolder()
        let backup = PhotoBackupController(store: store, exporter: exporter, albumLoader: {
            if mode == "account-change" {
                manager.configure(session: nil, endpoint: nil)
            }
            if mode == "cancelled" {
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return .init(albums: [.init(id: "all", title: "All")], limited: false)
        }, albumScanner: { _ in
            if mode == "scanner-failure" {
                throw PhotoBackupAlbumSelectionError.unavailableAlbum
            }
            if mode == "automatic" {
                holder.backup?.automaticConditionsChanged(using: manager, scope: scope, active: true)
            }
            let included = PhotoBackupAlbumSnapshot(id: "all", assets: [.init(source: source, capturedAt: nil)])
            return [included] + (mode == "excluded-retry" ? [.init(id: "exclude", assets: [.init(source: source, capturedAt: nil)])] : [])
        }, authorizationStatus: { .authorized }, observeAutomaticPhotos: false, continuity: SyntheticNewPhotoContinuity())
        holder.backup = backup
        if mode == "automatic" {
            await backup.automaticConditionsChanged(using: manager, scope: scope, active: false)?.value
        }
        await backup.load(using: manager)
        var probe: OpaquePointer?
        defer {
            if let probe {
                sqlite3_close(probe)
            }
        }
        if mode == "save-failure" {
            try #require(sqlite3_open_v2(root.appending(path: "index.sqlite").path, &probe, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
            try #require(sqlite3_exec(probe, "CREATE TRIGGER product_start_failure BEFORE UPDATE ON photo_backup_headers BEGIN SELECT RAISE(ABORT, 'synthetic write failure'); END", nil, nil, nil) == SQLITE_OK)
        }
        let start = Task {
            if mode.hasSuffix("-retry"), let id = backup.jobs.first?.id {
                await backup.retrySelectedJob(id, using: manager)?.value
            } else {
                await backup.startBackup(using: manager)
            }
        }
        await start.value
        await backup.waitForCurrentWork()
        let succeeds = mode == "success" || mode == "automatic" || mode == "selected-retry"
        #expect(exporter.calls == (succeeds ? 1 : 0))
        let saved = try await store.loadPhotoBackups(scope: scope)
        #expect(saved.jobs.first?.stage == (succeeds || mode == "excluded-retry" || mode == "selected-retry" ? .failed : .queued))
        #expect(!backup.running)
        if mode == "account-change" {
            #expect(!backup.hasCurrentAccount(using: manager))
        }
    }
}

@MainActor private final class ProductStartExporter: PhotoBackupResourceExporting {
    var calls = 0
    func export(_: PhotoBackupSource, allowCloud _: Bool) async throws -> PhotoBackupResources {
        calls += 1
        throw PhotoBackupExportError(reason: .sourceMissing) // No network or real Photos access.
    }
}

@MainActor private final class ProductStartHolder { var backup: PhotoBackupController? }

/// These controller sequencing tests explicitly supply new-item decisions; real history is tested separately.
@MainActor struct SyntheticNewPhotoContinuity: PhotoBackupContinuityChecking {
    func decisions(for sources: [PhotoBackupSource], scope _: MediaAccountScope, client _: LibraryMutationClient,
                   check: @MainActor () throws -> Void) async throws -> [PhotoBackupSource: PhotoBackupContinuityDecision]
    {
        try Task.checkCancellation(); try check()
        return Dictionary(uniqueKeysWithValues: sources.map { ($0, .uploadNew) })
    }
}
