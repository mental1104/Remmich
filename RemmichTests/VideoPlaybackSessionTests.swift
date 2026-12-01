import AVFoundation
import Testing
@testable import Remmich

struct VideoPlaybackSessionTests {
    @Test func missingEndpointIsRetryableRatherThanUnknownMediaFailure() {
        #expect(VideoPlaybackSession.normalizedFailure(for: TimelineReadError.routeUnavailable) == .connectionRequired)
        #expect(VideoPlaybackFailure.connectionRequired.allowsRetry)
        #expect(VideoPlaybackSession.normalizedFailure(for: AuthenticatedVideoStreamError.invalidRequest) == .unknown)
        #expect(VideoPlaybackSession.normalizedFailure(for: AuthenticatedVideoStreamError.unauthorized) == .authentication)
    }

    @Test func hlsRecoveryExcludesAuthorizationNetworkAndPhotosFailures() {
        #expect(VideoPlaybackSession.canRecoverHLSFormatFailure(NSError(domain: "CoreMediaErrorDomain", code: 1_718_449_215)))
        #expect(VideoPlaybackSession.canRecoverHLSFormatFailure(AuthenticatedVideoStreamError.emptyHLSInitialization))
        #expect(VideoPlaybackSession.canRecoverHLSFormatFailure(AuthenticatedVideoStreamError.hlsInitializationTimedOut))
        #expect(VideoPlaybackSession.canRecoverHLSFormatFailure(NSError(domain: AVFoundationErrorDomain, code: -11828,
                                                                        userInfo: [NSUnderlyingErrorKey: NSError(domain: "CoreMediaErrorDomain", code: -12318)])))
        #expect(!VideoPlaybackSession.canRecoverHLSFormatFailure(AuthenticatedVideoStreamError.unauthorized))
        #expect(!VideoPlaybackSession.canRecoverHLSFormatFailure(URLError(.notConnectedToInternet)))
        #expect(!VideoPlaybackSession.canRecoverHLSFormatFailure(LocalPhotoDisplayEvidencePending.photoSourceNotConfirmed))
        #expect(!VideoPlaybackSession.canRecoverHLSFormatFailure(NSError(domain: "Unrelated", code: -12318)))
    }

    @Test func pendingPhotosSourceIsRetryableWithoutClaimingVideoIsMissing() {
        #expect(VideoPlaybackSession.normalizedFailure(for: LocalPhotoDisplayEvidencePending.photoSourceNotConfirmed) == .photoSourcePending)
        #expect(VideoPlaybackSession.normalizedFailure(for: LocalPhotoDisplayEvidencePending.rejectedDisplayIdentity) == .photoSourcePending)
        #expect(VideoPlaybackFailure.photoSourcePending.allowsRetry)
    }

    @Test func bufferedSecondsUsesTheRangeContainingThePlayhead() {
        let first = CMTimeRange(
            start: CMTime(seconds: 0, preferredTimescale: 600),
            duration: CMTime(seconds: 5, preferredTimescale: 600)
        )
        let active = CMTimeRange(
            start: CMTime(seconds: 10, preferredTimescale: 600),
            duration: CMTime(seconds: 12, preferredTimescale: 600)
        )

        let seconds = VideoPlaybackSession.bufferedSecondsAhead(
            timeRanges: [NSValue(timeRange: first), NSValue(timeRange: active)],
            currentSeconds: 14
        )

        #expect(abs(seconds - 8) < 0.001)
    }

    @Test func bufferedSecondsIsZeroOutsideLoadedRanges() {
        let range = CMTimeRange(
            start: CMTime(seconds: 10, preferredTimescale: 600),
            duration: CMTime(seconds: 5, preferredTimescale: 600)
        )

        #expect(VideoPlaybackSession.bufferedSecondsAhead(
            timeRanges: [NSValue(timeRange: range)],
            currentSeconds: 3
        ) == 0)
        #expect(VideoPlaybackSession.bufferedSecondsAhead(
            timeRanges: [NSValue(timeRange: range)],
            currentSeconds: .nan
        ) == 0)
    }

    @Test func bufferedEndUsesTheRangeContainingThePlayhead() {
        let earlier = CMTimeRange(
            start: CMTime(seconds: 0, preferredTimescale: 600),
            duration: CMTime(seconds: 4, preferredTimescale: 600)
        )
        let active = CMTimeRange(
            start: CMTime(seconds: 8, preferredTimescale: 600),
            duration: CMTime(seconds: 10, preferredTimescale: 600)
        )

        #expect(VideoPlaybackSession.bufferedEndSeconds(
            timeRanges: [NSValue(timeRange: earlier), NSValue(timeRange: active)],
            currentSeconds: 12
        ) == 18)
    }

    @Test func transportFailuresKeepTheirUserRelevantCategory() {
        #expect(VideoPlaybackSession.normalizedFailure(
            for: AuthenticatedVideoStreamError.unauthorized
        ) == .authentication)
        #expect(VideoPlaybackSession.normalizedFailure(
            for: AuthenticatedVideoStreamError.invalidRange
        ) == .invalidRange)
        #expect(VideoPlaybackSession.normalizedFailure(
            for: AuthenticatedVideoStreamError.network(retryable: true)
        ) == .network(retryable: true))
        #expect(VideoPlaybackSession.normalizedFailure(
            for: AuthenticatedVideoStreamError.cancelled
        ) == nil)
    }

    @Test func nativePlaybackErrorsSeparateDecoderAndConnectivityFailures() {
        let decoder = NSError(
            domain: AVFoundationErrorDomain,
            code: AVError.decoderNotFound.rawValue
        )
        let offline = NSError(
            domain: NSURLErrorDomain,
            code: URLError.notConnectedToInternet.rawValue
        )

        #expect(VideoPlaybackSession.normalizedFailure(for: decoder) == .unsupportedMedia)
        #expect(VideoPlaybackSession.normalizedFailure(for: offline) == .network(retryable: true))
    }

    @Test func firstFrameReadinessDoesNotRegressDuringControllerRelayout() {
        #expect(!ViewerVideoReadiness.resolved(current: false, reported: false))
        #expect(ViewerVideoReadiness.resolved(current: false, reported: true))
        #expect(ViewerVideoReadiness.resolved(current: true, reported: false))
    }

    @Test @MainActor func failedPlaybackSurvivesSuspension() {
        let session = VideoPlaybackSession(assetID: "video")

        session.markFirstFrameTimedOut(generation: session.generation)
        session.suspend()

        #expect(session.phase == .failed(.firstFrameTimedOut))
    }

    @Test @MainActor func interruptedPreparationReturnsToPreparing() async {
        let session = VideoPlaybackSession(assetID: "video")

        session.suspend()
        #expect(session.phase == .suspended)

        await session.resumeFromSuspension()
        #expect(session.phase == .preparing)
    }

    @Test func retryPolicyRejectsPermanentFailures() {
        #expect(VideoPlaybackFailure.network(retryable: true).allowsRetry)
        #expect(!VideoPlaybackFailure.network(retryable: false).allowsRetry)
        #expect(!VideoPlaybackFailure.authentication.allowsRetry)
        #expect(!VideoPlaybackFailure.unavailable.allowsRetry)
        #expect(!VideoPlaybackFailure.unsupportedMedia.allowsRetry)
        #expect(VideoPlaybackFailure.playbackServiceReset.allowsRetry)
        #expect(VideoPlaybackFailure.invalidRange.allowsRetry)
        #expect(VideoPlaybackFailure.audioSession.allowsRetry)
        #expect(VideoPlaybackFailure.firstFrameTimedOut.allowsRetry)
        #expect(!VideoPlaybackFailure.unknown.allowsRetry)
    }
}
