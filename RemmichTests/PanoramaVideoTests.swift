import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import Remmich

/// 以可重复合成身份与 HTTP 验证投影选择、生成门禁与凭据范围，不访问私人图库。
@Suite(.serialized) struct PanoramaVideoTests {
    /// 不依赖 2:1 比例；原始 INSV 始终交给服务端布局检查，即使投影元数据声称 spherical。
    @Test func projectionRequiresExplicitEvidence() {
        #expect(PanoramaVideoKind.resolve(projection: nil, filename: "wide.mp4") == .flat)
        #expect(PanoramaVideoKind.resolve(projection: "unknown", filename: "wide.mp4") == .flat)
        #expect(PanoramaVideoKind.resolve(projection: "spherical", filename: "unknown-layout.mp4") == .flat)
        #expect(PanoramaVideoKind.resolve(projection: "EQUIRECTANGULAR", filename: "stitched.mp4") == .equirectangular)
        #expect(PanoramaVideoKind.resolve(projection: "spherical", filename: "RAW.INSV") == .insta360)
        #expect(PanoramaVideoKind.resolve(projection: nil, filename: "raw.insv") == .insta360)
        #expect(PanoramaVideoKind.resolve(projection: "fisheye", filename: "lens.mp4") == .flat)
    }

    /// 拖拽越过接缝仍可旋转，极点与 FOV 有界；非法倍率不能污染着色器输入。
    @Test func viewportStaysFiniteAndPerspective() {
        let initial = PanoramaViewport()
        let rotated = initial.dragged(x: 0.25, y: 2)
        #expect(abs(rotated.yaw + .pi / 2) < 0.001)
        #expect(rotated.pitch == 1.48)
        #expect(rotated.zoomed(scale: 100).fieldOfView == 35)
        #expect(rotated.zoomed(scale: 0.01).fieldOfView == 100)
        #expect(rotated.zoomed(scale: .nan) == rotated)
        #expect(rotated.zoomed(scale: 2).yaw == rotated.yaw)
    }

    /// 构造流资产和只读状态不会发 POST；只有显式申请才携带 positionSeconds。
    @Test @MainActor func statusAndAssetConstructionNeverGenerate() async throws {
        PanoramaHTTPFixture.requests.withLock { $0.removeAll() }
        let source = try source(mode: "ready")
        defer { source.invalidate() }
        let asset = try source.asset()
        #expect(asset.url.query == nil)
        #expect(PanoramaHTTPFixture.requests.withLock { $0.isEmpty })
        let status = try await source.status()
        #expect(status.state == "ready" && !status.complete)
        #expect(status.durationSeconds == 48)
        #expect(PanoramaHTTPFixture.requests.withLock { $0 } == ["GET"])
        _ = try await source.status(requesting: 13)
        #expect(PanoramaHTTPFixture.requests.withLock { $0 } == ["GET", "POST"])
    }

    /// 凭据 Cookie 同时覆盖主、子清单及 TS，但不覆盖官方资产、别的 INSV 或整个 API。
    @Test @MainActor func cookieIsLimitedToThisAssetStream() throws {
        let source = try source(mode: "ready")
        defer { source.invalidate() }
        let config = source.configuration
        let path = config.url.deletingLastPathComponent().path + "/"
        let cookie = try AuthenticatedVideoStreamSource.playbackCookie(configuration: config, path: path)
        #expect(cookie.path == "/ready/api/fork/insta360-preview/00000000-0000-0000-0000-000000000001/stream/")
        #expect(cookie.domain == "panorama.invalid")
        #expect(cookie.isSecure)
        #expect(cookie.value == "synthetic-token")
        #expect(!config.url.absoluteString.contains(cookie.value))
    }

    /// busy/missing/unauthorized 必须保留可区分错误；无任何原片读取或自动回退。
    @Test(arguments: ["busy", "missing", "unauthorized", "invalid", "oversize", "failed"])
    @MainActor func serviceFailuresRemainExplicit(_ mode: String) async throws {
        let source = try source(mode: mode)
        defer { source.invalidate() }
        do {
            let status = try await source.status(requesting: 0)
            #expect(mode == "failed" && status.state == "failed")
        } catch AuthenticatedVideoStreamError.unauthorized { #expect(mode == "unauthorized") }
        catch let AuthenticatedVideoStreamError.unavailable(code) {
            #expect((mode == "busy" && code == 503) || (mode == "missing" && code == 404))
        } catch AuthenticatedVideoStreamError.invalidResponse { #expect(mode == "oversize" || mode == "invalid") }
    }

    /// positionSeconds 不允许负数、NaN 或无穷，不向服务端发送无界生成请求。
    @Test @MainActor func invalidWindowPositionsNeverReachHTTP() async throws {
        PanoramaHTTPFixture.requests.withLock { $0.removeAll() }
        let source = try source(mode: "ready")
        defer { source.invalidate() }
        for value in [-1.0, Double.nan, Double.infinity] {
            do { _ = try await source.status(requesting: value); Issue.record("Invalid position accepted") }
            catch AuthenticatedVideoStreamError.invalidRequest {}
        }
        #expect(PanoramaHTTPFixture.requests.withLock { $0.isEmpty })
    }

    /// 原生格式描述必须明确为 360° 单目；未知、180° 和立体打包均不能默认投影。
    @Test func nativeFormatDescriptionIsPositiveProjectionEvidence() throws {
        /// projection 是明确的格式投影常量，packed 指示立体打包；返回合成格式描述。
        func format(_ projection: CFString?, packed: Bool = false) throws -> CMFormatDescription {
            var extensions: [String: Any] = [:]
            if let projection {
                extensions[kCMFormatDescriptionExtension_ProjectionKind as String] = projection
            }
            if packed {
                extensions[kCMFormatDescriptionExtension_ViewPackingKind as String] = kCMFormatDescriptionViewPackingKind_SideBySide
            }
            var result: CMVideoFormatDescription?
            #expect(CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H264,
                                                   width: 640, height: 320, extensions: extensions as CFDictionary, formatDescriptionOut: &result) == noErr)
            return try #require(result)
        }
        #expect(try PanoramaVideoMetadata.kind(in: [format(nil)]) == .flat)
        #expect(try PanoramaVideoMetadata.kind(in: [format(kCMFormatDescriptionProjectionKind_Equirectangular)]) == .equirectangular)
        #expect(try PanoramaVideoMetadata.kind(in: [format(kCMFormatDescriptionProjectionKind_HalfEquirectangular)]) == .flat)
        #expect(try PanoramaVideoMetadata.kind(in: [format(kCMFormatDescriptionProjectionKind_Equirectangular, packed: true)]) == .flat)
    }

