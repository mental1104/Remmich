#if DEBUG
    import Foundation

    /// Bounded ordinary-player diagnostics, independent of Photos-grid navigation or an opt-in probe.
    /// Contains no filename, media ID, endpoint, error body or account identity.
    @MainActor final class VideoPreparationDiagnostics {
        private nonisolated struct Snapshot: Encodable, Sendable {
            let run: UUID
            let startedAt: Date
            let millisecondsFromPreparation: [String: Double]
            let origin: String?
            let heartbeatSamples: Int
            let maximumMainActorHeartbeatGapMilliseconds: Double
            let playbackPositionSeconds: Double
            let durationSeconds: Double
            let bufferedSecondsAhead: Double
        }

        private static var latestRun: UUID?
        private nonisolated static let writer = DispatchQueue(label: "Remmich.VideoPreparationDiagnostics", qos: .utility)
        private let run = UUID()
        private let startedAt = Date()
        private let started = ContinuousClock.now
        private var stages: [String: Double] = ["preparationStarted": 0]
        private var origin: String?
        private var sampleCount = 0
        private var maximumGap = 0.0
        private var playbackPosition = 0.0
        private var duration = 0.0
        private var bufferedAhead = 0.0
        private var heartbeat: Task<Void, Never>?

        init() {
            Self.latestRun = run
            write()
            heartbeat = Task { @MainActor [weak self] in
                var previous = ContinuousClock.now
                for index in 0 ..< 600 {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    guard let self, Self.latestRun == run else { return }
                    let now = ContinuousClock.now
                    maximumGap = max(maximumGap, Self.milliseconds(previous.duration(to: now)))
                    previous = now
                    sampleCount += 1
                    if index % 20 == 19 {
                        write()
                    }
                }
            }
        }

        deinit { heartbeat?.cancel() }

        /// Sample existing player observations; the two-second writer owns disk I/O.
        func samplePlayback(position: Double, duration: Double, bufferedAhead: Double) {
            playbackPosition = position.isFinite ? max(0, position) : 0
            self.duration = duration.isFinite ? max(0, duration) : 0
            self.bufferedAhead = bufferedAhead.isFinite ? max(0, bufferedAhead) : 0
        }

        func mark(_ stage: String, origin: String? = nil) {
            guard Self.latestRun == run, stages[stage] == nil || (origin != nil && self.origin != origin) else { return }
            if stages[stage] == nil {
                stages[stage] = Self.milliseconds(started.duration(to: .now))
            }
            if let origin {
                self.origin = origin
            }
            write()
        }

        private static func milliseconds(_ duration: Duration) -> Double {
            let value = duration.components
            return Double(value.seconds) * 1000 + Double(value.attoseconds) / 1e15
        }

        private func write() {
            let snapshot = Snapshot(run: run, startedAt: startedAt, millisecondsFromPreparation: stages,
                                    origin: origin, heartbeatSamples: sampleCount,
                                    maximumMainActorHeartbeatGapMilliseconds: maximumGap,
                                    playbackPositionSeconds: playbackPosition, durationSeconds: duration,
                                    bufferedSecondsAhead: bufferedAhead)
            Self.writer.async {
                let directory = URL.applicationSupportDirectory
                guard let data = try? JSONEncoder().encode(snapshot) else { return }
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try? data.write(to: directory.appendingPathComponent("video-playback-debug.json"), options: .atomic)
            }
        }
    }
#endif
