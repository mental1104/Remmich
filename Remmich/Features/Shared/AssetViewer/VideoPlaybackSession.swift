import AVFoundation
import AVKit
import Foundation
import Observation
import OSLog
import UIKit

nonisolated enum VideoPlaybackDynamicRange: String, Equatable, Sendable {
    case sdr = "SDR"
    case hdr = "HDR"
    case dolbyVision = "DV"
}

nonisolated struct VideoPlaybackMetadata: Equatable, Sendable {
    var fileSizeBytes: Int?
    let pixelSize: MediaPixelSize
    let frameRate: Double?
    let videoCodec: String?
    let videoBitrate: Double?
    let audioCodec: String?
    let dynamicRange: VideoPlaybackDynamicRange
}

nonisolated struct VideoPlaybackBufferState: Equatable, Sendable {
    let secondsAhead: Double
    let isEmpty: Bool
    let isFull: Bool
    let isLikelyToKeepUp: Bool

    static let empty = VideoPlaybackBufferState(
        secondsAhead: 0,
        isEmpty: true,
        isFull: false,
        isLikelyToKeepUp: false
    )
}

nonisolated struct VideoPlaybackTimelineState: Equatable, Sendable {
    let positionSeconds: Double
    let durationSeconds: Double
    let bufferedUntilSeconds: Double

    static let empty = VideoPlaybackTimelineState(
        positionSeconds: 0,
        durationSeconds: 0,
        bufferedUntilSeconds: 0
    )
}

nonisolated enum VideoPlaybackFailure: Equatable, Sendable {
    case authentication
    case unavailable
    case network(retryable: Bool)
    case unsupportedMedia
    case playbackServiceReset
    case invalidRange
    case audioSession
    case firstFrameTimedOut
    case photoSourcePending
    case connectionRequired
    case unknown

    var allowsRetry: Bool {
        switch self {
        case let .network(retryable):
            retryable
        case .playbackServiceReset, .invalidRange, .audioSession, .firstFrameTimedOut, .photoSourcePending, .connectionRequired:
            true
        case .authentication, .unavailable, .unsupportedMedia, .unknown:
            false
        }
    }
}

nonisolated enum VideoPlaybackPhase: Equatable, Sendable {
    case preparing
    case playing
    case paused
    case seeking(resumePlayback: Bool)
    case failed(VideoPlaybackFailure)
    case suspended
}

/// 单个资产的原生播放、音频与取消边界；全景只增加同一 item 的像素输出与按需窗口。
@MainActor
@Observable
final class VideoPlaybackSession {
    private static let logger = Logger(
        subsystem: "io.github.ender-wang.Remmich",
        category: "VideoPlaybackSession"
    )

    let assetID: String
    let player: AVPlayer
    private(set) var panoramaKind: PanoramaVideoKind = .flat
    var panoramaViewport = PanoramaViewport()
    private(set) var panoramaVideoOutput: AVPlayerItemVideoOutput?
    @ObservationIgnored private(set) var panoramaLastFrame: CVPixelBuffer?
    #if DEBUG
        private(set) var panoramaWindowRequests = 0
        private(set) var panoramaItemInstallCount = 0
        var panoramaCaptureURL: URL?
        private(set) var panoramaCapturedURL: URL?
        /// url 为 App Documents 内的显式验收输出；只记录成功完成的 GPU 截图。
        func panoramaCaptureCompleted(_ url: URL) {
            guard !isClosed, panoramaCaptureURL == url else { return }
            panoramaCapturedURL = url
        }
    #endif
    var hasDisplayedVideoFrame: Bool {
        displayedVideoFrame
    }

    private(set) var panoramaMessage: String?
    private(set) var panoramaDuration: Double?
    private var panoramaSource: Insta360HLSPlayback?
    private var panoramaTask: Task<Void, Never>?
    private var panoramaStartTask: Task<Void, Never>?
    private var panoramaStartID = UUID()
    private var panoramaComplete = false
    private var preparationEndpoint: URL?

    var isPanorama: Bool {
        panoramaKind != .flat
    }

    /// kind 来自当前详情与投影元数据；只能在安装 item 前选择，避免把鱼眼当成全景。
    func configurePanorama(_ kind: PanoramaVideoKind, originalBitrate: Double? = nil) {
        guard playerItem == nil else { return }
        panoramaKind = kind
        self.originalBitrate = originalBitrate
    }

    /// Metal 初始化失败不能被报告成首帧成功；错误只作用于当前有效会话。
    func panoramaRenderingFailed() {
        fail(.unsupportedMedia, generation: generation)
    }

    /// frame 来自 output 当前解码输出；会话保留一帧供暂停时视图重建使用，不触发逐帧 SwiftUI 更新。
    func retainPanoramaFrame(_ frame: CVPixelBuffer, from output: AVPlayerItemVideoOutput) {
        guard !isClosed, output === panoramaVideoOutput else { return }
        panoramaLastFrame = frame
    }

    /// 只读详情身份失败时保留可重试错误，不能把未知 INSV 猜成普通视频。
    func sourceMetadataFailed() {
        fail(.network(retryable: true), generation: generation)
    }

    /// 仅生成完成的 HLS 范围可以跳转；未知范围为零，绝不以完整素材时长授权未来 seek。
    var seekableUntilSeconds: Double {
        guard panoramaKind == .insta360 else { return timelineState.durationSeconds }
        return playerItem?.seekableTimeRanges.map { CMTimeRangeGetEnd($0.timeRangeValue).seconds }
            .filter(\.isFinite).max() ?? 0
    }

    private(set) var phase: VideoPlaybackPhase = .preparing
    private(set) var metadata: VideoPlaybackMetadata?
    private(set) var bufferState = VideoPlaybackBufferState.empty
    private(set) var timelineState = VideoPlaybackTimelineState.empty
    private(set) var generation = 0
    private(set) var isClosed = false
    private(set) var isPictureInPictureEngaged = false

    private let audioSession: any ViewerAudioSessionControlling
    private var streamSource: AuthenticatedVideoStreamSource?
    private var playerItem: AVPlayerItem?
    private var observations: [NSKeyValueObservation] = []
    private var notificationTokens: [NSObjectProtocol] = []
    private var periodicTimeObserver: Any?
    private var metadataTask: Task<Void, Never>?
    private var transportRecoveryTask: Task<Void, Never>?
    private var firstFrameWatchdog: Task<Void, Never>?
    private var displayedVideoFrame = false
    private var endedBeforeFirstFrame = false
    private weak var preparationMedia: MediaLibraryController?
    private var preparationScope: MediaAccountScope?
    private var preparationAccountGeneration = UUID()
    private var selectedNativeHLS = false
    private var forkPlayback: ForkHLSPlayback?
    private var playbackOpenID = UUID()
    private var hlsStartupCapReleased = false
    private var attemptedOriginalRecovery = false
    private var originalBitrate: Double?
    #if DEBUG
        private(set) var networkSelectionAtOpen: [String: Any] = [:]
    #endif
    var originalBitrateEstimate: Double? {
        originalBitrate
    }

