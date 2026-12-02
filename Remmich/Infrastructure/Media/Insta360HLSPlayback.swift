import AVFoundation
import Foundation

/// INSV 私有流的只读状态；ready 只表示可起播，complete 才表示全片生成完毕。
nonisolated struct Insta360StreamStatus: Decodable, Sendable {
    let state: String
    let complete: Bool
    let durationSeconds: Double?
}

/// 单次详情的鉴权控制通道；请求任务取消会传播至 URLSession，不使用全局 Cookie 存储。
@MainActor final class Insta360HLSPlayback {
    let configuration: AuthenticatedVideoStreamConfiguration
    private let session: URLSession

    /// configuration 必须指向当前账号的 stream/master.m3u8；settings 允许测试注入私有传输。
    init(configuration: AuthenticatedVideoStreamConfiguration, settings: URLSessionConfiguration = .ephemeral) {
        self.configuration = configuration
        settings.httpCookieStorage = nil
        settings.urlCache = nil
        settings.timeoutIntervalForResource = 15
        session = URLSession(configuration: settings, delegate: Insta360ControlRedirectDelegate(), delegateQueue: nil)
    }

    /// position 为实际播放秒数；nil 只查询状态，非 nil 仅在用户播放意图有效时申请窗口。
    /// 返回有界 JSON 状态；鉴权、缺失接口及生成失败保留明确错误，绝不读取 INSV 原片。
    func status(requesting position: Double? = nil) async throws -> Insta360StreamStatus {
        try Task.checkCancellation()
        // 控制接口使用无尾斜杠的规范路径，避免为了规范化而需要鉴权重定向。
        let url = configuration.url.deletingLastPathComponent().deletingLastPathComponent().appending(path: "stream")
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue(configuration.authorization, forHTTPHeaderField: "Authorization")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let position {
            guard position.isFinite, position >= 0 else { throw AuthenticatedVideoStreamError.invalidRequest }
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["positionSeconds": position])
        }
        let (bytes, raw) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = raw as? HTTPURLResponse, response.url == url else {
            throw AuthenticatedVideoStreamError.invalidResponse
        }
        if [401, 403].contains(response.statusCode) {
            throw AuthenticatedVideoStreamError.unauthorized
        }
        guard response.statusCode == 200 || response.statusCode == 201 else {
            throw AuthenticatedVideoStreamError.unavailable(statusCode: response.statusCode)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 4096 else { throw AuthenticatedVideoStreamError.invalidResponse }
            data.append(byte)
        }
        try Task.checkCancellation()
        let result = try JSONDecoder().decode(Insta360StreamStatus.self, from: data)
        guard ["idle", "processing", "ready", "failed"].contains(result.state),
              result.durationSeconds.map({ $0.isFinite && $0 > 0 }) ?? true
        else {
            throw AuthenticatedVideoStreamError.invalidResponse
        }
        return result
    }

    /// 使用公开 AVURLAsset Cookie API，凭据仅覆盖本资产 stream/ 的主、子列表与分片。
    /// 返回原生自适应 EVENT HLS；构造本身没有生成副作用。
    func asset(conserveBandwidth: Bool = false) throws -> AVURLAsset {
        let cookie = try AuthenticatedVideoStreamSource.playbackCookie(
            configuration: configuration, path: configuration.url.deletingLastPathComponent().path + "/"
        )
        let url = conserveBandwidth ? configuration.url.deletingLastPathComponent().appending(path: "low.m3u8") : configuration.url
        return AVURLAsset(url: url, options: [AVURLAssetHTTPCookiesKey: [cookie],
                                              AVURLAssetOverrideMIMETypeKey: "application/vnd.apple.mpegurl"])
    }

    /// 离开或换号时废弃整个私有连接；暂停由任务取消停止当前请求，保留可恢复的配置。
    func invalidate() {
        session.invalidateAndCancel()
    }
}

/// 控制请求不接受重定向；避免 Bearer 被转发至同域其他路径或另一个域名。
private final nonisolated class Insta360ControlRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    /// session/task/response/request 为 URLSession 重定向上下文；completionHandler(nil) 保留原始 3xx 失败。
    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void)
    {
        completionHandler(nil)
    }
}
