#if DEBUG
    import AVFoundation
    import Darwin
    import Foundation
    import Nuke
    import UIKit

    /// 显式 UUID 清单驱动真实详情页逐项播放；只读当前账号，不改源策略、备份或网络地址。
    @MainActor final class VideoCohortAcceptance {
        /// 单个私人样本；group 仅接受两个公开分组代号，不接收文件名或路径。
        struct Sample: Decodable { let id: UUID; let group: String }
        /// 与启动 UUID 绑定的有界清单；network 只是报告标签，不改变网络行为。
        struct Input: Decodable { let run: UUID; let network: String; let samples: [Sample]; let panorama: Bool?; let warmupPhotoID: UUID? }
        static var current: VideoCohortAcceptance?
        private let run: UUID
        private var rows: [[String: Any]] = []
        private var report: [String: Any] = [:]
        private var selectedID: String?
        private weak var session: VideoPlaybackSession?
        private var openedAt = Date()
        private var firstFrame: Double?
        private var selectedTransport = "unknown"
        private var selectedOrigin = "unknown"
        private var task: Task<Void, Never>?

        /// 创建本次验收；run 必须来自已验证的 opt-in 启动配置。
        init(run: UUID) {
            self.run = run
        }

        /// 只接管当前清单所选会话的观测；旧详情的回调不能污染下一个样本。
        func attach(_ value: VideoPlaybackSession) {
            guard value.assetID.lowercased() == selectedID else { return }
            session = value
        }

        /// 记录 AVKit 已准备显示的真实帧；同时验证会话和 player item 身份。
        func ready(_ ready: Bool, session value: VideoPlaybackSession, item: AVPlayerItem?) {
            guard ready, session === value, item === value.player.currentItem, firstFrame == nil else { return }
            firstFrame = Date().timeIntervalSince(openedAt)
        }

        /// 当前正常读源/传输选择，仅写入私人验收报告。
        func source(_ value: String) {
            selectedOrigin = value
        }

        func transport(_ value: String) {
            selectedTransport = value
        }

        /// 主线复用正常打开与关闭处理器；每项最多 45 秒，实际推进至少 12 秒或接近短片结尾。
        /// - Parameters: media 为当前账号；open/close 为主线程详情处理器；complete 收到全部逐项通过结果。
        func start(media: MediaLibraryController, open: @escaping (TimelineAssetSummary) -> Void,
                   close: @escaping () -> Void, complete: @escaping (Bool) -> Void)
        {
            guard task == nil, let scope = media.scope else { complete(false); return }
            Self.current = self
            task = Task { [self] in
                defer { Self.current = nil }
                do {
                    let url = URL.documentsDirectory.appendingPathComponent("remmich-video-cohort-\(run.uuidString).json")
                    let data = try Data(contentsOf: url)
                    guard data.count < 32768 else { throw CancellationError() }
                    let input = try JSONDecoder().decode(Input.self, from: data)
                    guard input.run == run, ["lan", "weak"].contains(input.network),
                          !input.samples.isEmpty, input.samples.count <= 40,
                          Set(input.samples.map(\.id)).count == input.samples.count,
                          input.samples.allSatisfy({ ["huangshan", "sun", "flat", "panorama-mp4", "panorama-insv"].contains($0.group) }) else { throw CancellationError() }
                    // DEBUG批次先等待启动路由稳定；打开详情后的代际保护保持严格。
                    let login = media.playbackSessionGeneration
                    var candidateGeneration = media.management.generation
                    var candidateEndpoint = media.activeAPIURL
                    var routeStableSince = Date()
                    var initialRouteReady = false
                    for _ in 0 ..< 150 {
                        guard !Task.isCancelled, media.scope == scope, media.playbackSessionGeneration == login,
                              UIApplication.shared.applicationState == .active else { throw CancellationError() }
                        if candidateGeneration != media.management.generation || candidateEndpoint != media.activeAPIURL {
                            candidateGeneration = media.management.generation
                            candidateEndpoint = media.activeAPIURL
                            routeStableSince = Date()
                        }
                        if candidateEndpoint != nil, Date().timeIntervalSince(routeStableSince) >= 2 {
                            initialRouteReady = true
                            break
                        }
                        try await Task.sleep(for: .milliseconds(200))
                    }
                    guard initialRouteReady else { throw CancellationError() }
                    let owner = media.management.generation
                    let endpoint = media.activeAPIURL
                    let wanted = Set(input.samples.map { $0.id.uuidString.lowercased() })
                    // 仅在计时外读取一次已接受索引；不会扫描 PhotoKit、刷新全库或创建备份。
                    let assets = try await SQLiteLibraryIndexStore().snapshot(scope: scope)?.assets
                        .filter { wanted.contains($0.id.lowercased()) } ?? []
                    let selected = Dictionary(uniqueKeysWithValues: assets.map { ($0.id.lowercased(), $0.timelineAssetSummary) })
                    report = ["run": run.uuidString, "network": input.network, "expected": input.samples.count,
                              "endpointHost": endpoint?.host ?? "none", "wifiIPv4": Self.wifiIPv4() ?? "none",
                              "method": "appOwnedOrdinaryViewer", "physicalTouchMeasured": false,
                              "deviceModel": UIDevice.current.model, "systemVersion": UIDevice.current.systemVersion,
                              "startedAt": Date().timeIntervalSince1970]
                    #if targetEnvironment(simulator)
                        report["executionEnvironment"] = "simulator"
                    #else
                        report["executionEnvironment"] = "device"
                    #endif
                    write("starting")
                    if let photoID = input.warmupPhotoID {
                        guard input.network == "lan", let client = media.management.client,
                              let pipeline = media.pipeline else { throw CancellationError() }
                        let photo = try await client.acceptancePhotoSummary(photoID)
                        guard media.scope == scope, media.management.generation == owner,
                              media.activeAPIURL == endpoint, !Task.isCancelled,
                              var request = media.imageRequest(for: MediaLibraryController.viewerOriginalDescriptor(for: photo),
                                                               useSavedPhotos: false, useLocalPhotos: false) else { throw CancellationError() }
                        // Explicit network warmup uses the production authenticated image pipeline.
                        // No sample, link speed or video source-selection result is injected.
                        request.options.insert(.reloadIgnoringCachedData)
                        let started = Date()
                        let bytes = try await pipeline.data(for: request).0
                        try Task.checkCancellation()
                        for _ in 0 ..< 20 {
                            guard media.scope == scope, media.management.generation == owner,
                                  media.activeAPIURL == endpoint else { throw CancellationError() }
                            if media.videoNetworkDiagnostics(originalBitrate: nil)["hasMeasurement"] as? Bool == true {
                                break
                            }
                            try await Task.sleep(for: .milliseconds(100))
                        }
                        report["warmupMethod"] = "explicitServerOriginalRead"
                        report["warmupPhotoBytes"] = bytes.count
                        report["warmupSeconds"] = Date().timeIntervalSince(started)
                        report["warmupMeasurement"] = media.videoNetworkDiagnostics(originalBitrate: nil)
                        write("starting")
                    }
                    for (index, sample) in input.samples.enumerated() {
                        try Task.checkCancellation()
                        guard media.scope == scope, media.management.generation == owner,
                              media.activeAPIURL == endpoint, UIApplication.shared.applicationState == .active else { throw CancellationError() }
                        let id = sample.id.uuidString.lowercased()
                        var candidate = selected[id]
                        var metadataSource = "acceptedIndex"
                        if candidate == nil, let client = media.management.client {
                            candidate = try? await client.acceptanceVideoSummary(sample.id)
                            metadataSource = "freshAuthenticatedSameOwnerRead"
                        }
                        guard media.scope == scope, media.management.generation == owner,
                              media.activeAPIURL == endpoint, !Task.isCancelled else { throw CancellationError() }
                        guard let asset = candidate, asset.mediaKind == .video else {
                            rows.append(["index": index + 1, "group": sample.group, "assetID": id, "passed": false, "failure": "selectedVideoNotVerified"])
                            write("running"); continue
                        }
                        selectedID = id; session = nil; firstFrame = nil
                        selectedOrigin = "unknown"; selectedTransport = "unknown"
                        openedAt = Date()
                        open(asset)
                        var maximumPosition = 0.0, playbackFailure = false, elapsed = 0.0, target = 12.0
                        report["currentIndex"] = index + 1; report["currentGroup"] = sample.group
                        write("running")
                        var explicitPlayRequested = false
                        var explicitPlayRequestSeconds: Double?
                        var noGenerationBeforePlay = false
                        while elapsed < (input.panorama == true ? 180 : 45) {
                            try await Task.sleep(for: .milliseconds(200))
                            // 保留原有中断保护，只细分原因；不记录账号身份、凭据或地址。
                            let interruption: String? = if media.scope != scope {
                                "accountScopeChanged"
                            } else if media.management.generation != owner {
                                "managementGenerationChanged"
                            } else if media.activeAPIURL != endpoint {
                                "endpointChanged"
                            } else if UIApplication.shared.applicationState != .active {
                                "applicationNotActive"
                            } else {
                                nil
                            }
                            if let interruption {
                                report["interruptionReason"] = interruption
                                throw CancellationError()
                            }
                            elapsed = Date().timeIntervalSince(openedAt)
                            if let session {
                                if input.panorama == true, !explicitPlayRequested, elapsed >= 3, session.phase == .paused {
                                    noGenerationBeforePlay = session.panoramaWindowRequests == 0
                                    explicitPlayRequested = true
                                    // 与详情打开分开计时，避免将故意等待的约三秒算成点击后的播放延迟。
                                    explicitPlayRequestSeconds = Date().timeIntervalSince(openedAt)
                                    await session.play()
                                }
                                if case .failed = session.phase {
                                    playbackFailure = true; break
                                }
                                let position = session.player.currentTime().seconds
                                if position.isFinite {
                                    maximumPosition = max(maximumPosition, position)
                                }
                                let duration = session.timelineState.durationSeconds
                                if duration > 0 {
                                    target = min(input.panorama == true ? 36 : 12, max(0.1, duration - 0.3))
                                }
                                if firstFrame != nil, maximumPosition >= target {
                                    break
                                }
                            }
                        }
                        let events = session?.player.currentItem?.accessLog()?.events ?? []
                        let stalls = events.reduce(0) { $0 + $1.numberOfStalls }
                        let observed = events.last?.observedBitrate ?? 0
                        // 暂停会恢复原音频类别，必须在暂停前记录播放阶段；解码尺寸不能由清单档位猜测。
                        let playingAudioCategory = AVAudioSession.sharedInstance().category.rawValue
                        let decodedSize = session?.panoramaLastFrame.map {
                            [CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0)]
                        }
                        var panoramaEvidence: [String: Any] = [:]
                        if input.panorama == true, let session, firstFrame != nil {
                            session.pause()
                            let before = session.panoramaWindowRequests
                            try await Task.sleep(for: .seconds(4))
                            panoramaEvidence["noGenerationBeforePlay"] = noGenerationBeforePlay
                            panoramaEvidence["pauseStopsWindowRequests"] = before == session.panoramaWindowRequests
                            panoramaEvidence["windowRequests"] = before
                            panoramaEvidence["itemInstalls"] = session.panoramaItemInstallCount
                            panoramaEvidence["samePlayerItem"] = session.panoramaItemInstallCount == 1
                            for step in 0 ..< 4 {
                                if step == 1 {
                                    session.panoramaViewport = session.panoramaViewport.dragged(x: 0.22, y: -0.06)
                                }
                                if step == 2 {
                                    session.panoramaViewport = session.panoramaViewport.zoomed(scale: 1.8)
                                }
                                if step == 3 {
                                    session.panoramaViewport = session.panoramaViewport.toggledProjection()
                                    panoramaEvidence["littlePlanetProjection"] = session.panoramaViewport.isLittlePlanet
                                    panoramaEvidence["littlePlanetZoom"] = session.panoramaViewport.fieldOfView
                                }
                                let name = "panorama-\(run.uuidString)-\(index)-\(step).png"
                                let url = URL.documentsDirectory.appending(path: name)
                                session.panoramaCaptureURL = url
                                for _ in 0 ..< 100 where session.panoramaCapturedURL != url {
                                    try await Task.sleep(for: .milliseconds(50))
                                }
                                panoramaEvidence["capture\(step)"] = session.panoramaCapturedURL == url
                            }
                        }
                        let passed = firstFrame != nil && maximumPosition >= target && !playbackFailure
                            && (input.panorama != true || (panoramaEvidence["noGenerationBeforePlay"] as? Bool == true
                                    && panoramaEvidence["pauseStopsWindowRequests"] as? Bool == true
                                    && panoramaEvidence["samePlayerItem"] as? Bool == true
                                    && panoramaEvidence["littlePlanetProjection"] as? Bool == true
                                    && (0 ..< 4).allSatisfy { panoramaEvidence["capture\($0)"] as? Bool == true }))
                        var row: [String: Any] = ["index": index + 1, "group": sample.group, "assetID": id,
                                                  "passed": passed, "elapsedSeconds": elapsed, "positionSeconds": maximumPosition,
                                                  "targetPositionSeconds": target, "playerFailed": playbackFailure, "stalls": stalls,
                                                  "observedBitrate": observed, "indicatedBitrate": events.last?.indicatedBitrate ?? 0,
                                                  "bytes": events.reduce(Int64(0)) { $0 + $1.numberOfBytesTransferred },
                                                  "origin": selectedOrigin, "transport": selectedTransport]
                        row["metadataSource"] = metadataSource
                        row["networkSelection"] = media.videoNetworkDiagnostics(originalBitrate: session?.originalBitrateEstimate)
                        row["networkSelectionAtOpen"] = session?.networkSelectionAtOpen ?? [:]
                        row["panorama"] = panoramaEvidence
                        row["audioCodec"] = session?.metadata?.audioCodec ?? "unknown"
                        row["playerMuted"] = session?.player.isMuted ?? true
                        row["audioCategory"] = playingAudioCategory
                        row["decodedSize"] = decodedSize
                        if let firstFrame {
                            row["openToFirstFrameSeconds"] = firstFrame
                        }
                        if let requested = explicitPlayRequestSeconds {
                            row["explicitPlayRequestSecondsFromOpen"] = requested
                            if let firstFrame {
                                if firstFrame >= requested {
                                    row["playIntentToFirstFrameSeconds"] = firstFrame - requested
                                } else {
                                    // 已拼接 MP4 可能在暂停时预解码首帧，不能把负时间改写成零延迟。
                                    row["firstFrameBeforeExplicitPlay"] = true
                                }
                            }
                        }
                        rows.append(row)
                        close()
                        selectedID = nil; session = nil
                        write("running")
                        // 顺序执行，等正常视图销毁及租约释放；不叠加播放器或并行转码压力。
                        try await Task.sleep(for: .milliseconds(700))
                    }
                    let passed = rows.count == input.samples.count && rows.allSatisfy { $0["passed"] as? Bool == true }
                    write(passed ? "passed" : "failed")
                    complete(passed)
                } catch {
                    close()
                    report["failure"] = "inputAccountForegroundOrPlaybackInterrupted"
                    write("interrupted")
                    complete(false)
                }
            }
        }

        /// 写入仅本次 UUID 的私人报告；不含凭据、媒体路径或文件名。
        private func write(_ state: String) {
            var value = report
            value["state"] = state; value["rows"] = rows; value["completed"] = rows.count
            value["recordedAt"] = Date().timeIntervalSince1970
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return }
            try? data.write(to: URL.documentsDirectory.appendingPathComponent("remmich-video-cohort-result-\(run.uuidString).json"), options: .atomic)
        }

        /// 仅用于验收限速过滤器定位 Wi-Fi IPv4；不发送到服务端或日志。
        private static func wifiIPv4() -> String? {
            var pointer: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&pointer) == 0 else { return nil }
            defer { freeifaddrs(pointer) }
            var cursor = pointer
            while let item = cursor {
                defer { cursor = item.pointee.ifa_next }
                guard String(cString: item.pointee.ifa_name) == "en0", let address = item.pointee.ifa_addr,
                      address.pointee.sa_family == UInt8(AF_INET) else { continue }
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
                return String(cString: buffer)
            }
            return nil
        }
    }
#endif