    private var usingOriginalTransport = false
    private var attemptedAdaptiveRecovery = false
    private var originalFallbackPending = false
    private var audioActivationTask: Task<Void, Never>?
    private var intendedPlayback = true
    private var savedPosition: Double = 0
    private var contentLengthBytes: Int?
    private var resumesPreparationAfterSuspension = false
    private var seekSequence = 0
    private var bufferingSeekTarget: Double?
    private var lastLoggedBufferSummary: String?
    @ObservationIgnored private var nowPlayingTitle: String?
    @ObservationIgnored private var nowPlayingArtwork: Data?
    @ObservationIgnored private weak var nowPlayingArtworkSource: UIImage?
    @ObservationIgnored private var nowPlayingArtworkTask: Task<Void, Never>?
    @ObservationIgnored private var nowPlayingArtworkToken = UUID()
    #if DEBUG
        @ObservationIgnored private var playbackDiagnostics: VideoPreparationDiagnostics?
    #endif

    private let revision: Date?

    init(assetID: String, revision: Date? = nil, audioSession: any ViewerAudioSessionControlling = ViewerAudioSessionController()) {
        self.assetID = assetID
        self.revision = revision
        self.audioSession = audioSession
        player = AVPlayer()
        player.automaticallyWaitsToMinimizeStalling = true
    }

    var isPlaybackIntended: Bool {
        intendedPlayback && !isClosed
    }

    /// Opted into only by the ordinary full viewer, never muted previews.
    func updateNowPlayingTitle(filename: String?, caption: String?) {
        guard !isClosed else { return }
        let title = ViewerVideoNowPlayingMetadata.title(filename: filename, caption: caption)
        guard nowPlayingTitle != title else { return }
        nowPlayingTitle = title
        if let item = player.currentItem {
            applyNowPlayingMetadata(to: item)
        }
    }

    func updateNowPlayingArtwork(_ image: UIImage, onlyIfMissing: Bool = false) {
        guard !isClosed, nowPlayingTitle != nil,
              !onlyIfMissing || nowPlayingArtwork == nil,
              nowPlayingArtworkSource !== image
        else { return }
        nowPlayingArtworkSource = image
        nowPlayingArtworkTask?.cancel()
        let token = UUID()
        nowPlayingArtworkToken = token
        nowPlayingArtworkTask = Task { @MainActor [weak self] in
            let data = await ViewerVideoNowPlayingMetadata.artwork(from: image)
            guard !Task.isCancelled, let self, !isClosed, nowPlayingArtworkToken == token else { return }
            nowPlayingArtworkTask = nil
            nowPlayingArtwork = data
            if let item = player.currentItem {
                applyNowPlayingMetadata(to: item)
            }
        }
    }

    private func applyNowPlayingMetadata(to item: AVPlayerItem) {
        guard let nowPlayingTitle else { return }
        item.externalMetadata = ViewerVideoNowPlayingMetadata.items(title: nowPlayingTitle, artwork: nowPlayingArtwork)
    }

    /// media 是当前账号的媒体入口；INSV 的 autoplay=false 只绑定会话，不发出任何生成请求。
    func prepare(using media: MediaLibraryController, autoplay: Bool = true) async {
        guard !isClosed, !Task.isCancelled else { return }
        if panoramaKind == .insta360, !autoplay {
            preparationMedia = media
            preparationScope = media.scope
            preparationAccountGeneration = media.management.generation
            preparationEndpoint = media.activeAPIURL
            intendedPlayback = false
            phase = .paused
            return
        }
        playbackOpenID = UUID()
        attemptedAdaptiveRecovery = false
        var originalTransport = media.shouldPreferOriginalVideo(originalBitrate: originalBitrate)
        #if DEBUG
            networkSelectionAtOpen = media.videoNetworkDiagnostics(originalBitrate: originalBitrate)
        #endif
        #if DEBUG
            // The UUID-bound acceptance override is separate from measured production LAN preference.
            if LiveDeviceAcceptanceProbe.current != nil, ProcessInfo.processInfo.arguments.contains("-remmich-video-original") {
                originalTransport = revision.map { media.prefersOriginalVideoTransport(assetID: assetID, revision: $0) } ?? false
            }
        #endif
        attemptedOriginalRecovery = originalTransport
        #if DEBUG
            playbackDiagnostics = autoplay ? VideoPreparationDiagnostics() : nil
        #endif
        await prepareItem(using: media, autoplay: autoplay, originalTransport: originalTransport)
    }

