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
    case unknown

    var allowsRetry: Bool {
        switch self {
        case let .network(retryable):
            retryable
        case .playbackServiceReset, .invalidRange, .audioSession, .firstFrameTimedOut, .photoSourcePending:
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

@MainActor
@Observable
final class VideoPlaybackSession {
    private static let logger = Logger(
        subsystem: "io.github.ender-wang.Remmich",
        category: "VideoPlaybackSession"
    )

    let assetID: String
    let player: AVPlayer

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
    private var attemptedOriginalRecovery = false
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

    func prepare(using media: MediaLibraryController, autoplay: Bool = true) async {
        let originalTransport = revision.map { media.prefersOriginalVideoTransport(assetID: assetID, revision: $0) } ?? false
        attemptedOriginalRecovery = originalTransport
        #if DEBUG
            playbackDiagnostics = autoplay ? VideoPreparationDiagnostics() : nil
        #endif
        await prepareItem(using: media, autoplay: autoplay, originalTransport: originalTransport)
    }

    private func prepareItem(using media: MediaLibraryController, autoplay: Bool, originalTransport: Bool) async {
        guard !isClosed else { return }
        generation += 1
        let preparationGeneration = generation
        resetItem()
        preparationMedia = media
        preparationScope = media.scope
        preparationAccountGeneration = media.management.generation
        phase = .preparing
        #if DEBUG
            playbackDiagnostics?.mark(originalTransport ? "originalAttemptStarted" : "preferredAttemptStarted")
        #endif
        intendedPlayback = autoplay
        resumesPreparationAfterSuspension = false

        do {
            try Task.checkCancellation()
            var local: AVPlayerItem?
            var selectedOrigin = MediaReadOrigin.immichResource
            if let library = media.savedPhotosLibrary {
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
            if let local {
                item = local
            } else {
                try Task.checkCancellation()
                let configuration = try media.videoStreamConfiguration(assetID: assetID, original: originalTransport)
                let hls: AVURLAsset?
                do {
                    hls = originalTransport ? nil : try await AuthenticatedVideoStreamSource.nativeHLSAssetIfNeeded(configuration: configuration)
                } catch let error as AuthenticatedVideoStreamError where error == .emptyHLSInitialization || error == .hlsInitializationTimedOut {
                    selectedNativeHLS = true
                    #if DEBUG
                        playbackDiagnostics?.mark(error == .emptyHLSInitialization ? "emptyHLSInitialization" : "hlsInitializationTimedOut")
                    #endif
                    throw error
                }
                if originalTransport {
                    item = try AVPlayerItem(asset: AuthenticatedVideoStreamSource.nativeOriginalAsset(configuration: configuration))
                    #if DEBUG
                        LiveDeviceAcceptanceProbe.current?.videoTransportSelected("nativeAuthenticatedOriginal")
                    #endif
                } else if let hls {
                    item = AVPlayerItem(asset: hls)
                    selectedNativeHLS = true
                    #if DEBUG
                        LiveDeviceAcceptanceProbe.current?.videoTransportSelected("nativeAuthenticatedHLS")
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
            if selectedNativeHLS, autoplay {
                watchNativeHLSFirstFrame(generation: preparationGeneration)
            }
            try await startPlayback(generation: preparationGeneration)
        } catch is CancellationError {
            return
        } catch {
            fail(error, generation: preparationGeneration)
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

    func play() async {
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
        } catch {
            intendedPlayback = false
            phase = .failed(.audioSession)
        }
    }

    func pause() {
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = nil
        guard !isClosed, !phase.isFailed else { return }
        intendedPlayback = false
        audioActivationTask?.cancel()
        audioActivationTask = nil
        saveCurrentPosition()
        player.pause()
        releaseAudioSessionUnlessPictureInPicture()
        if playerItem != nil {
            phase = .paused
        }
    }

    func seek(to seconds: Double) async {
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
        guard !isPictureInPictureEngaged else { return }
        // AVKit owns the handoff for an already-playing video. Preserve the
        // existing suspension/cancellation behavior for unfinished preparation
        // and seeks, which must not start playing later in the background.
        if phase == .preparing || phase.isSeeking {
            suspend()
        }
    }

    func suspend() {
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

    func retry(using media: MediaLibraryController) async {
        guard case .failed = phase else { return }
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
        let duration = playerItem.duration.seconds
        let resolvedDuration = duration.isFinite ? max(0, duration) : 0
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
        if recoverNativeHLSTransport(error, generation: generation) {
            return
        }
        guard let failure = Self.normalizedFailure(for: error) else { return }
        fail(failure, generation: generation)
    }

    /// 来自当前播放器控制器的解码显示状态；成功后撤销有界首帧检测，不以播放时钟冒充画面。
    func noteDisplayReady(_ ready: Bool, item: AVPlayerItem?) {
        guard item === playerItem, ready else { return }
        displayedVideoFrame = true
        #if DEBUG
            playbackDiagnostics?.mark("firstFrameDisplayed")
        #endif
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = nil
    }

    /// HLS可以既不报错也不出画面；八秒后仅为仍停在起点、未显示首帧的远端项目尝试一次认证原文件流式回退。
    private func watchNativeHLSFirstFrame(generation expected: Int) {
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, accepts(generation: expected), phase != .suspended, phase != .paused || endedBeforeFirstFrame,
                  !phase.isFailed, Self.canRecoverHLSStartupStall(position: timelineState.positionSeconds, hasFrame: displayedVideoFrame) else { return }
            #if DEBUG
                playbackDiagnostics?.mark("hlsFirstFrameStalled")
                LiveDeviceAcceptanceProbe.current?.videoTransportSelected("nativeHLSFirstFrameStalled")
            #endif
            _ = recoverNativeHLSTransport(NSError(domain: "RemmichHLSStartup", code: 1), generation: expected, startupStall: true)
        }
    }

    nonisolated static func canRecoverHLSStartupStall(position: Double, hasFrame: Bool) -> Bool {
        !hasFrame && position.isFinite && position >= 0 && position < 0.5
    }

    /// A broken HLS initialization segment does not prove the original is unplayable.
    /// Retry once through authenticated native original streaming. Photos source selection is
    /// performed again by prepareItem; a known Photos object can never reach this fallback.
    private func recoverNativeHLSTransport(_ error: any Error, generation expectedGeneration: Int, startupStall: Bool = false) -> Bool {
        guard accepts(generation: expectedGeneration) else { return false }
        // KVO and FailedToPlayToEnd can report the same failed item before replacement.
        if transportRecoveryTask != nil {
            return true
        }
        #if DEBUG
            LiveDeviceAcceptanceProbe.current?.videoSourceGate([
                "recoveryNativeHLS": selectedNativeHLS,
                "recoveryAlreadyAttempted": attemptedOriginalRecovery,
                "recoveryHasMedia": preparationMedia != nil,
                "recoveryAccountCurrent": preparationMedia.map { $0.scope == preparationScope && $0.management.generation == preparationAccountGeneration } ?? false,
                "recoveryHasRevision": revision != nil,
                "recoveryCachedFallbackAllowed": preparationMedia.flatMap { media in revision.map { media.localMediaMatches.permitsImmichFallback(assetID: assetID, revision: $0) } } ?? false,
            ])
        #endif
        guard selectedNativeHLS, !attemptedOriginalRecovery,
              transportRecoveryTask == nil,
              startupStall ? Self.canRecoverHLSStartupStall(position: timelineState.positionSeconds, hasFrame: displayedVideoFrame) : timelineState.positionSeconds == 0,
              startupStall || Self.canRecoverHLSFormatFailure(error), let media = preparationMedia,
              media.scope == preparationScope, media.management.generation == preparationAccountGeneration,
              revision != nil
        else { return false }
        // 字典刷新可能已撤销旧的fallback租约。重新走prepareItem内的当前来源核验，
        // 不把暂时缺少旧租约视作永远不可重试，也不跳过新出现的Photos身份。
        attemptedOriginalRecovery = true
        if let revision {
            media.deferHLSVideoTransport(assetID: assetID, revision: revision)
        }
        let resumePlayback = startupStall ? true : intendedPlayback
        phase = .preparing
        player.pause()
        let scope = preparationScope, accountGeneration = preparationAccountGeneration
        transportRecoveryTask = Task { @MainActor [weak self, weak media] in
            await Task.yield()
            guard !Task.isCancelled,
                  let self, let media, accepts(generation: expectedGeneration),
                  phase != .suspended, !phase.isFailed,
                  media.scope == scope, media.management.generation == accountGeneration else { return }
            transportRecoveryTask = nil
            await prepareItem(using: media, autoplay: resumePlayback, originalTransport: true)
        }
        return true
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
        guard accepts(generation: generation), !phase.isFailed else { return }
        saveCurrentPosition()
        intendedPlayback = false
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

    private func resetItem() {
        firstFrameWatchdog?.cancel()
        firstFrameWatchdog = nil
        displayedVideoFrame = false
        endedBeforeFirstFrame = false
        transportRecoveryTask?.cancel()
        transportRecoveryTask = nil
        selectedNativeHLS = false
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
        !isClosed && generation == self.generation
    }

    nonisolated static func normalizedFailure(
        for error: any Error
    ) -> VideoPlaybackFailure? {
        // A pending Photos identity is not evidence that the video is unavailable.
        // Keep Photos as the source of truth; offer retry without silently changing source.
        if error is LocalPhotoDisplayEvidencePending {
            return .photoSourcePending
        }
        if let streamError = error as? AuthenticatedVideoStreamError {
            return switch streamError {
            case .unauthorized: .authentication
            case .unavailable: .unavailable
            case let .network(retryable): .network(retryable: retryable)
            case .invalidRange: .invalidRange
            case .emptyHLSInitialization, .hlsInitializationTimedOut: .unsupportedMedia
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
