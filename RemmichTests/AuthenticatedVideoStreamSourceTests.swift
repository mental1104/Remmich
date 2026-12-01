import AVFoundation
import Foundation
import Testing
@testable import Remmich

struct AuthenticatedVideoStreamSourceTests {
    @Test(arguments: ["empty", "timeout", "drip", "valid", "no-map", "external-map", "oversize", "mp4"])
    func validatesOnlyBoundedScopedHLSInitialization(_ mode: String) async throws {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [HLSInitializationFixtureProtocol.self]
        let url = try #require(URL(string: "https://hls-init-fixture.invalid/api/assets/\(mode)/video/playback"))
        let configuration = AuthenticatedVideoStreamConfiguration(assetID: mode, url: url, authorization: "Bearer fixture")
        let started = ContinuousClock.now
        do {
            let asset = try await AuthenticatedVideoStreamSource.nativeHLSAssetIfNeeded(configuration: configuration, sessionConfiguration: session)
            #expect(mode != "empty" && mode != "timeout" && mode != "drip")
            #expect((asset == nil) == (mode == "mp4"))
        } catch AuthenticatedVideoStreamError.emptyHLSInitialization {
            #expect(mode == "empty")
        } catch AuthenticatedVideoStreamError.hlsInitializationTimedOut {
            #expect(mode == "timeout" || mode == "drip")
            #expect(started.duration(to: .now) < .seconds(3))
        }
    }

    @Test func initializationProbesCannotEscapeTheAssetOrOrigin() throws {
        let base = try #require(URL(string: "https://media.example/api/assets/id/video/playback"))
        let configuration = AuthenticatedVideoStreamConfiguration(assetID: "id", url: base, authorization: "Bearer fixture")
        #expect(AuthenticatedVideoStreamSource.scopedHLSURL("stream/init.mp4", relativeTo: base, configuration: configuration) != nil)
        for bad in ["https://other.example/api/assets/id/init.mp4", "../../../admin", "https://user:pass@media.example/api/assets/id/init.mp4", "../../other/init.mp4"] {
            #expect(AuthenticatedVideoStreamSource.scopedHLSURL(bad, relativeTo: base, configuration: configuration) == nil)
        }
    }

    @Test func playlistResponsesUseNativeHLSInsteadOfProgressiveByteLoading() {
        for mime in ["application/vnd.apple.mpegurl", "APPLICATION/X-MPEGURL; charset=utf-8", "audio/mpegurl", "audio/x-mpegurl"] {
            #expect(AuthenticatedVideoStreamSource.isHLS(mimeType: mime))
        }
        for mime in ["video/mp4", "video/quicktime", "application/octet-stream", ""] {
            #expect(!AuthenticatedVideoStreamSource.isHLS(mimeType: mime))
        }
    }

    @Test func nativePlaybackCookieStaysWithinTheCurrentAssetAndDoesNotPersist() throws {
        let url = try #require(URL(string: "https://media.example/proxy/api/assets/asset-id/video/playback"))
        let configuration = AuthenticatedVideoStreamConfiguration(assetID: "asset-id", url: url, authorization: "Bearer disposable-test-token")
        let before = HTTPCookieStorage.shared.cookies?.count ?? 0
        let cookie = try AuthenticatedVideoStreamSource.playbackCookie(configuration: configuration)
        #expect(cookie.name == "immich_access_token")
        #expect(cookie.value == "disposable-test-token")
        #expect(cookie.domain == "media.example")
        #expect(!cookie.domain.hasPrefix("."))
        #expect(cookie.path == "/proxy/api/assets/asset-id/")
        #expect(cookie.isSecure && cookie.isSessionOnly)
        #expect((HTTPCookieStorage.shared.cookies?.count ?? 0) == before)
        #expect(configuration.url.query == nil)
    }

