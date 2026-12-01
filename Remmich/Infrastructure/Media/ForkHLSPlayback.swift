import AVFoundation
import Foundation

/// 一次详情打开持有的远端 HLS 租约；URL 只含随机打开 ID，不含认证凭据。
nonisolated struct ForkHLSPlayback: Sendable {
    let stream: AuthenticatedVideoStreamConfiguration
    let assetRoot: URL

    /// 只查询独立能力入口，不请求主列表或触发转码；404 表示旧服务端。
    /// - Parameters: baseURL 为当前已验证 API 根地址，authorization 为该账号现有 Bearer 认证。
    /// - Returns: 支持本协议且已开启 HLS 时为 true；认证或临时服务故障继续抛错。
    @concurrent static func supported(baseURL: URL, authorization: String,
                                      settings: URLSessionConfiguration = .ephemeral) async throws -> Bool
    {
        struct Capability: Decodable { let version: Int; let realtimeTranscoding: Bool }
        settings.httpCookieStorage = nil
        settings.urlCache = nil
        settings.timeoutIntervalForResource = 10
        let session = URLSession(configuration: settings, delegate: MediaRedirectAuthorizationDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let url = baseURL.appending(path: "fork/video-playback/capabilities")
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        let (bytes, raw) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = raw as? HTTPURLResponse,
              response.url?.host == url.host, response.url?.scheme == url.scheme,
              response.url?.port == url.port else { throw AuthenticatedVideoStreamError.invalidResponse }
        if response.statusCode == 404 {
            return false
        }
        if [401, 403].contains(response.statusCode) {
            throw AuthenticatedVideoStreamError.unauthorized
        }
        guard response.statusCode == 200 else { throw AuthenticatedVideoStreamError.unavailable(statusCode: response.statusCode) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 4096 else { throw AuthenticatedVideoStreamError.invalidResponse }
            data.append(byte)
        }
        let capability = try JSONDecoder().decode(Capability.self, from: data)
        return capability.version == 1 && capability.realtimeTranscoding
    }

    /// 将同一次打开的主列表直接交给 AVFoundation；两个 Cookie 分别限制到 Fork 和官方资产路径。
    /// - Returns: 原生自适应 HLS 资产；不预读主列表、初始化文件或媒体分片。
    func asset() throws -> AVURLAsset {
        let masterCookie = try AuthenticatedVideoStreamSource.playbackCookie(configuration: stream)
        let mediaCookie = try AuthenticatedVideoStreamSource.playbackCookie(configuration: .init(
            assetID: stream.assetID, url: assetRoot.appending(path: "video/playback"), authorization: stream.authorization
        ))
        return AVURLAsset(url: stream.url, options: [AVURLAssetHTTPCookiesKey: [masterCookie, mediaCookie],
                                                     AVURLAssetOverrideMIMETypeKey: "application/vnd.apple.mpegurl"])
    }

    /// 关闭详情后尽力释放本次租约；调用方先验证账号和地址仍有效，失败由服务端租约过期回收。
    @concurrent func release() async {
        let settings = URLSessionConfiguration.ephemeral
        settings.httpCookieStorage = nil
        settings.urlCache = nil
        settings.timeoutIntervalForResource = 5
        let session = URLSession(configuration: settings)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: stream.url.deletingLastPathComponent())
        request.httpMethod = "DELETE"
        request.timeoutInterval = 4
        request.setValue(stream.authorization, forHTTPHeaderField: "Authorization")
        _ = try? await session.data(for: request)
    }
}