    /// 打开、挂起和关闭原始 INSV 时不安装播放器条目，也不申请生成窗口。
    @Test @MainActor func openingRawINSVDoesNotPrepareMedia() async {
        let media = MediaLibraryController()
        let playback = VideoPlaybackSession(assetID: "00000000-0000-0000-0000-000000000001")
        playback.configurePanorama(.insta360)
        await playback.prepare(using: media, autoplay: false)
        #expect(playback.player.currentItem == nil)
        #expect(playback.phase == .paused)
        #expect(!playback.isPlaybackIntended)
        #expect(playback.panoramaWindowRequests == 0)
        playback.pause()
        playback.suspend()
        playback.close()
        #expect(playback.panoramaWindowRequests == 0)
        #expect(playback.isClosed)
    }

    /// 播放任务尚未执行就被暂停取消时，不能迟到把用户的暂停意图改回 preparing。
    @Test @MainActor func cancelledQueuedStartKeepsUserPaused() async {
        let media = MediaLibraryController()
        let playback = VideoPlaybackSession(assetID: "00000000-0000-0000-0000-000000000001")
        playback.configurePanorama(.insta360)
        await playback.prepare(using: media, autoplay: false)
        let pending = Task { await playback.prepare(using: media) }
        pending.cancel()
        await pending.value
        #expect(playback.phase == .paused)
        #expect(!playback.isPlaybackIntended)
        #expect(playback.panoramaWindowRequests == 0)
        #expect(playback.player.currentItem == nil)
        playback.close()
    }

    /// 用户取消首窗时，尚未返回的控制请求必须收到 stopLoading，而不是继续留在后台。
    @Test @MainActor func cancellationStopsPendingWindowRequest() async throws {
        PanoramaHTTPFixture.requests.withLock { $0.removeAll() }
        PanoramaHTTPFixture.stops.withLock { $0 = 0 }
        let source = try source(mode: "hold")
        let pending = Task { try await source.status(requesting: 0) }
        for _ in 0 ..< 100 where PanoramaHTTPFixture.requests.withLock({ $0.isEmpty }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(PanoramaHTTPFixture.requests.withLock { $0 } == ["POST"])
        pending.cancel()
        for _ in 0 ..< 100 where PanoramaHTTPFixture.stops.withLock({ $0 == 0 }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let cancelledBeforeInvalidation = PanoramaHTTPFixture.stops.withLock { $0 > 0 }
        source.invalidate()
        _ = try? await pending.value
        #expect(cancelledBeforeInvalidation)
    }

    /// source 仅为测试私有 URLSession，mode 控制响应类别；返回没有真实账号的控制通道。
    @MainActor private func source(mode: String) throws -> Insta360HLSPlayback {
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [PanoramaHTTPFixture.self]
        let url = try #require(URL(string: "https://panorama.invalid/\(mode)/api/fork/insta360-preview/00000000-0000-0000-0000-000000000001/stream/master.m3u8"))
        return Insta360HLSPlayback(configuration: .init(assetID: "00000000-0000-0000-0000-000000000001", url: url,
                                                        authorization: "Bearer synthetic-token"), settings: settings)
    }
}

/// 私有合成传输，任何原片/清单读取或缺失鉴权都会直接失败；请求记录由 Mutex 保护。
private final nonisolated class PanoramaHTTPFixture: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[String]>([])
    static let stops = Mutex<Int>(0)
    /// request 必须指向合成域；返回是否由本传输处理。
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "panorama.invalid"
    }

    /// 返回原请求，不重写路径、认证或方法。
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    /// 验证只允许 stream 控制路径，再按 mode 返回有限响应；不生成任何媒体。
    override func startLoading() {
        guard let url = request.url, url.path.hasSuffix("/stream"),
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-token"
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        Self.requests.withLock { $0.append(request.httpMethod ?? "GET") }
        let mode = url.pathComponents[1]
        if mode == "hold" {
            return
        }
        let status = switch mode { case "busy": 503; case "missing": 404; case "unauthorized": 401; default: 200 }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        let body = mode == "oversize" ? String(repeating: "x", count: 4097)
            : "{\"state\":\"\(mode == "failed" ? "failed" : mode == "invalid" ? "unexpected" : "ready")\",\"complete\":false,\"durationSeconds\":48}"
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    /// 只确认悬挂请求收到取消，排除其他已完成夹具的迟到回调。
    override func stopLoading() {
        if request.url?.pathComponents.contains("hold") == true {
            Self.stops.withLock { $0 += 1 }
        }
    }
}
