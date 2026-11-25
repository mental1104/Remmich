import Foundation

/// 当前管理会话的受限Copilot端口；只持不可变base/Bearer/原私有session，禁止任意路由、重定向、重试及正文日志。
/// manager换代会使原session失效；页面取消仅取消自己的HTTP/流，不invalidate共享会话或暗发Stop。
final nonisolated class PhotoCopilotClient: Sendable {
    let apiURL: URL
    private let token: String
    private let session: URLSession
    private static let maximumJSONBytes = 4 * 1024 * 1024

    /// apiURL/token/session只由当前LibraryMutationClient工厂提供，session已具NoRedirect/ephemeral/no-cookie规则。
    init(apiURL: URL, token: String, session: URLSession) {
        self.apiURL = apiURL; self.token = token; self.session = session
    }

    /// 只探测环境开关，false不是模型readiness；仅此GET的404/405/501映射unsupported。
    func status() async throws -> Bool {
        struct Status: Decodable { let enabled: Bool }
        do { return try await Self.decode(Status.self, from: json(.status)).enabled }
        catch PhotoCopilotError.http(404), PhotoCopilotError.http(405), PhotoCopilotError.http(501) { throw PhotoCopilotError.unsupported }
    }

    /// assetID为当前真实图片；返回该账号历史，坏JSON/重复会话UUID不能伪作空列表。
    func history(assetID: UUID) async throws -> [PhotoCopilotSessionSummary] {
        let values = try await Self.decode([PhotoCopilotSessionSummary].self, from: json(.history(assetID)))
        guard Set(values.map(\.id)).count == values.count else { throw PhotoCopilotError.invalidResponse }
        return values
    }

    /// sessionID缺省明确新建，提供时仅恢复已知会话；只发送{}或唯一sessionId，严格201且不自动重发。
    func open(assetID: UUID, sessionID: UUID? = nil) async throws -> PhotoCopilotSnapshot {
        struct Body: Encodable { let sessionId: UUID? }
        let body = try JSONEncoder().encode(Body(sessionId: sessionID))
        let value = try await Self.decode(PhotoCopilotSnapshot.self, from: json(.open(assetID), body: body))
        try value.validate(assetID: assetID, sessionID: sessionID)
        return value
    }

    /// message按服务端trim/UTF16上限/NUL校验；失败或超时可能已受理，不根据正文相同推断幂等或重发。
    func send(assetID: UUID, sessionID: UUID, message: String) async throws -> PhotoCopilotSnapshot {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, message.utf16.count <= 16000, !message.utf8.contains(0) else { throw PhotoCopilotError.invalidMessage }
        struct Body: Encodable { let message: String }
        let value = try await Self.decode(PhotoCopilotSnapshot.self, from: json(.send(assetID, sessionID), body: JSONEncoder().encode(Body(message: message))))
        try value.validate(assetID: assetID, sessionID: sessionID)
        return value
    }

    /// 仅用户明确点击停止时发送{}，201快照不代表已经终态；断流和页面关闭不得调用此方法。
    func stop(assetID: UUID, sessionID: UUID) async throws -> PhotoCopilotSnapshot {
        let value = try await Self.decode(PhotoCopilotSnapshot.self, from: json(.stop(assetID, sessionID), body: Data("{}".utf8)))
        try value.validate(assetID: assetID, sessionID: sessionID)
        return value
    }

    /// 返回可取消真实字节流；构造返回不代表已连接，只有200+SSE MIME后的.connected才准许发送。
    /// 小型有界缓冲溢出明确失败；每次订阅不重连、不发送Last-Event-ID、Stop或消息重放。
    func events(assetID: UUID, sessionID: UUID) async throws -> AsyncThrowingStream<PhotoCopilotEvent, Error> {
        try Task.checkCancellation()
        let request = request(.events(assetID, sessionID), body: nil)
        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(8)) { continuation in
            let worker = Task.detached { [session, request] in
                do {
                    try Task.checkCancellation()
                    let (bytes, response) = try await session.bytes(for: request)
                    let transfer = bytes.task
                    defer { transfer.cancel() }
                    try Self.check(response, expected: 200, mime: "text/event-stream")
                    try Self.emit(.connected, to: continuation)
                    var parser = try PhotoCopilotSSEParser(assetID: assetID, sessionID: sessionID)
                    try await withTaskCancellationHandler {
                        for try await byte in bytes {
                            try Task.checkCancellation()
                            if let event = try parser.append(byte) {
                                try Self.emit(event, to: continuation)
                            }
                        }
                        try Task.checkCancellation(); try parser.finish()
                        throw PhotoCopilotError.transport
                    } onCancel: { transfer.cancel() }
                } catch { continuation.finish(throwing: Self.map(error)) }
            }
            // 取消消费任务/丢弃订阅均取消producer；AsyncBytes真实transfer由其取消handler/退出defer释放。
            continuation.onTermination = { _ in worker.cancel() }
        }
    }

    /// 固定六路与方法；UUID只作路径组件，调用者不能注入URL、文件路径、owner、模型或任意请求头。
    private enum Route {
        case status, history(UUID), open(UUID), events(UUID, UUID), send(UUID, UUID), stop(UUID, UUID)
        var parts: [String] {
            let root = ["fork", "photo-copilot"]
            switch self {
            case .status: return root
            case let .history(asset), let .open(asset): return root + ["assets", asset.uuidString, "sessions"]
            case let .events(asset, session): return root + ["assets", asset.uuidString, "sessions", session.uuidString, "events"]
            case let .send(asset, session): return root + ["assets", asset.uuidString, "sessions", session.uuidString, "messages"]
            case let .stop(asset, session): return root + ["assets", asset.uuidString, "sessions", session.uuidString, "stop"]
            }
        }

        var isPOST: Bool {
            switch self { case .open, .send, .stop: true; default: false }
        }

        var isEvents: Bool {
            if case .events = self {
                true
            } else {
                false
            }
        }
    }

    /// route是本类有限枚举，body仅已知JSON；保留代理API前缀，Bearer不进入URL，缓存完全禁用。
    private func request(_ route: Route, body: Data?) -> URLRequest {
        let url = route.parts.reduce(apiURL) { $0.appendingPathComponent($1) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: route.isEvents ? 60 : 30)
        request.httpMethod = route.isPOST ? "POST" : "GET"
        request.httpBody = body
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(route.isEvents ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// route/body只来自上层窄操作；HTTP JSON也逐字节有界读取，错误状态不读取或记录私有响应正文。
    @concurrent private func json(_ route: Route, body: Data? = nil) async throws -> Data {
        do {
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: request(route, body: body))
            let transfer = bytes.task
            defer { transfer.cancel() }
            try Self.check(response, expected: route.isPOST ? 201 : 200, mime: "application/json")
            return try await withTaskCancellationHandler {
                var data = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    guard data.count < Self.maximumJSONBytes else { throw PhotoCopilotError.streamLimitExceeded }
                    data.append(byte)
                }
                try Task.checkCancellation()
                return data
            } onCancel: { transfer.cancel() }
        } catch { throw Self.map(error) }
    }

    /// response必须是精确HTTP成功与MIME；非预期2xx不是受理回执，其他错误只暴露状态码。
    private static func check(_ response: URLResponse, expected: Int, mime: String) throws {
        guard let response = response as? HTTPURLResponse else { throw PhotoCopilotError.invalidResponse }
        guard response.statusCode == expected else {
            if (200 ... 299).contains(response.statusCode) {
                throw PhotoCopilotError.invalidResponse
            }
            throw PhotoCopilotError.http(response.statusCode)
        }
        guard response.mimeType?.lowercased() == mime else { throw PhotoCopilotError.invalidContentType }
    }

    /// data为有限JSON，type为本页已知DTO；解码错误不包含原文，也不降为空对象/空历史。
    private static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw PhotoCopilotError.invalidResponse }
    }

    /// event为已验证事件；消费者过慢时失败，不能静默跳过快照造成正文/状态因果错误。
    private static func emit(_ event: PhotoCopilotEvent, to continuation: AsyncThrowingStream<PhotoCopilotEvent, Error>.Continuation) throws {
        switch continuation.yield(event) {
        case .enqueued: return
        case .dropped: throw PhotoCopilotError.streamLimitExceeded
        case .terminated: throw CancellationError()
        @unknown default: throw PhotoCopilotError.invalidResponse
        }
    }

    /// error只映射安全错误，调用取消保持CancellationError；POST transport仍是未确认，不触发内部重试。
    private static func map(_ error: any Error) -> any Error {
        if Task.isCancelled || error is CancellationError {
            return CancellationError()
        }
        if let error = error as? PhotoCopilotError {
            return error
        }
        return PhotoCopilotError.transport
    }
}
