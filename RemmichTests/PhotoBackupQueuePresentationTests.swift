import Foundation
import Observation
import Synchronization
import Testing
@testable import Remmich

@Suite("Live backup queue presentation")
@MainActor struct PhotoBackupQueuePresentationTests {
    @Test func checkpointUpdatesOnlyItsExistingRowAndKeepsCompletedItemsVisible() throws {
        let scope = queueScope("synthetic-owner")
        let first = PhotoBackupJob(source: .init(localID: "synthetic-first", modifiedAt: .distantPast, kind: .photo))
        var second = PhotoBackupJob(source: .init(localID: "synthetic-second", modifiedAt: .distantPast, kind: .photo))
        let queue = PhotoBackupQueuePresentation()
        queue.restore([first, second], scope: scope)
        let a = queue.items[0], b = queue.items[1]
        let unrelatedChanges = Mutex(0)
        withObservationTracking { _ = a.job.stage } onChange: { unrelatedChanges.withLock { $0 += 1 } }
        try second.begin(); queue.update(second, scope: scope)
        #expect(queue.items[0] === a && queue.items[1] === b)
        #expect(unrelatedChanges.withLock { $0 } == 0 && a.job.stage == .queued)
        #expect(b.job.stage == .exporting && queue.currentJobID == second.id && queue.currentStage == .exporting)
        try second.exported(); queue.update(second, scope: scope)
        #expect(queue.currentStage == .uploadingPrimary && queue.pending == 2 && queue.completed == 0)
        try second.recordPrimary(UUID(), duplicate: false)
        queue.update(second, scope: scope)
        try second.confirmVerifiedReceipt(); queue.update(second, scope: scope)
        #expect(queue.items.count == 2 && queue.items[1] === b && b.job.stage == .completed)
        #expect(queue.currentJobID == nil && queue.currentStage == nil && queue.pending == 1 && queue.completed == 1)
        queue.restore([first, second], scope: scope)
        #expect(queue.items[0] === a && queue.items[1] === b && queue.completed == 1)
    }

    @Test func retiredAccountOrUnknownCheckpointCannotCreateOrChangeRows() throws {
        let a = queueScope("owner-a")
        let b = queueScope("owner-b")
        var original = PhotoBackupJob(source: .init(localID: "synthetic-source", modifiedAt: .distantPast, kind: .video))
        let queue = PhotoBackupQueuePresentation()
        queue.restore([original], scope: a)
        let oldRow = queue.items[0]
        queue.retainAccount(a)
        #expect(queue.items[0] === oldRow)
        queue.retainAccount(b)
        #expect(queue.items.isEmpty && queue.accountScope == nil && queue.pending == 0)
        var stale = original
        try stale.begin(); queue.update(stale, scope: a)
        #expect(queue.items.isEmpty && oldRow.job.stage == .queued)
        queue.restore([original], scope: b)
        let newRow = queue.items[0]
        #expect(newRow !== oldRow)
        try original.begin()
        queue.update(original, scope: a)
        #expect(newRow.job.stage == .queued && queue.currentJobID == nil)
        var unknown = PhotoBackupJob(source: original.source)
        try unknown.begin(); queue.update(unknown, scope: b)
        #expect(queue.items.count == 1 && newRow.job.stage == .queued)
        queue.update(original, scope: b)
        #expect(newRow.job.stage == .exporting && oldRow.job.stage == .queued)
        queue.restore([], scope: b)
        queue.update(original, scope: b)
        #expect(queue.items.isEmpty && queue.total == 0 && queue.pending == 0 && queue.currentJobID == nil)
    }
}

@MainActor private func queueScope(_ owner: String) -> MediaAccountScope {
    .init(session: .init(apiURL: URL(string: "https://queue.invalid/api")!, accessToken: "synthetic",
                         userID: owner, userEmail: "synthetic@example.invalid", name: "Synthetic", isAdmin: false,
                         serverVersion: .init(major: 3, minor: 4, patch: 2, prerelease: nil)))
}
