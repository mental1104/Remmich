import Foundation
import Observation

/// A row observes only its own persisted job. Image completion and other jobs never replace it.
@MainActor @Observable final class PhotoBackupQueueItem: Identifiable {
    let id: UUID
    private(set) var job: PhotoBackupJob

    init(job: PhotoBackupJob) {
        id = job.id
        self.job = job
    }

    fileprivate func update(_ value: PhotoBackupJob) {
        guard value.id == id, value.source == job.source else { return }
        job = value
    }
}

/// Presentation of the existing journal, not an independent upload queue or permission source.
/// Rebuilt only on journal restoration; worker checkpoints update one stable observable row.
@MainActor @Observable final class PhotoBackupQueuePresentation {
    private(set) var items: [PhotoBackupQueueItem] = []
    private(set) var accountScope: MediaAccountScope?
    private(set) var pending = 0
    private(set) var completed = 0
    private(set) var failed = 0
    private(set) var currentJobID: UUID?
    private(set) var currentStage: PhotoBackupJob.Stage?
    var total: Int {
        items.count
    }

    @ObservationIgnored private var namespace: String?
    @ObservationIgnored private var byID: [UUID: PhotoBackupQueueItem] = [:]
    @ObservationIgnored private var counts: [String: Int] = [:]

    func restore(_ jobs: [PhotoBackupJob], scope: MediaAccountScope) {
        let sameAccount = namespace == scope.cacheNamespace
        let old = sameAccount ? byID : [:]
        namespace = scope.cacheNamespace
        accountScope = scope
        var next: [UUID: PhotoBackupQueueItem] = [:]
        var rows: [PhotoBackupQueueItem] = []
        var stages: [String: Int] = [:]
        rows.reserveCapacity(jobs.count)
        for job in jobs {
            let row: PhotoBackupQueueItem
            if let existing = old[job.id], existing.job.source == job.source {
                existing.update(job)
                row = existing
            } else {
                row = PhotoBackupQueueItem(job: job)
            }
            next[job.id] = row
            rows.append(row)
            stages[job.stage.rawValue, default: 0] += 1
        }
        byID = next
        counts = stages
        items = rows
        let active = jobs.first { $0.stage.isInFlight }
        currentJobID = active?.id
        currentStage = active?.stage
        publishCounts()
    }

    /// Offline reads may retain the same saved account. A different account or sign-out
    /// retires rows synchronously, before a new journal can suspend or fail to load.
    func retainAccount(_ scope: MediaAccountScope?) {
        if let accountScope, accountScope != scope {
            retire()
        }
    }

    func retire() {
        namespace = nil; accountScope = nil
        byID = [:]; counts = [:]; items = []
        pending = 0; completed = 0; failed = 0
        currentJobID = nil; currentStage = nil
    }

    /// Caller invokes this only after the worker/checker has persisted the checkpoint and
    /// verified its account generation. Never manufacture a row from an unexpected callback.
    func update(_ job: PhotoBackupJob, scope: MediaAccountScope) {
        guard namespace == scope.cacheNamespace, let row = byID[job.id], row.job.source == job.source else { return }
        let previous = row.job.stage.rawValue
        if previous != job.stage.rawValue {
            counts[previous, default: 0] -= 1
            counts[job.stage.rawValue, default: 0] += 1
            publishCounts()
        }
        row.update(job)
        if job.stage.isInFlight {
            currentJobID = job.id
            currentStage = job.stage
        } else if currentJobID == job.id {
            currentJobID = nil
            currentStage = nil
        }
    }

    private func publishCounts() {
        completed = counts[PhotoBackupJob.Stage.completed.rawValue, default: 0] + counts[PhotoBackupJob.Stage.existing.rawValue, default: 0]
        failed = counts[PhotoBackupJob.Stage.failed.rawValue, default: 0]
        pending = counts.values.reduce(0, +) - completed - failed - counts[PhotoBackupJob.Stage.cancelled.rawValue, default: 0]
    }
}
