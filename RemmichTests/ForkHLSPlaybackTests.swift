import Foundation
import Testing
@testable import Remmich

/// 能力探测不得触发主列表；旧服务端与临时故障必须保持不同语义。
struct ForkHLSPlaybackTests {
    @Test(arguments: ["enabled", "disabled", "legacy", "future", "unauthorized", "busy", "oversize"])
    func capabilityNeverReadsMedia(_ mode: String) async throws {
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [HLSCapabilityFixture.self]
        let url = try #require(URL(string: "https://hls-capability.invalid/\(mode)/api"))
        do {
            let enabled = try await ForkHLSPlayback.supported(baseURL: url, authorization: "Bearer fixture", settings: settings)
            #expect(!["unauthorized", "busy", "oversize"].contains(mode))
            #expect(enabled == (mode == "enabled"))
        } catch AuthenticatedVideoStreamError.unauthorized {
            #expect(mode == "unauthorized")
        } catch AuthenticatedVideoStreamError.unavailable(statusCode: 503) {
            #expect(mode == "busy")
        } catch AuthenticatedVideoStreamError.invalidResponse {
            #expect(mode == "oversize")
        }
    }

    @Test func transientVideoFailuresRemainRetryable() {
        for code in [429, 500, 502, 503, 504, 599] {
            #expect(VideoPlaybackSession.normalizedFailure(for: AuthenticatedVideoStreamError.unavailable(statusCode: code)) == .network(retryable: true))
        }
        #expect(VideoPlaybackSession.normalizedFailure(for: AuthenticatedVideoStreamError.hlsInitializationTimedOut) == .network(retryable: true))
    }
}

/// 只接受能力路径及现有认证；任何媒体读取都会令测试失败。
private final nonisolated class HLSCapabilityFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "hls-capability.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    /// 返回可控能力、认证与过载响应，不构造播放会话。
    override func startLoading() {
        guard let url = request.url, url.path.hasSuffix("/api/fork/video-playback/capabilities"),
              request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture"
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let mode = url.pathComponents[1]
        let status = switch mode { case "legacy": 404; case "unauthorized": 401; case "busy": 503; default: 200 }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        let body = mode == "oversize" ? String(repeating: "x", count: 4097)
            : "{\"version\":\(mode == "future" ? 2 : 1),\"realtimeTranscoding\":\(mode == "disabled" ? "false" : "true")}"
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
