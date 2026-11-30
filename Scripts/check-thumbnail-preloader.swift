import Foundation

private actor Gate {
    private var tickets: [(Int, CheckedContinuation<Bool, Never>)] = []
    private var observers: [(Int, CheckedContinuation<Void, Never>)] = []
    func load(_ key: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            tickets.append((key, continuation))
            let ready = observers.filter { tickets.count >= $0.0 }
            observers.removeAll { tickets.count >= $0.0 }
            for entry in ready {
                entry.1.resume()
            }
        }
    }

    func started(_ count: Int) async {
        if tickets.count >= count {
            return
        }
        await withCheckedContinuation { observers.append((count, $0)) }
    }

    func release(_ index: Int) {
        tickets[index].1.resume(returning: true)
    }

    func keys() -> [Int] {
        tickets.map(\.0)
    }
}

@main struct CheckThumbnailPreloader {
    @MainActor static func main() async {
        let timeout = Task {
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled {
                fatalError("Thumbnail scheduler did not reach a required boundary")
            }
        }
        defer { timeout.cancel() }
        let gate = Gate()
        let scheduler = IncrementalThumbnailPreloader<Int>()
        let load: @MainActor @Sendable (Int) async -> Bool = { await gate.load($0) }
        scheduler.update([1, 2, 2, 3], operation: load)
        await gate.started(2)
        let first = await gate.keys(); precondition(first == [1, 2])
        scheduler.update([2, 3, 4], operation: load)
        await gate.started(3)
        let second = await gate.keys(); precondition(second == [1, 2, 3])
        precondition(scheduler.statistics.retained == 1 && scheduler.statistics.cancelled == 1)
        await gate.release(0) // A cancelled completion cannot retire a replacement.
        await gate.release(1)
        await gate.started(4)
        let third = await gate.keys(); precondition(third == [1, 2, 3, 4])
        scheduler.update([], operation: load)
        scheduler.update([3], operation: load)
        await gate.started(5)
        await gate.release(2)
        await gate.release(3)
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        precondition(scheduler.statistics.completed == 1)
        await gate.release(4)
        for _ in 0 ..< 100 where scheduler.statistics.completed < 2 {
            await Task.yield()
        }
        precondition(scheduler.statistics.completed == 2)
        let started = scheduler.statistics.started
        scheduler.update([3, 3], operation: load)
        precondition(scheduler.statistics.started == started)
        precondition(scheduler.statistics.peakRunning == 2)
        scheduler.cancelAll()
        print("PASS: overlap retained, deduplicated, bounded, stale completions rejected, completed work reused")
    }
}
