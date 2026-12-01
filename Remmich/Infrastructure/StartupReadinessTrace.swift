#if DEBUG
    import Foundation

    /// Bounded startup timing only; no media, account IDs, routes or credentials.
    @MainActor enum StartupReadinessTrace {
        private static var startedAt: Date?
        private static var events: [[String: Any]] = []

        static func begin(at date: Date) {
            startedAt = date
            events = []
            record("sessionStart")
        }

        static func record(_ stage: String) {
            guard let startedAt, events.count < 16 else { return }
            let now = Date()
            events.append(["stage": stage, "elapsedMs": Int(now.timeIntervalSince(startedAt) * 1000)])
            let payload: [String: Any] = ["recordedAt": now.timeIntervalSince1970, "events": events]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
                try? data.write(to: URL.documentsDirectory.appendingPathComponent("remmich-startup-readiness.json"), options: .atomic)
            }
        }
    }
#endif
