#if DEBUG
    import Foundation

    /// Anonymous wall-clock stages for the actual tap-to-animation path; never media identities.
    @MainActor enum ViewerOpeningDiagnostics {
        enum Stage: String { case sourceReady, presentationEnqueued, viewerAppeared, animationStarted }

        private nonisolated struct Snapshot: Encodable, Sendable {
            let session: UUID
            let startedAt: Date
            let neighborhoodCount: Int
            let millisecondsFromTap: [String: Double]
            let gridHostedRootUpdatesBeforeAnimation: Int
        }

        private struct Run {
            let token = UUID()
            let startedAt = Date()
            let started = ContinuousClock.now
            let neighborhoodCount: Int
            var stages: [String: Double] = [:]
            var hostedRoots = 0
        }

        private static var run: Run?
        private nonisolated static let writer = DispatchQueue(label: "Remmich.ViewerOpeningDiagnostics", qos: .utility)
        static var currentToken: UUID? {
            run?.token
        }

        static func begin(neighborhoodCount: Int) {
            run = Run(neighborhoodCount: neighborhoodCount)
        }

        static func hostedGridRootChanged() {
            guard run?.stages[Stage.animationStarted.rawValue] == nil else { return }
            run?.hostedRoots += 1
        }

        static func mark(_ stage: Stage, token: UUID? = nil) {
            guard var current = run, token == nil || token == current.token,
                  current.stages[stage.rawValue] == nil else { return }
            let elapsed = current.started.duration(to: .now).components
            current.stages[stage.rawValue] = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
            run = current
            let snapshot = Snapshot(session: current.token, startedAt: current.startedAt,
                                    neighborhoodCount: current.neighborhoodCount, millisecondsFromTap: current.stages,
                                    gridHostedRootUpdatesBeforeAnimation: current.hostedRoots)
            writer.async {
                let directory = URL.applicationSupportDirectory
                guard let data = try? JSONEncoder().encode(snapshot) else { return }
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try? data.write(to: directory.appendingPathComponent("viewer-opening-debug.json"), options: .atomic)
            }
        }
    }
#endif