    @Test func nativePlaybackCookieRejectsHeaderAndCookieInjection() throws {
        let url = try #require(URL(string: "https://media.example/api/assets/asset-id/video/playback"))
        for authorization in ["Bearer token;other=value", "Bearer token\r\nheader:value", "Bearer ", "Basic token"] {
            #expect(throws: AuthenticatedVideoStreamError.invalidRequest) {
                try AuthenticatedVideoStreamSource.playbackCookie(configuration: .init(assetID: "asset-id", url: url, authorization: authorization))
            }
        }
    }

    @Test func rangeRequestKeepsAuthenticationOutOfTheURL() throws {
        let url = try #require(URL(string: "https://immich.example/api/assets/video/video/playback"))
        let configuration = AuthenticatedVideoStreamConfiguration(
            assetID: "video",
            url: url,
            authorization: "Bearer secret"
        )

        let request = AuthenticatedVideoStreamSource.request(
            configuration: configuration,
            range: 1024 ..< 2048
        )

        #expect(request.url == url)
        #expect(request.url?.absoluteString.contains("secret") == false)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(request.value(forHTTPHeaderField: "Range") == "bytes=1024-2047")
        #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
    }

    @Test func contentRangeProvidesTheWholePlaybackLength() throws {
        let url = try #require(URL(string: "https://immich.example/video"))
        let response = try #require(HTTPURLResponse(
            url: url,
            statusCode: 206,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Range": "bytes 1024-2047/42800000",
                "Content-Length": "1024",
            ]
        ))

        #expect(AuthenticatedVideoStreamSource.totalLength(response: response) == 42_800_000)
    }

    @Test func eofRequestRemainsOpenAcrossBoundedHTTPChunks() {
        var progress = VideoStreamRequestProgress(requestedRange: 4096 ..< Int64.max)
        #expect(progress.beginChunk(maxBytes: 1024) == 4096 ..< 5120)
        progress.configure(.init(contentLength: 5500, responseRange: 4096 ..< 5120, expectedByteCount: 1024))
        #expect(progress.consume(byteCount: 2048) == 1024)
        #expect(progress.chunkComplete)
        #expect(!progress.requestComplete)
        #expect(progress.beginChunk(maxBytes: 1024) == 5120 ..< 5500)
        progress.configure(.init(contentLength: 5500, responseRange: 5120 ..< 5500, expectedByteCount: 380))
        #expect(progress.consume(byteCount: 380) == 380)
        #expect(progress.requestComplete)
        #expect(progress.beginChunk(maxBytes: 1024) == nil)
    }

    @Test func finiteRequestCompletesAtItsOwnEndWithoutReadingToEOF() {
        var progress = VideoStreamRequestProgress(requestedRange: 100 ..< 300)
        #expect(progress.beginChunk(maxBytes: 128) == 100 ..< 228)
        progress.configure(.init(contentLength: 1000, responseRange: 100 ..< 228, expectedByteCount: 128))
        #expect(progress.consume(byteCount: 128) == 128)
        #expect(!progress.requestComplete)
        #expect(progress.beginChunk(maxBytes: 128) == 228 ..< 300)
        progress.configure(.init(contentLength: 1000, responseRange: 228 ..< 300, expectedByteCount: 72))
        #expect(progress.consume(byteCount: 72) == 72)
        #expect(progress.requestComplete)
    }

    @Test func bufferPacingUsesTimeWithHysteresis() {
        var policy = VideoStreamBufferPolicy()
        policy.update(duration: 300, ahead: 11)
        #expect(policy.isThrottled)
        policy.update(duration: 300, ahead: 8)
        #expect(policy.isThrottled)
        policy.update(duration: 300, ahead: 5)
        #expect(!policy.isThrottled)
        policy.update(duration: 300, ahead: 9)
        #expect(!policy.isThrottled)
        policy.update(duration: 300, ahead: 10)
        #expect(policy.isThrottled)
    }

    @Test func chunkBudgetScalesWithWholeFileBitrateAndRemainingHeadroom() {
        var policy = VideoStreamBufferPolicy()
        policy.update(duration: 100, ahead: 0)
        #expect(policy.chunkBytes(contentLength: 10_000_000) == 200_000)
        #expect(policy.chunkBytes(contentLength: 20_000_000) == 400_000)
        policy.update(duration: 100, ahead: 9)
        #expect(policy.chunkBytes(contentLength: 20_000_000) == 200_000)
        policy.update(duration: .nan, ahead: 0)
        #expect(policy.chunkBytes(contentLength: 20_000_000) == 262_144)
        policy.update(duration: 1, ahead: 0)
        #expect(policy.chunkBytes(contentLength: Int64.max) == 2_097_152)
    }

    @Test func lowBitrateStillSizesReadsFromTimeInsteadOfAFixedMinimum() {
        var policy = VideoStreamBufferPolicy()
        policy.update(duration: 1000, ahead: 0)
        #expect(policy.chunkBytes(contentLength: 10000) == 20)
    }

    @Test func rangePumpDoesNotDelayStarvingPlaybackAndStillThrottlesBufferedPlayback() {
        var policy = VideoStreamBufferPolicy()
        #expect(policy.pumpDelayMilliseconds == 0)
        policy.update(duration: 180, ahead: 1)
        #expect(policy.pumpDelayMilliseconds == 0 && !policy.isThrottled)
        policy.update(duration: 180, ahead: 8)
        #expect(policy.pumpDelayMilliseconds == 20 && !policy.isThrottled)
        policy.update(duration: 180, ahead: 10)
        #expect(policy.isThrottled)
        policy.update(duration: 180, ahead: 4)
        #expect(policy.pumpDelayMilliseconds == 0 && !policy.isThrottled)
    }

    @Test(arguments: ["video-fast-start", "video-tail-moov"])
    func loadsMP4MetadataAcrossBoundedRequests(fixture: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VideoFixtureProtocol.self]
        let source = try AuthenticatedVideoStreamSource(
            configuration: .init(assetID: "fixture", url: #require(URL(string: "https://video-fixture.invalid/\(fixture).mp4")), authorization: "Bearer fixture"),
            sessionConfiguration: configuration
        )
        defer { source.invalidate() }
        let seconds = try await withThrowingTaskGroup(of: Double.self) { group in
            group.addTask { try await source.asset.load(.duration).seconds }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                source.asset.cancelLoading()
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            return try await #require(group.next())
        }
        #expect(abs(seconds - 2) < 0.1)
    }

    @Test func partialResponseMustBeginAtTheRequestedOffset() throws {
        let url = try #require(URL(string: "https://immich.example/video"))
        let response = try #require(HTTPURLResponse(
            url: url,
            statusCode: 206,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Range": "bytes 1024-2047/42800000",
                "Content-Length": "1024",
            ]
        ))

        let plan = try AuthenticatedVideoStreamSource.responsePlan(
            response: response,
            requestedOffset: 1024,
            requestedLength: 512,
            requestsToEnd: false
        )
        #expect(plan == AuthenticatedVideoResponsePlan(
            contentLength: 42_800_000,
            responseRange: 1024 ..< 2048,
            expectedByteCount: 512
        ))

        #expect(throws: AuthenticatedVideoStreamError.invalidRange) {
            try AuthenticatedVideoStreamSource.responsePlan(
                response: response,
                requestedOffset: 2048,
                requestedLength: 512,
                requestsToEnd: false
            )
        }
    }

    @Test func rangeFailureStatusesAreClassifiedBeforePlayback() throws {
        let url = try #require(URL(string: "https://immich.example/video"))
        let response = try #require(HTTPURLResponse(
            url: url,
            statusCode: 416,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        ))

        #expect(throws: AuthenticatedVideoStreamError.invalidRange) {
            try AuthenticatedVideoStreamSource.responsePlan(
                response: response,
                requestedOffset: 1000,
                requestedLength: 512,
                requestsToEnd: false
            )
        }
    }
}