    private func prepareItem(using media: MediaLibraryController, autoplay: Bool, originalTransport: Bool,
                             preservingRecoveryTask: Bool = false) async
    {
        guard !isClosed, !Task.isCancelled else { return }
        generation += 1
        let preparationGeneration = generation
        resetItem(preservingRecoveryTask: preservingRecoveryTask)
        preparationMedia = media
        preparationScope = media.scope
        preparationAccountGeneration = media.management.generation
        preparationEndpoint = media.activeAPIURL
        phase = .preparing
        panoramaMessage = nil
        #if DEBUG
            playbackDiagnostics?.mark(originalTransport ? "originalAttemptStarted" : "preferredAttemptStarted")
        #endif
        intendedPlayback = autoplay
        resumesPreparationAfterSuspension = false

        do {
            try Task.checkCancellation()
            var local: AVPlayerItem?
            var selectedOrigin = MediaReadOrigin.immichResource
            if panoramaKind == .insta360 {
                // 原始双鱼眼和本地匹配不得进入普通解码路径。
            } else if let library = media.savedPhotosLibrary {
                local = try await savedVideoItem(in: library)
                selectedOrigin = .devicePhotos
            } else if let revision {
                if let item = try await preferredPhotoPlayerItem(using: media, revision: revision, generation: preparationGeneration) {
                    local = item
                    selectedOrigin = .devicePhotos
                } else {
                    try Task.checkCancellation()
                    local = try await media.exports.localVideoAsset(assetID: assetID, revision: revision, tier: .playback)
                        .map { AVPlayerItem(asset: $0) }
                }
            }
            try Task.checkCancellation()
            guard accepts(generation: preparationGeneration) else { return }
            #if DEBUG
                playbackDiagnostics?.mark(originalTransport ? "originalSourceResolved" : "sourceResolved")
            #endif
            let item: AVPlayerItem
            if panoramaKind == .insta360 {
                let source = try Insta360HLSPlayback(configuration: media.insta360StreamConfiguration(assetID: assetID))
                panoramaSource = source
                try await awaitPanoramaReady(source, generation: preparationGeneration)
                try Task.checkCancellation()
                guard accepts(generation: preparationGeneration), intendedPlayback else { throw CancellationError() }
                let conservePanorama = !media.shouldPreferOriginalVideo(originalBitrate: 5_000_000)
                item = try AVPlayerItem(asset: source.asset(conserveBandwidth: conservePanorama))
                #if DEBUG
                    VideoCohortAcceptance.current?.transport(conservePanorama ? "insta360LowHLS" : "insta360AdaptiveHLS")
                #endif
                selectedNativeHLS = true
            } else if let local {
                item = local
            } else {
                try Task.checkCancellation()
                let configuration = try media.videoStreamConfiguration(assetID: assetID, original: originalTransport)
                let reusable = originalTransport ? nil : try await media.forkHLSPlayback(assetID: assetID, playbackID: playbackOpenID)
                try Task.checkCancellation()
                guard accepts(generation: preparationGeneration), media.scope == preparationScope,
                      media.management.generation == preparationAccountGeneration else { throw CancellationError() }
                if let revision, !media.localMediaMatches.permitsImmichFallback(assetID: assetID, revision: revision) {
                    throw LocalPhotoDisplayEvidencePending.photoSourceNotConfirmed
                }
                let hls: AVURLAsset? = if let reusable {
                    try reusable.asset()
                } else {
                    originalTransport ? nil : try await AuthenticatedVideoStreamSource.nativeHLSAssetIfNeeded(configuration: configuration)
                }
                forkPlayback = reusable
                if originalTransport {
                    usingOriginalTransport = true
                    item = try AVPlayerItem(asset: AuthenticatedVideoStreamSource.nativeOriginalAsset(configuration: configuration))
                    #if DEBUG
                        LiveDeviceAcceptanceProbe.current?.videoTransportSelected("nativeAuthenticatedOriginal")
                    #endif
                } else if let hls {
                    item = AVPlayerItem(asset: hls)
                    selectedNativeHLS = true
                    #if DEBUG
                        playbackDiagnostics?.mark(reusable == nil ? "legacyNativeHLS" : "singleSessionNativeHLS")
                        LiveDeviceAcceptanceProbe.current?.videoTransportSelected(reusable == nil ? "nativeAuthenticatedHLS" : "singleSessionNativeHLS")
                    #endif
                } else {
                    let source = try AuthenticatedVideoStreamSource(
                        configuration: configuration,
                        contentLengthChanged: { [weak self] length in
                            Task { @MainActor [weak self] in
                                self?.updateContentLength(length, generation: preparationGeneration)
                            }
                        }
                    )
                    guard accepts(generation: preparationGeneration) else {
                        source.invalidate()
                        return
                    }

                    item = AVPlayerItem(asset: source.asset)
                    streamSource = source
                    #if DEBUG
                        LiveDeviceAcceptanceProbe.current?.videoTransportSelected(originalTransport ? "authenticatedOriginalByteRanges" : "authenticatedByteRanges")
                    #endif
                }
            }
            try Task.checkCancellation()
            guard accepts(generation: preparationGeneration) else { return }
            if let revision {
                media.recordVideoMediaOrigin(selectedOrigin, assetID: assetID, revision: revision)
            }
            #if DEBUG
                LiveDeviceAcceptanceProbe.current?.videoSourceSelected(selectedOrigin)
            #endif
            applyNowPlayingMetadata(to: item)
            item.preferredForwardBufferDuration = 10
            hlsStartupCapReleased = false
            if selectedNativeHLS {
                item.preferredPeakBitRate = panoramaKind == .insta360 ? 500_000 : 1_500_000
            }
            if isPanorama {
                attachPanoramaOutput(to: item)
            }
            #if DEBUG
                if isPanorama {
                    panoramaItemInstallCount += 1
                }
            #endif
            playerItem = item
            installObservers(for: item, generation: preparationGeneration)
            player.replaceCurrentItem(with: item)
            #if DEBUG
                playbackDiagnostics?.mark(originalTransport ? "originalItemInstalled" : "itemInstalled", origin: selectedOrigin.rawValue)
            #endif
            installPeriodicTimeObserver(generation: preparationGeneration)
            metadataTask = Task { @MainActor [weak self] in
                await self?.loadMetadata(
                    from: item.asset,
                    generation: preparationGeneration
                )
            }
            if !autoplay {
                phase = .paused
            }
            if autoplay {
                if usingOriginalTransport {
                    watchOriginalFirstFrame(generation: preparationGeneration)
                } else if selectedNativeHLS || isPanorama {
                    watchNativeHLSFirstFrame(generation: preparationGeneration)
                }
            }
            try await startPlayback(generation: preparationGeneration)
            if panoramaKind == .insta360, intendedPlayback {
                startPanoramaWindows()
            }
        } catch is CancellationError {
            return
        } catch {
            if panoramaKind == .insta360, case let .unavailable(code) = error as? AuthenticatedVideoStreamError {
                panoramaMessage = code == 404 ? "服务端未提供全景流接口，或素材已不可用。请重试。"
                    : code == 400 ? "这段素材不是受支持的 INSV。"
                    : "全景生成失败、服务忙碌或素材布局不受支持。请重试。"
                fail(.network(retryable: true), generation: preparationGeneration)
            } else {
                if panoramaKind == .insta360, !(error is PanoramaStreamFailure) {
                    panoramaMessage = Self.normalizedFailure(for: error) == .authentication
                        ? "账号认证已失效，请重新连接。" : "全景服务中断或等待超时，请重试。"
                }
                fail(error, generation: preparationGeneration)
            }
        }
    }

    #if DEBUG
        /// 仅测试宿主使用本地合成 MP4；不接收远端地址、账号或凭据，复用同一输出安装与原生时钟。
        func installPanoramaFixture(_ url: URL) {
            guard url.isFileURL, !isClosed else { return }
            generation += 1
            resetItem()
            panoramaKind = .equirectangular
            let item = AVPlayerItem(url: url)
            attachPanoramaOutput(to: item)
            playerItem = item
            installObservers(for: item, generation: generation)
            player.replaceCurrentItem(with: item)
            installPeriodicTimeObserver(generation: generation)
            intendedPlayback = false
            phase = .paused
        }
    #endif

    /// item 为即将安装的唯一播放器条目；输出 BGRA SDR 供 Metal 使用，不宣称支持 HDR/EDR 保真。
    private func attachPanoramaOutput(to item: AVPlayerItem) {
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        output.suppressesPlayerRendering = true
        item.add(output)
        panoramaVideoOutput = output
    }

