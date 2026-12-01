#if DEBUG
    import QuartzCore
    import UIKit

    /// Anonymous display-link cadence for a single asset-grid drag/deceleration, not an FPS benchmark.
    @MainActor final class TimelineScrollPerformanceDiagnostics {
        @MainActor private final class Target: NSObject {
            weak var owner: TimelineScrollPerformanceDiagnostics?
            @objc func tick(_ link: CADisplayLink) {
                owner?.sample(link)
            }
        }

        private nonisolated struct Work: Encodable, Sendable {
            var count = 0
            var totalSeconds = 0.0
            var maximumSeconds = 0.0
        }

        private nonisolated struct Report: Encodable, Sendable {
            let sampleCount: Int
            let work: [String: Work]
            let frameIntervalP50, frameIntervalP95, frameIntervalMax: Double
            let intervalsOver2ExpectedFrames: Int
            let duration: Double
            let sampleRecordedAt: Date
            let sampleLimitReached: Bool
            let preheatPlansEvaluated: Int
            let maximumPrefetchCount: Int
            let maximumLookaheadScreens: Double
            let frameIntervalUnit = "seconds"
        }

        private nonisolated struct SelectionReport: Encodable, Sendable {
            let events: [String: Int]
            let maximumChangedCount: Int
            let recordedAt: Date
        }

        private var selectionEvents: [String: Int] = [:]
        private var maximumSelectionChanges = 0

        func recordSelectionEvent(_ event: String, delta: Int = 0, flush: Bool = false) {
            selectionEvents[event, default: 0] += 1
            maximumSelectionChanges = max(maximumSelectionChanges, delta)
            guard flush else { return }
            let report = SelectionReport(events: selectionEvents, maximumChangedCount: maximumSelectionChanges, recordedAt: Date())
            Self.writer.async {
                let directory = URL.applicationSupportDirectory
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try? JSONEncoder().encode(report).write(to: directory.appendingPathComponent("selection-gesture-debug.json"), options: .atomic)
            }
        }

        private static let writer = DispatchQueue(label: "Remmich.ScrollPerformanceDiagnostics", qos: .utility)
        private weak var scrollView: UIScrollView?
        private var eligible: (@MainActor () -> Bool)?
        private var displayLink: CADisplayLink?
        private var intervals: [Double] = []
        private var work: [String: Work] = [:]
        private var firstTimestamp: CFTimeInterval?
        private var lastTimestamp: CFTimeInterval?
        private var overTwoFrames = 0
        private var preheatPlansEvaluated = 0
        private var maximumPrefetchCount = 0
        private var maximumLookaheadScreens = 0.0
        private let limit = 2048

        isolated deinit { displayLink?.invalidate() }

        func start(scrollView: UIScrollView, eligible: @escaping @MainActor () -> Bool) {
            stop()
            guard eligible() else { return }
            self.scrollView = scrollView
            self.eligible = eligible
            intervals.reserveCapacity(limit)
            let target = Target()
            target.owner = self
            let link = CADisplayLink(target: target, selector: #selector(Target.tick(_:)))
            displayLink = link
            link.add(to: .main, forMode: .common)
        }

        /// 只累计实际滚动期间的固定阶段，不记录媒体身份；嵌套耗时不相加解释为总延迟。
        func recordWork(_ name: String, seconds: TimeInterval) {
            guard displayLink != nil, seconds.isFinite, seconds >= 0 else { return }
            var current = work[name, default: Work()]
            current.count += 1
            current.totalSeconds += seconds
            current.maximumSeconds = max(current.maximumSeconds, seconds)
            work[name] = current
        }

        func recordPreheat(prefetchCount: Int, lookaheadScreens: Double) {
            guard displayLink != nil else { return }
            preheatPlansEvaluated += 1
            maximumPrefetchCount = max(maximumPrefetchCount, prefetchCount)
            if lookaheadScreens.isFinite {
                maximumLookaheadScreens = max(maximumLookaheadScreens, abs(lookaheadScreens))
            }
        }

        private func sample(_ link: CADisplayLink) {
            guard eligible?() == true, let scrollView, scrollView.window != nil,
                  scrollView.isDragging || scrollView.isDecelerating else { stop(); return }
            let timestamp = link.timestamp
            guard timestamp.isFinite else { return }
            if firstTimestamp == nil {
                firstTimestamp = timestamp
            }
            if let previous = lastTimestamp, timestamp > previous {
                let interval = timestamp - previous
                let expected = link.targetTimestamp - timestamp
                let period = expected.isFinite && expected > 0 ? expected : link.duration
                if period > 0, interval > 2 * period {
                    overTwoFrames += 1
                }
                intervals.append(interval)
            }
            lastTimestamp = timestamp
            if intervals.count == limit {
                stop()
            }
        }

        func stop() {
            displayLink?.invalidate()
            displayLink = nil
            scrollView = nil
            eligible = nil
            defer {
                intervals.removeAll(keepingCapacity: true)
                work.removeAll(keepingCapacity: true)
                firstTimestamp = nil; lastTimestamp = nil; overTwoFrames = 0
                preheatPlansEvaluated = 0; maximumPrefetchCount = 0; maximumLookaheadScreens = 0
            }
            guard !intervals.isEmpty, let firstTimestamp, let lastTimestamp else { return }
            let sorted = intervals.sorted()
            func percentile(_ fraction: Double) -> Double {
                sorted[min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * fraction).rounded(.up))))]
            }
            let report = Report(sampleCount: sorted.count, work: work, frameIntervalP50: percentile(0.5),
                                frameIntervalP95: percentile(0.95), frameIntervalMax: sorted[sorted.count - 1],
                                intervalsOver2ExpectedFrames: overTwoFrames, duration: max(0, lastTimestamp - firstTimestamp),
                                sampleRecordedAt: Date(), sampleLimitReached: sorted.count == limit,
                                preheatPlansEvaluated: preheatPlansEvaluated, maximumPrefetchCount: maximumPrefetchCount,
                                maximumLookaheadScreens: maximumLookaheadScreens)
            Self.writer.async {
                do {
                    let directory = URL.applicationSupportDirectory
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    try encoder.encode(report).write(to: directory.appendingPathComponent("scroll-performance-debug.json"), options: .atomic)
                } catch { /* Diagnostics must never interrupt scrolling or expose private errors. */ }
            }
        }
    }
#endif
