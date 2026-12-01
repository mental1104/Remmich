import Foundation

/// A bounded desired set, independent of individual viewport publications.
/// Old completions cannot retire a newer task with the same key.
@MainActor final class IncrementalThumbnailPreloader<Key: Hashable & Sendable> {
    nonisolated struct Statistics: Codable, Equatable, Sendable {
        var started = 0
        var retained = 0
        var cancelled = 0
        var completed = 0
        var failed = 0
        var retried = 0
        var peakRunning = 0
    }

    private struct Running {
        let token: UUID
        let task: Task<Void, Never>
    }

    private let limit: Int
    private var desired: [Key] = []
    private var finished = Set<Key>()
    private var failed = Set<Key>()
    private var running: [Key: Running] = [:]
    private var operation: (@MainActor @Sendable (Key) async -> Bool)?
    private var changed: (@MainActor () -> Void)?
    private(set) var statistics = Statistics()

    init(limit: Int = 2) {
        self.limit = max(1, limit)
    }

    func update(_ keys: [Key], operation: @escaping @MainActor @Sendable (Key) async -> Bool,
                changed: (@MainActor () -> Void)? = nil)
    {
        var unique = Set<Key>()
        desired = keys.filter { unique.insert($0).inserted }.prefix(144).map(\.self)
        let wanted = Set(desired)
        finished.formIntersection(wanted)
        failed.formIntersection(wanted)
        for key in Array(running.keys) {
            if wanted.contains(key) {
                statistics.retained += 1
            } else if let old = running.removeValue(forKey: key) {
                old.task.cancel()
                statistics.cancelled += 1
            }
        }
        self.operation = operation
        self.changed = changed
        pump()
        changed?()
    }

    /// Only explicitly retryable failures may re-enter the current desired queue.
    /// Successful, running and offscreen keys are never restarted by this hook.
    func retryFailures(_ keys: Set<Key>) {
        let retries = keys.intersection(failed).intersection(Set(desired))
        finished.subtract(retries)
        failed.subtract(retries)
        statistics.retried += retries.count
        pump()
        changed?()
    }

    func cancelAll() {
        desired = []
        finished = []
        failed = []
        operation = nil
        for value in running.values {
            value.task.cancel()
        }
        statistics.cancelled += running.count
        running = [:]
        changed?()
        changed = nil
    }

    private func pump() {
        guard let operation else { return }
        for key in desired where running.count < limit && running[key] == nil && !finished.contains(key) {
            let token = UUID()
            let task = Task { [weak self] in
                let succeeded = await operation(key)
                guard !Task.isCancelled, let self, running[key]?.token == token else { return }
                running[key] = nil
                // A speculative miss is attempted once while it stays in this desired
                // set. Visible loads retain their own retry policy; no scroll retry storm.
                finished.insert(key)
                if succeeded {
                    statistics.completed += 1
                } else {
                    statistics.failed += 1
                    failed.insert(key)
                }
                pump()
                changed?()
            }
            running[key] = Running(token: token, task: task)
            statistics.started += 1
            statistics.peakRunning = max(statistics.peakRunning, running.count)
        }
    }
}