private final nonisolated class HLSInitializationFixtureProtocol: URLProtocol, @unchecked Sendable {
    private let stopLock = NSLock()
    private var stopped = false

    private func drip() {
        guard stopLock.withLock({ !stopped }) else { return }
        client?.urlProtocol(self, didLoad: Data("#padding\n".utf8))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.drip() }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "hls-init-fixture.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture" else {
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired)); return
        }
        let mode = url.pathComponents[3]
        if mode == "timeout", request.value(forHTTPHeaderField: "Range") == nil {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut)); return
        }
        if mode == "drip", request.value(forHTTPHeaderField: "Range") == nil {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/vnd.apple.mpegurl"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("#EXTM3U\n".utf8))
            drip()
            return
        }
        let body: Data
        let mime: String
        if url.lastPathComponent == "init.mp4" {
            guard request.value(forHTTPHeaderField: "Range") == "bytes=0-1" else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
            }
            body = mode == "empty" ? Data() : Data([0, 1]); mime = "video/mp4"
        } else if mode == "mp4" {
            body = Data([0, 1]); mime = "video/mp4"
        } else {
            mime = "application/vnd.apple.mpegurl"
            let playlist = if mode == "oversize" {
                "#EXTM3U\n" + String(repeating: "#padding\n", count: 33000)
            } else if mode == "no-map" {
                "#EXTM3U\n#EXTINF:2,\nsegment.ts\n#EXT-X-ENDLIST\n"
            } else if mode == "external-map" {
                "#EXTM3U\n#EXT-X-MAP:URI=\"https://elsewhere.invalid/init.mp4\"\n"
            } else if url.lastPathComponent == "playback" {
                "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=100000\nstream/main.m3u8\n"
            } else {
                "#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:2,\nsegment.m4s\n#EXT-X-ENDLIST\n"
            }
            body = Data(playlist.utf8)
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": mime, "Content-Length": String(body.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            client?.urlProtocol(self, didLoad: body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        stopLock.withLock { stopped = true }
    }
}

/// Local fixtures exercise AVFoundation's real request/cancel lifecycle without a server.
private final nonisolated class VideoFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "video-fixture.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        do {
            let name = request.url!.deletingPathExtension().lastPathComponent
            let bundle = Bundle(for: VideoFixtureProtocol.self)
            guard let url = bundle.url(forResource: name, withExtension: "mp4")
                ?? bundle.url(forResource: name, withExtension: "mp4", subdirectory: "Fixtures") else { throw URLError(.fileDoesNotExist) }
            let data = try Data(contentsOf: url)
            let fields = (request.value(forHTTPHeaderField: "Range") ?? "").dropFirst(6).split(separator: "-")
            guard fields.count == 2, let start = Int(fields[0]), let last = Int(fields[1]), start < data.count else { throw URLError(.badServerResponse) }
            let end = min(data.count, last + 1)
            let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                "Content-Range": "bytes \(start)-\(end - 1)/\(data.count)",
                "Content-Length": "\(end - start)", "Content-Type": "video/mp4", "Accept-Ranges": "bytes",
            ])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data.subdata(in: start ..< end))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    override func stopLoading() {}
}
