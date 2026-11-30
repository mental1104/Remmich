#if DEBUG
    import Foundation
    import UIKit

    /// Opt-in self-inspection of this App's own normal views and media session only.
    /// No UI-event injection, system automation, fixture account or HTTP control endpoint.
    @MainActor final class LiveDeviceAcceptanceProbe {
        enum Scenario: String { case cache, home, day, video, details }
        static let current: LiveDeviceAcceptanceProbe? = {
            let args = ProcessInfo.processInfo.arguments
            guard let flag = args.firstIndex(of: "-remmich-live-acceptance"), args.indices.contains(flag + 1),
                  let scenario = Scenario(rawValue: args[flag + 1]),
                  let runFlag = args.firstIndex(of: "-remmich-live-run"), args.indices.contains(runFlag + 1),
                  let run = UUID(uuidString: args[runFlag + 1]),
                  !args.contains("-ui-testing-signed-in"), !args.contains("-ui-testing-signed-out") else { return nil }
            return .init(scenario: scenario, run: run)
        }()

        let scenario: Scenario
        private let run: UUID
        private let startedAt = Date()
        private var finished = false
        private var completing = false
        private var driven = false
        private var shellDriven = false
        private let idleLease = PhotoLibraryIdleTimerLease(timer: ApplicationPhotoReconciliationIdleTimer.shared)
        private var cacheRestores: [String: Int] = [:]
        private var measurements: [String: CGRect] = [:]
        private var delivered: Set<String> = []
        private var memoryMounts = 0
        private var readyForVideoDisplay = false
        private var maximumVideoPosition = 0.0
        private var observations: [String: Any] = [:]
        private var timeout: Task<Void, Never>?
        private let reportURL = URL.documentsDirectory.appendingPathComponent("remmich-live-acceptance.json")

        private init(scenario: Scenario, run: UUID) {
            self.scenario = scenario; self.run = run
            idleLease.acquire()
            write(state: "starting")
            timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(120))
                guard !Task.isCancelled, let self, !finished else { return }
                observations["failure"] = "viewOrMediaDidNotComplete"
                finish(passed: false)
            }
        }

        struct DetailActions {
            let id: UUID
            let toggle: () -> Void
            let drag: (CGSize) -> Bool
            let cancel: () -> Void
            let close: () -> Void
        }

        private var detailActions: DetailActions?
        private var detailOpeningDone = false
        private var detailImageReady = false
        private var detailPreviewOpen = false
        private var detailEvents: [[String: Any]] = []
        private var detailTask: Task<Void, Never>?
        private var heartbeatTask: Task<Void, Never>?
        private var heartbeatGaps: [Double] = []

        func detailMounted(_ actions: DetailActions) {
            guard scenario == .details, !finished else { return }
            detailOpeningDone = false
            detailImageReady = false
            detailActions = actions
            detailEvent("viewerMounted")
        }

        func detailInteractiveReady(id: UUID) {
            guard scenario == .details, !finished, detailActions?.id == id else { return }
            detailOpeningDone = true
            detailEvent("openingInputReady")
        }

        func detailOpeningFinished(id: UUID) {
            guard scenario == .details, !finished, detailActions?.id == id else { return }
            detailOpeningDone = true
            detailEvent("openingAnimationFinished")
        }

        func detailImageDelivered(id: UUID) {
            guard scenario == .details, !finished, detailActions?.id == id, !detailImageReady else { return }
            detailImageReady = true
            detailEvent("selectedImageDelivered")
        }

        func detailDisappeared(id: UUID) {
            guard scenario == .details, !finished else { return }
            if detailActions?.id == id {
                detailActions = nil
                detailEvent("viewerRemoved")
            } else {
                detailEvent("retiredViewerRemoved")
            }
        }

        func detailPreviewReady() {
            guard scenario == .details, !finished else { return }
            detailPreviewOpen = true
            detailEvent("previewReady")
        }

        func detailPreviewClosed() {
            guard scenario == .details, !finished else { return }
            detailPreviewOpen = false
            detailEvent("previewRemoved")
        }

        private func detailEvent(_ event: String, duration: Double? = nil) {
            guard detailEvents.count < 100 else { return }
            var value: [String: Any] = ["event": event, "milliseconds": Date().timeIntervalSince(startedAt) * 1000]
            if let duration {
                value["handlerMilliseconds"] = duration
            }
            detailEvents.append(value)
        }

        private func detailWait(_ predicate: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(10)
            while !predicate() {
                guard !finished, !Task.isCancelled, Date() < deadline else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func startDetails(open: @escaping () -> Bool, preview: @escaping () -> Bool, closePreview: @escaping () -> Void) {
            guard scenario == .details, detailTask == nil, claimNavigation(.details) else { return }
            observations["physicalGesturesExercised"] = false
            observations["detailMethod"] = "normalAppSelectionPreviewAndPanHandlers"
            heartbeatTask = Task { [weak self] in
                var previous = Date()
                while !Task.isCancelled, let self, !finished {
                    try? await Task.sleep(for: .milliseconds(10))
                    let now = Date()
                    if heartbeatGaps.count < 10000 {
                        heartbeatGaps.append(now.timeIntervalSince(previous) * 1000)
                    }
                    previous = now
                }
            }
            detailTask = Task { [weak self] in
                guard let self else { return }
                do {
                    try await Task.sleep(for: .seconds(2))
                    let fastReopen = ProcessInfo.processInfo.arguments.contains("-remmich-detail-fast-reopen")
                    let cycles = fastReopen ? 6 : 2
                    observations["fastReopenEnabled"] = fastReopen
                    observations["touchDeliveryTested"] = false
                    for iteration in 0 ..< cycles {
                        let previousViewer = detailActions?.id
                        detailOpeningDone = false; detailImageReady = false
                        try await detailWait {
                            let before = Date()
                            guard open() else { return false }
                            detailEvent("openAction-\(iteration)", duration: Date().timeIntervalSince(before) * 1000)
                            return true
                        }
                        try await detailWait { detailActions != nil && detailActions?.id != previousViewer && detailOpeningDone && detailImageReady }
                        guard let actions = detailActions else { throw CancellationError() }
                        for _ in 0 ..< (fastReopen ? 0 : 2) {
                            let before = Date(); actions.toggle()
                            detailEvent("toggleChrome", duration: Date().timeIntervalSince(before) * 1000)
                            try await Task.sleep(for: .milliseconds(250))
                        }
                        if iteration == 0, !fastReopen {
                            var nativeSteps = 0
                            for step in 1 ... 12 {
                                let before = Date()
                                if actions.drag(CGSize(width: Double(step), height: Double(step) * 7)) {
                                    nativeSteps += 1
                                }
                                detailEvent("cancelPanStep", duration: Date().timeIntervalSince(before) * 1000)
                                try await Task.sleep(for: .milliseconds(16))
                            }
                            observations["nativeDismissalSteps"] = nativeSteps
                            actions.cancel()
                            try await Task.sleep(for: .milliseconds(450))
                            for step in 1 ... 12 {
                                _ = actions.drag(CGSize(width: Double(step), height: Double(step) * 14))
                                try await Task.sleep(for: .milliseconds(16))
                            }
                        }
                        let before = Date(); actions.close()
                        detailEvent(!fastReopen && iteration == 0 ? "completePanReturn" : "backAction", duration: Date().timeIntervalSince(before) * 1000)
                        if fastReopen, iteration < cycles - 1 {
                            detailEvent("requestReopenWhileOldViewerRetires")
                        } else {
                            try await detailWait { detailActions == nil }
                            if !fastReopen {
                                try await Task.sleep(for: .milliseconds(400))
                            }
                        }
                    }
                    detailPreviewOpen = false
                    try await detailWait {
                        let before = Date()
                        guard preview() else { return false }
                        detailEvent("previewAction", duration: Date().timeIntervalSince(before) * 1000)
                        return true
                    }
                    try await detailWait { detailPreviewOpen }
                    closePreview()
                    try await detailWait { !detailPreviewOpen }
                    observations["detailEvents"] = detailEvents
                    observations["maximumMainActorHeartbeatGapMilliseconds"] = heartbeatGaps.max() ?? 0
                    let sorted = heartbeatGaps.sorted()
                    observations["p95MainActorHeartbeatGapMilliseconds"] = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
                    observations["completedOpenReturnCycles"] = cycles
                    heartbeatTask?.cancel()
                    finish(passed: true)
                } catch {
                    observations["detailEvents"] = detailEvents
                    observations["failure"] = "detailActionOrViewDidNotComplete"
                    heartbeatTask?.cancel()
                    finish(passed: false)
                }
            }
        }

        func claimShellNavigation() -> Bool {
            guard !shellDriven, !finished else { return false }
            shellDriven = true
            return true
        }

        func claimNavigation(_ expected: Scenario) -> Bool {
            guard scenario == expected, !driven, !finished else { return false }
            driven = true; observations["navigationRequested"] = true
            write(state: "openingView")
            return true
        }

        func cacheRestored(namespace: String, count: Int) {
            guard scenario == .cache, cacheRestores[namespace] == nil else { return }
            cacheRestores[namespace] = count
        }

        func indexPresented(namespace: String, count: Int, expected: Int) {
            guard scenario == .cache, !finished, !completing else { return }
            observations["firstPresentedIndexedCount"] = count
            observations["firstPresentedExpectedCount"] = expected
            observations["cachedCountBeforeView"] = cacheRestores[namespace] ?? -1
            observations["cacheRestoredBeforeView"] = cacheRestores[namespace] != nil
            completeAfterLayout(passed: count > 0 && cacheRestores[namespace].map { $0 > 0 } == true)
        }

        private var checkingServerCache = false
        func serverThumbnailDelivered(_ descriptor: MediaRequestDescriptor, media: MediaLibraryController) {
            guard scenario == .home, !finished, !checkingServerCache,
                  ProcessInfo.processInfo.arguments.contains("-remmich-live-offline-thumbnail"),
                  media.localMediaMatches.permitsImmichFallback(assetID: descriptor.assetID, revision: descriptor.updatedAt) else { return }
            checkingServerCache = true
            Task { [weak self] in
                guard let self else { return }
                let cached = await media.probeServerOnlyThumbnailCache(descriptor)
                observations["coldServerThumbnailDiskCache"] = cached
                observations["serverThumbnailNetworkAllowedDuringProbe"] = false
                completeAfterLayout(passed: cached)
            }
        }

        func memoryLaneMounted() {
            guard scenario == .home, !finished else { return }
            memoryMounts += 1
        }

        func homeImageDelivered(id: String) {
            guard scenario == .home, !finished else { return }
            delivered.insert(id)
            observations["deliveredHomeImages"] = delivered.count
            guard delivered.count >= 3, !ProcessInfo.processInfo.arguments.contains("-remmich-live-offline-thumbnail") else { return }
            completeAfterLayout(passed: true)
        }

        func scopedTile(id: String, frame: CGRect) {
            guard scenario == .day, !finished, frame.width > 20, frame.height > 20,
                  let window = window(), frame.intersects(window.bounds), measurements.count < 20 || measurements[id] != nil else { return }
            measurements[id] = frame
            evaluateDay()
        }

        func scopedImageDelivered(id: String) {
            guard scenario == .day, !finished else { return }
            delivered.insert(id)
            evaluateDay()
        }

        private func evaluateDay() {
            let visible = measurements.filter { delivered.contains($0.key) }
            observations["scopedVisibleDecodedImages"] = visible.count
            guard visible.count >= 4 else { write(state: "waitingForScopedImages"); return }
            let error = visible.values.map { abs($0.width - $0.height) }.max() ?? .infinity
            observations["maximumSquareErrorPoints"] = error
            observations["sampledSizes"] = visible.values.map { [Double($0.width), Double($0.height)] }
            completeAfterLayout(passed: error <= 2)
        }

        func videoDisplayReady(_ ready: Bool) {
            guard scenario == .video, !finished else { return }
            readyForVideoDisplay = readyForVideoDisplay || ready
            evaluateVideo()
        }

        func videoSourceSelected(_ origin: MediaReadOrigin) {
            guard scenario == .video, !finished else { return }
            observations["videoSource"] = origin == .devicePhotos ? "PhotoKit" : "ImmichOrCache"
        }

        func videoTransportSelected(_ transport: String) {
            guard scenario == .video, !finished else { return }
            observations["videoTransport"] = transport
        }

        func videoSourceGate(_ values: [String: Bool]) {
            guard scenario == .video, !finished else { return }
            observations["sourceGate"] = values
            write(state: "waitingForVideoSource")
        }

        func videoStreamErrors(_ events: [[String: Any]]) {
            guard scenario == .video, !finished else { return }
            observations["streamErrorCategories"] = events
            write(state: "observingVideoFailure")
        }

        func videoError(_ error: any Error, stage: String) {
            guard scenario == .video, !finished else { return }
            var chain: [[String: Any]] = []
            var current: NSError? = error as NSError
            while let value = current, chain.count < 5 {
                chain.append(["domain": value.domain, "code": value.code])
                current = value.userInfo[NSUnderlyingErrorKey] as? NSError
            }
            // Codes only: no filenames, media identifiers, URLs or NSError userInfo.
            observations[stage + "ErrorCodes"] = chain
            write(state: "observingVideoFailure")
        }

        func video(position: Double, duration: Double, failed: Bool) {
            guard scenario == .video, !finished else { return }
            maximumVideoPosition = max(maximumVideoPosition, position.isFinite ? position : 0)
            observations["videoDurationSeconds"] = duration.isFinite ? duration : 0
            observations["videoFailed"] = failed
            if failed {
                completeAfterLayout(passed: false)
            } else {
                evaluateVideo()
            }
        }

        private func evaluateVideo() {
            observations["firstFrameReadyForDisplay"] = readyForVideoDisplay
            observations["maximumPlaybackPositionSeconds"] = maximumVideoPosition
            observations["manualOriginalAction"] = false
            if readyForVideoDisplay, maximumVideoPosition >= 1 {
                completeAfterLayout(passed: true)
            } else {
                write(state: "waitingForVideoFrameAndProgress")
            }
        }

        private func completeAfterLayout(passed: Bool) {
            guard !finished, !completing else { return }
            completing = true
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(700))
                guard let self, !finished else { return }
                observations["homeMemoryLaneMounts"] = memoryMounts
                let framesValid = scenario != .day || measurements.values.allSatisfy { abs($0.width - $0.height) <= 2 }
                let videoValid = scenario != .video || observations["videoFailed"] as? Bool != true
                finish(passed: passed && framesValid && videoValid && (scenario != .home || memoryMounts == 0))
            }
        }

        private func window() -> UIWindow? {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .filter { $0.activationState == .foregroundActive }
                .flatMap(\.windows).first { $0.isKeyWindow && !$0.isHidden }
        }

        private func finish(passed: Bool) {
            guard !finished else { return }
            finished = true; timeout?.cancel(); heartbeatTask?.cancel()
            defer { idleLease.release() }
            var captured = false
            if let window = window() {
                let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
                let image = renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                let name = "remmich-live-acceptance-\(scenario.rawValue).png"
                do {
                    if let data = image.pngData() {
                        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                        try data.write(to: cache.appendingPathComponent(name), options: .atomic)
                        observations["appWindowImageRelativePath"] = "Library/Caches/" + name
                        observations["appWindowImage"] = name
                        captured = true
                    }
                } catch { observations["snapshotWriteFailed"] = true }
            }
            observations["appWindowCaptured"] = captured
            observations["passed"] = passed && captured
            write(state: passed && captured ? "passed" : "failed")
        }

        private func write(state: String) {
            var payload = observations
            payload["version"] = 1; payload["scenario"] = scenario.rawValue
            payload["run"] = run.uuidString; payload["state"] = state
            payload["startedAt"] = startedAt.timeIntervalSince1970
            payload["recordedAt"] = Date().timeIntervalSince1970
            payload["method"] = "appOwnedNavigationAndRuntimeObservation"
            payload["systemUIAutomationUsed"] = false
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
            try? data.write(to: reportURL, options: .atomic)
        }
    }
#endif