    /// source 为本账号控制通道，generation 为当前 item 世代；最多等待两分钟首窗，忙碌采用有界退避。
    private func awaitPanoramaReady(_ source: Insta360HLSPlayback, generation expected: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        var requested = false
        var failures = 0
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard accepts(generation: expected), intendedPlayback else { throw CancellationError() }
            do {
                #if DEBUG
                    if !requested {
                        panoramaWindowRequests += 1
                    }
                #endif
                let status = try await source.status(requesting: requested ? nil : 0)
                try Task.checkCancellation()
                guard accepts(generation: expected), intendedPlayback else { throw CancellationError() }
                requested = true
                failures = 0
                panoramaDuration = status.durationSeconds
                panoramaComplete = status.complete
                if status.state == "failed" {
                    panoramaMessage = "全景生成失败或 INSV 布局不受支持。请重试。"
                    throw PanoramaStreamFailure.generation
                }
                if status.state == "ready" {
                    panoramaMessage = nil
                    return
                }
                panoramaMessage = "正在生成全景播放片段…"
            } catch let error as AuthenticatedVideoStreamError {
                guard case let .unavailable(code) = error, code == 429 || code == 503, failures < 5 else { throw error }
                failures += 1
                panoramaMessage = "全景服务忙碌，正在等待…"
            }
            try await Task.sleep(for: .seconds(min(8, 2 << min(failures, 2))))
        }
        panoramaMessage = "等待全景首段超时，请重试。"
        throw AuthenticatedVideoStreamError.hlsInitializationTimedOut
    }

    /// 按实际播放进度每两秒申请下一有界窗口；暂停、换片、换号、换地址立即退出，不重建播放器。
    private func startPanoramaWindows() {
        guard panoramaTask == nil, !panoramaComplete, let source = panoramaSource else { return }
        let expected = generation
        panoramaTask = Task { @MainActor [weak self] in
            var failures = 0
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(failures == 0 ? 2 : min(16, 1 << failures)))
                    guard let self, accepts(generation: expected), intendedPlayback else { return }
                    let seconds = player.currentTime().seconds
                    #if DEBUG
                        panoramaWindowRequests += 1
                    #endif
                    let status = try await source.status(requesting: seconds.isFinite ? max(0, seconds) : 0)
                    try Task.checkCancellation()
                    guard accepts(generation: expected), intendedPlayback else { return }
                    panoramaDuration = status.durationSeconds
                    panoramaComplete = status.complete
                    if status.state == "failed" {
                        panoramaMessage = "全景生成失败或 INSV 布局不受支持。请重试。"
                        throw PanoramaStreamFailure.generation
                    }
                    failures = 0
                    if status.complete {
                        panoramaTask = nil; return
                    }
                } catch is CancellationError { return }
                catch {
                    guard let self, !Task.isCancelled, accepts(generation: expected), intendedPlayback else { return }
                    if case .unauthorized = error as? AuthenticatedVideoStreamError {
                        panoramaMessage = "账号认证已失效，请重新连接。"
                        fail(.authentication, generation: expected); return
                    }
                    failures += 1
                    if failures >= 5 || error is PanoramaStreamFailure {
                        if !(error is PanoramaStreamFailure) {
                            panoramaMessage = "全景服务中断，请重试。"
                        }
                        panoramaTask = nil
                        fail(.network(retryable: true), generation: expected)
                        return
                    }
                }
            }
        }
    }

    /// A cold source-index restore is not an unavailable video. Stay in preparing while
    /// this account's source policy changes, then retry the normal validated reader.
    /// No timer-driven HTTP loop or substitution of known Photos media is permitted.
    private func preferredPhotoPlayerItem(using media: MediaLibraryController, revision: Date,
                                          generation expectedGeneration: Int) async throws -> AVPlayerItem?
    {
        let scope = media.scope
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while true {
            try Task.checkCancellation()
            guard accepts(generation: expectedGeneration), media.scope == scope else { throw CancellationError() }
            let sourceRevision = media.localMediaMatches.revision
            do {
                return try await media.localPhotoPlayerItem(assetID: assetID, revision: revision)
            } catch let issue as LocalPhotoDisplayEvidencePending where issue == .photoSourceNotConfirmed {
                #if DEBUG
                    if let probe = LiveDeviceAcceptanceProbe.current {
                        let matching = media.localMediaMatches
                        let saved = matching.association(assetID: assetID, revision: revision)
                        probe.videoSourceGate([
                            "enabled": matching.enabled, "policyReady": matching.sourcePolicyReady,
                            "knownPhotosIdentity": matching.hasLocalPhotoIdentity(assetID: assetID, revision: revision),
                            "savedAssociation": saved != nil,
                            "savedVersionKnown": saved?.localIdentity.modificationDate != nil,
                            "savedKindIsVideo": saved?.localIdentity.mediaKind == .video,
                            "online": media.activeAPIURL != nil,
                            "immichFallbackAllowed": matching.permitsImmichFallback(assetID: assetID, revision: revision),
                        ])
                    }
                #endif
                // Retry only on a real source-state change, not every polling interval.
                while media.localMediaMatches.revision == sourceRevision {
                    try Task.checkCancellation()
                    guard accepts(generation: expectedGeneration), media.scope == scope else { throw CancellationError() }
                    guard ContinuousClock.now < deadline else { throw issue }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard ContinuousClock.now < deadline else { throw issue }
            }
        }
    }

    private func savedVideoItem(in library: SavedPhotosLibrary) async throws -> AVPlayerItem {
        guard let asset = library.item(timelineID: assetID),
              let item = try await SavedPhotosLibrary.video(asset, network: true)
        else { throw SavedPhotosMediaError.unavailable }
        return item
    }

    /// 恢复同一 item；INSV 首次播放才在可取消任务中申请首窗，暂停后不会在后台迟到起播。
    func play() async {
        if panoramaKind == .insta360, playerItem == nil, !isClosed, !phase.isFailed,
           panoramaStartTask == nil, let media = preparationMedia
        {
            intendedPlayback = true
            phase = .preparing
            let startID = UUID()
            panoramaStartID = startID
            panoramaStartTask = Task { @MainActor [weak self, weak media] in
                guard let self, let media else { return }
                await prepare(using: media)
                // 快速暂停再播放后，旧任务完成不能清掉新任务的取消句柄。
                if panoramaStartID == startID {
                    panoramaStartTask = nil
                }
            }
            return
        }
        guard !isClosed,
              playerItem != nil,
              phase != .playing,
              !phase.isFailed
        else { return }
        intendedPlayback = true
        do {
            try await audioSession.activate()
            guard !isClosed, intendedPlayback else {
                releaseAudioSessionUnlessPictureInPicture()
                return
            }
            player.play()
            if isPanorama, !displayedVideoFrame {
                watchNativeHLSFirstFrame(generation: generation)
            }
            if panoramaKind == .insta360 {
                startPanoramaWindows()
            }
        } catch {
            intendedPlayback = false
            phase = .failed(.audioSession)
        }
    }

    /// 撤销播放意图并取消所有 INSV 控制请求；已被服务端接收的单个窗口由服务端有界收尾。
    func pause() {
        panoramaTask?.cancel(); panoramaTask = nil
        panoramaStartTask?.cancel(); panoramaStartTask = nil
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = nil
        guard !isClosed, !phase.isFailed else { return }
        intendedPlayback = false
        audioActivationTask?.cancel()
        audioActivationTask = nil
        saveCurrentPosition()
        player.pause()
        releaseAudioSessionUnlessPictureInPicture()
        if playerItem != nil || panoramaKind == .insta360 {
            phase = .paused
        }
    }

    /// seconds 为用户选择的秒数；INSV 只允许已公布 seekable 范围，不申请未来转码。
    func seek(to requestedSeconds: Double) async {
        let seconds = panoramaKind == .insta360 ? min(requestedSeconds, max(0, seekableUntilSeconds - 0.1)) : requestedSeconds
        guard !isClosed, playerItem != nil, seconds.isFinite else { return }
        seekSequence += 1
        let sequence = seekSequence
        let resumePlayback = intendedPlayback
        phase = .seeking(resumePlayback: resumePlayback)
        bufferingSeekTarget = max(0, seconds)
        updateTimelineState(currentSeconds: seconds, generation: generation)
        await player.seek(
            to: CMTime(seconds: max(0, seconds), preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
        guard !isClosed, sequence == seekSequence else { return }
        if isPanorama {
            panoramaVideoOutput?.requestNotificationOfMediaDataChange(withAdvanceInterval: 0)
        }
        bufferingSeekTarget = nil
        updateTimelineState(currentSeconds: player.currentTime().seconds, generation: generation)
        savedPosition = max(0, seconds)
        if resumePlayback {
            await play()
        } else {
            phase = .paused
        }
    }

    func sceneDidEnterBackground() {
        if isPanorama {
            suspend(); return
        }
        guard !isPictureInPictureEngaged else { return }
        // AVKit owns the handoff for an already-playing video. Preserve the
        // existing suspension/cancellation behavior for unfinished preparation
        // and seeks, which must not start playing later in the background.
        if phase == .preparing || phase.isSeeking {
            suspend()
        }
    }

    /// 前后台或交互挂起同时退休 INSV 生成任务，恢复必须经过前台播放意图。
    func suspend() {
        panoramaTask?.cancel(); panoramaTask = nil
        panoramaStartTask?.cancel(); panoramaStartTask = nil
        guard !isClosed, phase != .suspended, !phase.isFailed else { return }
        resumesPreparationAfterSuspension = phase == .preparing
        seekSequence += 1
        intendedPlayback = false
        audioActivationTask?.cancel()
        audioActivationTask = nil
        saveCurrentPosition()
        player.pause()
        audioSession.deactivate()
        phase = .suspended
    }

    func resumeFromSuspension() async {
        guard !isClosed, phase == .suspended else { return }
        let resumesPreparation = resumesPreparationAfterSuspension
        resumesPreparationAfterSuspension = false
        if resumesPreparation {
            phase = .preparing
            intendedPlayback = true
            await play()
            return
        }
        phase = .paused
    }

    /// media 为当前有效账号；INSV 重试同样由可取消首窗任务拥有，缓存失效时从已知零点重新起播。
    func retry(using media: MediaLibraryController) async {
        guard !isClosed, case .failed = phase else { return }
        if panoramaKind == .insta360 {
            panoramaStartTask?.cancel(); panoramaStartTask = nil
            resetItem()
            savedPosition = 0
            await prepare(using: media, autoplay: false)
            await play()
            return
        }
        await prepare(using: media)
    }

    func close() {
        guard !isClosed else { return }
        #if DEBUG
            playbackDiagnostics?.mark("closed")
            playbackDiagnostics = nil
        #endif
        isClosed = true
        isPictureInPictureEngaged = false
        generation += 1
        seekSequence += 1
        intendedPlayback = false
        audioActivationTask?.cancel()
        audioActivationTask = nil
        saveCurrentPosition()
        panoramaStartTask?.cancel(); panoramaStartTask = nil
        resetItem()
        nowPlayingTitle = nil
        nowPlayingArtworkTask?.cancel()
        nowPlayingArtworkTask = nil
        nowPlayingArtworkToken = UUID()
        nowPlayingArtwork = nil
        nowPlayingArtworkSource = nil
        audioSession.deactivate()
    }

    func pictureInPictureWillStart() {
        guard !isClosed else { return }
        // Include AVKit's start/stop transitions in audio ownership. Pausing
        // from native PiP controls must not restore the ambient category and
        // prevent those same controls from resuming in the background.
        isPictureInPictureEngaged = true
    }

    func pictureInPictureDidStop(isAppInBackground: Bool) {
        guard !isClosed, isPictureInPictureEngaged else { return }
        isPictureInPictureEngaged = false
        if isAppInBackground {
            pause()
        } else if !intendedPlayback || player.timeControlStatus == .paused {
            audioSession.deactivate()
        }
    }

    private func releaseAudioSessionUnlessPictureInPicture() {
        guard !isPictureInPictureEngaged else { return }
        audioSession.deactivate()
    }

    func markFirstFrameTimedOut(generation: Int) {
        guard accepts(generation: generation) else { return }
        panoramaTask?.cancel(); panoramaTask = nil
        if case .failed = phase {
            return
        }
        intendedPlayback = false
        audioActivationTask?.cancel()
        audioActivationTask = nil
        player.pause()
        audioSession.deactivate()
        phase = .failed(.firstFrameTimedOut)
    }

    private func startPlayback(generation: Int) async throws {
        try await audioSession.activate()
        guard accepts(generation: generation), intendedPlayback else {
            releaseAudioSessionUnlessPictureInPicture()
            return
        }
        if savedPosition > 0 {
            await player.seek(
                to: CMTime(seconds: savedPosition, preferredTimescale: 600),
                toleranceBefore: .zero,
                toleranceAfter: .zero
            )
        }
        guard accepts(generation: generation), intendedPlayback else { return }
        player.play()
    }

    private func installObservers(for item: AVPlayerItem, generation: Int) {
        observations = [
            player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
                Task { @MainActor [weak self] in
                    self?.handleTimeControlStatus(player.timeControlStatus, generation: generation)
                }
            },
            item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor [weak self] in
                    self?.handleItemStatus(item.status, error: item.error, generation: generation)
                }
            },
            item.observe(\.loadedTimeRanges, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.updateBufferState(generation: generation)
                }
            },
            item.observe(\.isPlaybackBufferEmpty, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.updateBufferState(generation: generation)
                }
            },
            item.observe(\.isPlaybackBufferFull, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.updateBufferState(generation: generation)
                }
            },
            item.observe(\.isPlaybackLikelyToKeepUp, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.updateBufferState(generation: generation)
                }
            },
        ]

        let center = NotificationCenter.default
        notificationTokens = [
            center.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handlePlaybackEnded(generation: generation)
                }
            },
            center.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self, weak item] notification in
                let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey]
                    as? any Error
                    ?? item?.error
                    ?? AuthenticatedVideoStreamError.invalidResponse
                MainActor.assumeIsolated {
                    self?.fail(error, generation: generation)
                }
            },
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] notification in
                let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let type = typeValue.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                MainActor.assumeIsolated {
                    if type == .began {
                        self?.suspend()
                    } else if type == .ended {
                        Task { @MainActor [weak self] in
                            await self?.resumeFromSuspension()
                        }
                    }
                }
            },
        ]
    }

    private func installPeriodicTimeObserver(generation: Int) {
        periodicTimeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                self?.updateTimelineState(
                    currentSeconds: time.seconds,
                    generation: generation
                )
            }
        }
    }

    private func handleTimeControlStatus(
        _ status: AVPlayer.TimeControlStatus,
        generation: Int
    ) {
        guard accepts(generation: generation) else { return }
        switch status {
        case .playing:
            intendedPlayback = true
            phase = .playing
            activateAudioForObservedPlayback(generation: generation)
        case .paused:
            guard playerItem?.status == .readyToPlay,
                  phase != .preparing,
                  phase != .suspended,
                  !phase.isFailed,
                  !phase.isSeeking
            else { return }
            intendedPlayback = false
            audioActivationTask?.cancel()
            audioActivationTask = nil
            saveCurrentPosition()
            releaseAudioSessionUnlessPictureInPicture()
            phase = .paused
        case .waitingToPlayAtSpecifiedRate:
            guard playerItem?.status == .readyToPlay,
                  phase != .suspended,
                  !phase.isFailed
            else { return }
            intendedPlayback = true
            activateAudioForObservedPlayback(generation: generation)
        @unknown default:
            break
        }
    }

    private func handleItemStatus(
        _ status: AVPlayerItem.Status,
        error: (any Error)?,
        generation: Int
    ) {
        guard accepts(generation: generation) else { return }
        if status == .failed {
            fail(error ?? AuthenticatedVideoStreamError.invalidResponse, generation: generation)
        }
    }

    private func handlePlaybackEnded(generation: Int) {
        guard accepts(generation: generation) else { return }
        endedBeforeFirstFrame = selectedNativeHLS && !displayedVideoFrame
        intendedPlayback = false
        saveCurrentPosition()
        releaseAudioSessionUnlessPictureInPicture()
        phase = .paused
    }

    private func activateAudioForObservedPlayback(generation: Int) {
        audioActivationTask?.cancel()
        audioActivationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await audioSession.activate()
                guard accepts(generation: generation), intendedPlayback,
                      player.timeControlStatus != .paused
                else {
                    releaseAudioSessionUnlessPictureInPicture()
                    return
                }
            } catch {
                guard accepts(generation: generation) else { return }
                intendedPlayback = false
                player.pause()
                phase = .failed(.audioSession)
            }
        }
    }

    private func updateBufferState(generation: Int) {
        guard accepts(generation: generation), let playerItem else { return }
        let currentSeconds = player.currentTime().seconds
        let secondsAhead = Self.bufferedSecondsAhead(
            timeRanges: playerItem.loadedTimeRanges,
            currentSeconds: currentSeconds
        )
        bufferState = VideoPlaybackBufferState(
            secondsAhead: secondsAhead,
            isEmpty: playerItem.isPlaybackBufferEmpty,
            isFull: playerItem.isPlaybackBufferFull,
            isLikelyToKeepUp: playerItem.isPlaybackLikelyToKeepUp
        )
        logBufferStateIfChanged(
            currentSeconds: currentSeconds,
            secondsAhead: secondsAhead,
            playerItem: playerItem
        )
        updateTimelineState(currentSeconds: currentSeconds, generation: generation)
    }

    private func logBufferStateIfChanged(
        currentSeconds: Double,
        secondsAhead: Double,
        playerItem: AVPlayerItem
    ) {
        let aheadBucket = Int(max(0, secondsAhead).rounded(.down)) / 5 * 5
        let summary = [
            String(aheadBucket),
            playerItem.isPlaybackBufferEmpty ? "empty" : "available",
            playerItem.isPlaybackBufferFull ? "full" : "open",
            playerItem.isPlaybackLikelyToKeepUp ? "keep-up" : "waiting",
        ].joined(separator: "|")
        guard summary != lastLoggedBufferSummary else { return }
        lastLoggedBufferSummary = summary
        let assetPrefix = assetID.prefix(8)
        Self.logger.info(
            "Video buffer asset=\(assetPrefix, privacy: .private) position=\(currentSeconds, privacy: .public)s ahead=\(secondsAhead, privacy: .public)s empty=\(playerItem.isPlaybackBufferEmpty, privacy: .public) full=\(playerItem.isPlaybackBufferFull, privacy: .public) keepUp=\(playerItem.isPlaybackLikelyToKeepUp, privacy: .public)"
        )
    }

    private func updateTimelineState(currentSeconds: Double, generation: Int) {
        guard accepts(generation: generation), let playerItem else { return }
        let position = currentSeconds.isFinite ? max(0, currentSeconds) : 0
        #if DEBUG
            if position >= 0.1 {
                playbackDiagnostics?.mark("playbackAdvanced")
            }
        #endif
        // 稳定起播后撤销初始低码率上限，继续由 AVFoundation 根据实际吞吐升降档。
        let measuredVideoThroughput = playerItem.accessLog()?.events.last?.observedBitrate ?? 0
        if selectedNativeHLS, !hlsStartupCapReleased, position >= 8,
           panoramaKind != .insta360 || measuredVideoThroughput >= 5_000_000,
           Self.bufferedSecondsAhead(timeRanges: playerItem.loadedTimeRanges, currentSeconds: position) >= 5
        {
            hlsStartupCapReleased = true
            playerItem.preferredPeakBitRate = 0
        }
        let duration = playerItem.duration.seconds
        let resolvedDuration = panoramaDuration ?? (duration.isFinite ? max(0, duration) : 0)
        #if DEBUG
            playbackDiagnostics?.samplePlayback(position: position, duration: resolvedDuration,
                                                bufferedAhead: Self.bufferedSecondsAhead(timeRanges: playerItem.loadedTimeRanges, currentSeconds: position))
        #endif
        streamSource?.updateBuffering(
            duration: resolvedDuration,
            secondsAhead: Self.bufferedSecondsAhead(
                timeRanges: playerItem.loadedTimeRanges,
                currentSeconds: bufferingSeekTarget ?? position
            )
        )
        timelineState = VideoPlaybackTimelineState(
            positionSeconds: min(position, resolvedDuration > 0 ? resolvedDuration : position),
            durationSeconds: resolvedDuration,
            bufferedUntilSeconds: Self.bufferedEndSeconds(
                timeRanges: playerItem.loadedTimeRanges,
                currentSeconds: position
            )
        )
    }

    private func updateContentLength(_ length: Int64, generation: Int) {
        guard accepts(generation: generation), length > 0 else { return }
        let byteCount = Int(clamping: length)
        contentLengthBytes = byteCount
        if let metadata {
            var updated = metadata
            updated.fileSizeBytes = byteCount
            self.metadata = updated
        }
    }

    private func loadMetadata(from asset: AVAsset, generation: Int) async {
        do {
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            guard let videoTrack = videoTracks.first else {
                // HLS may expose tracks only after a media variant becomes ready.
                // Optional inspector metadata must never stop an otherwise valid player.
                return
            }
            let audioTrackList = try await asset.loadTracks(withMediaType: .audio)
            let naturalSize = try await videoTrack.load(.naturalSize)
            let transform = try await videoTrack.load(.preferredTransform)
            let estimatedDataRate = try await videoTrack.load(.estimatedDataRate)
            let nominalFrameRate = try await videoTrack.load(.nominalFrameRate)
            let videoFourCC = await Self.codecFourCC(for: videoTrack)
            let transformedSize = naturalSize.applying(transform)
            let resolvedAudioCodec: String? = if let audioTrack = audioTrackList.first {
                await Self.codecName(for: Self.codecFourCC(for: audioTrack))
            } else {
                nil
            }
            let dynamicRange = await Self.dynamicRange(
                for: videoTrack,
                codecFourCC: videoFourCC
            )
            let loadedMetadata = VideoPlaybackMetadata(
                fileSizeBytes: contentLengthBytes,
                pixelSize: MediaPixelSize(
                    width: Int(abs(transformedSize.width.rounded())),
                    height: Int(abs(transformedSize.height.rounded()))
                ),
                frameRate: nominalFrameRate.isFinite && nominalFrameRate > 0
                    ? Double(nominalFrameRate)
                    : nil,
                videoCodec: Self.codecName(for: videoFourCC),
                videoBitrate: Double(estimatedDataRate),
                audioCodec: resolvedAudioCodec,
                dynamicRange: dynamicRange
            )
            guard accepts(generation: generation) else { return }
            metadata = loadedMetadata
        } catch {
            #if DEBUG
                LiveDeviceAcceptanceProbe.current?.videoError(error, stage: "metadata")
            #endif
            let assetPrefix = assetID.prefix(8)
            Self.logger.error(
                "Video metadata failed asset=\(assetPrefix, privacy: .private) error=\(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func fail(_ error: any Error, generation: Int) {
        #if DEBUG
            if accepts(generation: generation) {
                LiveDeviceAcceptanceProbe.current?.videoError(error, stage: "playback")
                if let events = playerItem?.errorLog()?.events {
                    LiveDeviceAcceptanceProbe.current?.videoStreamErrors(events.map { event in
                        // Do not expose the event URI, server address or free-form comment.
                        let comment = (event.errorComment ?? "").lowercased()
                        return ["code": event.errorStatusCode, "domain": event.errorDomain,
                                "playlist": comment.contains("playlist"),
                                "parse": comment.contains("pars"), "format": comment.contains("format"),
                                "unauthorized": comment.contains("401") || comment.contains("403"),
                                "segment": comment.contains("segment"), "codec": comment.contains("codec")]
                    })
                }
            }
        #endif
        guard let failure = Self.normalizedFailure(for: error) else { return }
        fail(failure, generation: generation)
    }

    /// 来自当前播放器控制器的解码显示状态；成功后撤销有界首帧检测，不以播放时钟冒充画面。
    func noteDisplayReady(_ ready: Bool, item: AVPlayerItem?) {
        guard item === playerItem, ready, !isClosed, !phase.isFailed else { return }
        displayedVideoFrame = true
        #if DEBUG
            VideoCohortAcceptance.current?.ready(true, session: self, item: item)
        #endif
        #if DEBUG
            playbackDiagnostics?.mark("firstFrameDisplayed")
        #endif
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = nil
    }

    /// A slow/unsupported LAN original retries adaptive once; the opposite escalation is never automatic.
    private func switchOriginalToAdaptive(using media: MediaLibraryController) -> Bool {
        guard usingOriginalTransport, !attemptedAdaptiveRecovery, panoramaKind != .insta360,
              !isClosed, media.scope == preparationScope, media.management.generation == preparationAccountGeneration,
              media.activeAPIURL == preparationEndpoint else { return false }
        attemptedAdaptiveRecovery = true
        originalFallbackPending = true
        saveCurrentPosition()
        let owner = generation
        let autoplay = intendedPlayback
        player.pause()
        transportRecoveryTask = Task { @MainActor [weak self, weak media] in
            guard let self, let media, accepts(generation: owner), !Task.isCancelled,
                  media.scope == preparationScope, media.management.generation == preparationAccountGeneration,
                  media.activeAPIURL == preparationEndpoint else { return }
            await prepareItem(using: media, autoplay: autoplay, originalTransport: false, preservingRecoveryTask: true)
            if generation == owner + 1 {
                transportRecoveryTask = nil
            }
        }
        return true
    }

    func videoNetworkConditionsChanged(using media: MediaLibraryController) {
        if media.shouldConserveVideoBandwidth {
            _ = switchOriginalToAdaptive(using: media)
        }
    }

    private func watchOriginalFirstFrame(generation expected: Int) {
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, accepts(generation: expected), intendedPlayback, !displayedVideoFrame else { return }
            fail(.firstFrameTimedOut, generation: expected)
        }
    }

    /// 为服务端冷转码保留三十秒首帧窗口；超时显示可重试状态，不自动改读原片。
    private func watchNativeHLSFirstFrame(generation expected: Int) {
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self, accepts(generation: expected), phase != .suspended, phase != .paused || endedBeforeFirstFrame,
                  !phase.isFailed,
                  isPanorama ? !displayedVideoFrame : Self.canRecoverHLSStartupStall(position: timelineState.positionSeconds, hasFrame: displayedVideoFrame) else { return }
            #if DEBUG
                playbackDiagnostics?.mark("hlsFirstFrameStalled")
                LiveDeviceAcceptanceProbe.current?.videoTransportSelected("nativeHLSFirstFrameStalled")
            #endif
            fail(.firstFrameTimedOut, generation: expected)
        }
    }

    nonisolated static func canRecoverHLSStartupStall(position: Double, hasFrame: Bool) -> Bool {
        !hasFrame && position.isFinite && position >= 0 && position < 0.5
    }

    nonisolated static func canRecoverHLSFormatFailure(_ error: any Error) -> Bool {
        if let error = error as? AuthenticatedVideoStreamError, error == .emptyHLSInitialization || error == .hlsInitializationTimedOut {
            return true
        }
        var current: NSError? = error as NSError
        for _ in 0 ..< 5 {
            guard let value = current else { return false }
            if value.domain == "CoreMediaErrorDomain", [1_718_449_215, -12318, -12889].contains(value.code) {
                return true
            }
            current = value.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private func fail(_ failure: VideoPlaybackFailure, generation: Int) {
        guard accepts(generation: generation), !phase.isFailed, !originalFallbackPending else { return }
        if usingOriginalTransport, let media = preparationMedia,
           [.network(retryable: true), .unsupportedMedia, .firstFrameTimedOut].contains(failure),
           switchOriginalToAdaptive(using: media)
        {
            return
        }
        saveCurrentPosition()
        intendedPlayback = false
        panoramaTask?.cancel(); panoramaTask = nil
        audioActivationTask?.cancel()
        audioActivationTask = nil
        player.pause()
        audioSession.deactivate()
        phase = .failed(failure)
    }

    private func saveCurrentPosition() {
        let seconds = player.currentTime().seconds
        if seconds.isFinite, seconds >= 0 {
            savedPosition = seconds
        }
    }

    /// 替换或关闭 item 时释放输出、私有通道与窗口任务，避免旧账号继续申请。
    private func resetItem(preservingRecoveryTask: Bool = false) {
        panoramaTask?.cancel(); panoramaTask = nil
        panoramaSource?.invalidate(); panoramaSource = nil
        panoramaVideoOutput = nil
        panoramaLastFrame = nil
        panoramaDuration = nil
        panoramaComplete = false
        if let playback = forkPlayback, let media = preparationMedia {
            let scope = preparationScope, owner = preparationAccountGeneration
            // 旧账号、旧地址的关闭回调不允许在新会话下发认证请求；遗留租约由服务端过期回收。
            Task { @MainActor [weak media] in
                guard let media, media.scope == scope, media.management.generation == owner,
                      media.activeAPIURL.map(MediaAccountScope.canonicalServerIdentity) == MediaAccountScope.canonicalServerIdentity(playback.assetRoot.deletingLastPathComponent().deletingLastPathComponent()) else { return }
                await playback.release()
            }
        }
        forkPlayback = nil
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = nil
        displayedVideoFrame = false
        endedBeforeFirstFrame = false
        if !preservingRecoveryTask {
            transportRecoveryTask?.cancel()
            transportRecoveryTask = nil
        }
        selectedNativeHLS = false
        usingOriginalTransport = false
        originalFallbackPending = false
        audioActivationTask?.cancel()
        audioActivationTask = nil
        metadataTask?.cancel()
        metadataTask = nil
        observations.removeAll()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        notificationTokens.removeAll()
        if let periodicTimeObserver {
            player.removeTimeObserver(periodicTimeObserver)
            self.periodicTimeObserver = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        playerItem = nil
        streamSource?.invalidate()
        streamSource = nil
        bufferState = .empty
        timelineState = .empty
        lastLoggedBufferSummary = nil
        bufferingSeekTarget = nil
        contentLengthBytes = nil
        seekSequence += 1
    }

    private func accepts(generation: Int) -> Bool {
        !isClosed && generation == self.generation && (preparationMedia.map {
            $0.scope == preparationScope && $0.management.generation == preparationAccountGeneration
                && $0.activeAPIURL == preparationEndpoint
        } ?? true)
    }

    nonisolated static func normalizedFailure(
        for error: any Error
    ) -> VideoPlaybackFailure? {
        // A pending Photos identity is not evidence that the video is unavailable.
        // Keep Photos as the source of truth; offer retry without silently changing source.
        if let route = error as? TimelineReadError, route == .routeUnavailable {
            return .connectionRequired
        }
        if error is PanoramaStreamFailure {
            return .network(retryable: true)
        }
        if error is LocalPhotoDisplayEvidencePending {
            return .photoSourcePending
        }
        if let streamError = error as? AuthenticatedVideoStreamError {
            return switch streamError {
            case .unauthorized: .authentication
            case let .unavailable(code): code == 429 || code >= 500 ? .network(retryable: true) : .unavailable
            case let .network(retryable): .network(retryable: retryable)
            case .invalidRange: .invalidRange
            case .emptyHLSInitialization, .hlsInitializationTimedOut: .network(retryable: true)
            case .cancelled: nil
            case .invalidRequest: .unknown
            case .invalidResponse: .network(retryable: true)
            }
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: nsError.code)
            if code == .cancelled {
                return nil
            }
            let retryable: Set<URLError.Code> = [
                .timedOut,
                .cannotFindHost,
                .cannotConnectToHost,
                .networkConnectionLost,
                .dnsLookupFailed,
                .notConnectedToInternet,
                .internationalRoamingOff,
                .callIsActive,
                .dataNotAllowed,
                .secureConnectionFailed,
            ]
            return .network(retryable: retryable.contains(code))
        }

        if nsError.domain == AVFoundationErrorDomain,
           let code = AVError.Code(rawValue: nsError.code)
        {
            switch code {
            case .mediaServicesWereReset, .decoderTemporarilyUnavailable:
                return .playbackServiceReset
            case .fileFormatNotRecognized,
                 .fileFailedToParse,
                 .decoderNotFound,
                 .decodeFailed,
                 .undecodableMediaData,
                 .formatUnsupported,
                 .incompatibleAsset:
                return .unsupportedMedia
            default:
                break
            }
        }

        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying !== nsError
        {
            return normalizedFailure(for: underlying)
        }
        return .unknown
    }

    nonisolated static func bufferedSecondsAhead(
        timeRanges: [NSValue],
        currentSeconds: Double
    ) -> Double {
        guard currentSeconds.isFinite else { return 0 }
        return max(0, bufferedEndSeconds(
            timeRanges: timeRanges,
            currentSeconds: currentSeconds
        ) - currentSeconds)
    }

    nonisolated static func bufferedEndSeconds(
        timeRanges: [NSValue],
        currentSeconds: Double
    ) -> Double {
        guard currentSeconds.isFinite else { return 0 }
        return timeRanges.reduce(currentSeconds) { result, value in
            let range = value.timeRangeValue
            let start = range.start.seconds
            let end = CMTimeRangeGetEnd(range).seconds
            guard start.isFinite, end.isFinite,
                  currentSeconds >= start,
                  currentSeconds <= end
            else { return result }
            return max(result, end)
        }
    }

    private nonisolated static func codecFourCC(for track: AVAssetTrack) async -> String? {
        guard let descriptions = try? await track.load(.formatDescriptions),
              let description = descriptions.first
        else { return nil }
        let code = CMFormatDescriptionGetMediaSubType(description)
        let bytes = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private nonisolated static func codecName(for fourCC: String?) -> String? {
        guard let fourCC, !fourCC.isEmpty else { return nil }
        return switch fourCC {
        case "avc1", "avc3": "H.264"
        case "hvc1", "hev1", "dvh1", "dvhe": "HEVC"
        case "vp09": "VP9"
        case "av01": "AV1"
        case "mp4a": "AAC"
        case "opus": "Opus"
        case "lpcm": "PCM"
        case "alac": "ALAC"
        case "ac-3": "Dolby Digital"
        case "ec-3": "Dolby Digital Plus"
        default: fourCC.uppercased()
        }
    }

    private nonisolated static func dynamicRange(
        for track: AVAssetTrack,
        codecFourCC: String?
    ) async -> VideoPlaybackDynamicRange {
        if codecFourCC == "dvh1" || codecFourCC == "dvhe" {
            return .dolbyVision
        }
        let characteristics = try? await track.load(.mediaCharacteristics)
        return characteristics?.contains(.containsHDRVideo) == true ? .hdr : .sdr
    }
}

extension VideoPlaybackPhase {
    var isFailed: Bool {
        if case .failed = self {
            return true
        }
        return false
    }

    fileprivate var isSeeking: Bool {
        if case .seeking = self {
            return true
        }
        return false
    }
}

/// 服务端明确拒绝生成；保持独立错误，禁止回退原始双鱼眼。
private enum PanoramaStreamFailure: Error { case generation }
