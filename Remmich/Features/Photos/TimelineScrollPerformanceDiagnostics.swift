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

        private nonisolated struct Report: Encodable, Sendable {
            let sampleCount: Int
            let frameIntervalP50, frameIntervalP95, frameIntervalMax: Double
            let intervalsOver2ExpectedFrames: Int
            let duration: Double
            let sampleRecordedAt: Date
            let sampleLimitReached: Bool
            let frameIntervalUnit = "seconds"
        }

        private static let writer = DispatchQueue(label: "Remmich.ScrollPerformanceDiagnostics", qos: .utility)
        private weak var scrollView: UIScrollView?
        private var eligible: (@MainActor () -> Bool)?
        private var displayLink: CADisplayLink?
        private var intervals: [Double] = []
        private var firstTimestamp: CFTimeInterval?
        private var lastTimestamp: CFTimeInterval?
        private var overTwoFrames = 0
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
                firstTimestamp = nil; lastTimestamp = nil; overTwoFrames = 0
            }
            guard !intervals.isEmpty, let firstTimestamp, let lastTimestamp else { return }
            let sorted = intervals.sorted()
            func percentile(_ fraction: Double) -> Double {
                sorted[min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * fraction).rounded(.up))))]
            }
            let report = Report(sampleCount: sorted.count, frameIntervalP50: percentile(0.5),
                                frameIntervalP95: percentile(0.95), frameIntervalMax: sorted[sorted.count - 1],
                                intervalsOver2ExpectedFrames: overTwoFrames, duration: max(0, lastTimestamp - firstTimestamp),
                                sampleRecordedAt: Date(), sampleLimitReached: sorted.count == limit)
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
