import Foundation

/// 仅存储AI结果GET的受限客户端；借用当前管理会话，不创建模型会话、写操作或独立凭据缓存。
final nonisolated class PhotoAIResultsClient: Sendable {
    private let apiURL: URL
    private let token: String
    private let session: URLSession
    private static let jsonLimit = 4 * 1024 * 1024
    private static let imageLimit = 32 * 1024 * 1024
    private static let markdownLimit = 2 * 1024 * 1024

    /// apiURL必须是已验证API根；token/session仅由管理factory提供，沿用其NoRedirect/无Cookie/无磁盘缓存边界。
    /// 本实例不拥有会话关闭权；账户/端点换代由原LibraryMutationClient.cancel统一退休所有读取。
    init(apiURL: URL, token: String, session: URLSession) {
        self.apiURL = apiURL; self.token = token; self.session = session
    }

    /// 返回存储开关、独立分析开关和完整项目列表；仅根路由缺失被分类为unsupported。
    func projects() async throws -> PhotoAIResultsOverview {
        let response = try await read(path: [], allowedMIME: ["application/json"], limit: Self.jsonLimit, capability: true)
        let value: PhotoAIResultsOverview = try decode(response.data)
        guard Set(value.projects.map(\.assetId)).count == value.projects.count else { throw PhotoAIResultsError.invalidResponse }
        return value
    }

    /// assetID为原图库UUID；返回全部已保存版本，拒绝错照片和重复version ID，不自动截取伪分页。
    func versions(assetID: UUID) async throws -> PhotoAIResultsProject {
        let response = try await read(path: ["assets", assetID.uuidString.lowercased()], allowedMIME: ["application/json"], limit: Self.jsonLimit)
        let value: PhotoAIResultsProject = try decode(response.data)
        guard value.assetId == assetID, value.versions.allSatisfy({ $0.assetId == assetID }),
              Set(value.versions.map(\.id)).count == value.versions.count else { throw PhotoAIResultsError.invalidResponse }
        return value
    }

    /// assetID/versionID绑定同一个已有版本；返回报告只读投影，非ready明确report:nil，不补发任何生成请求。
    func version(assetID: UUID, versionID: UUID) async throws -> PhotoAIResultsDetail {
        let response = try await read(path: versionPath(assetID, versionID), allowedMIME: ["application/json"], limit: Self.jsonLimit)
        let value: PhotoAIResultsDetail = try decode(response.data)
        guard value.version.assetId == assetID, value.version.id == versionID else { throw PhotoAIResultsError.invalidResponse }
        return value
    }

    /// assetID/versionID为当前所选身份，kind只能是五条既有私有文件；返回有界内存字节和规范MIME。
    /// 不解释report.source、Markdown链接、filename或路径；original是分析输入，不能替代图库原片。
    func file(assetID: UUID, versionID: UUID, kind: PhotoAIResultsFileKind) async throws -> PhotoAIResultsFile {
        let allowed: Set<String> = switch kind {
        case .original, .preview: ["image/jpeg"]
        case .annotation: ["image/png"]
        case .image: ["image/jpeg", "image/png", "image/webp", "image/tiff", "image/heic"]
        case .report: ["text/markdown"]
        }
        return try await read(path: versionPath(assetID, versionID) + ["files", kind.rawValue], allowedMIME: allowed,
                              limit: kind == .report ? Self.markdownLimit : Self.imageLimit)
    }

    /// 两个UUID只参与固定组件，不接受用户路径；返回保留API代理前缀的版本相对路径。
    private func versionPath(_ assetID: UUID, _ versionID: UUID) -> [String] {
        ["assets", assetID.uuidString.lowercased(), "versions", versionID.uuidString.lowercased()]
    }

    /// data是已按大小/MIME约束接收的JSON；任何类型、null或身份错误保留为安全schema失败，不附带私人正文。
    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw PhotoAIResultsError.invalidResponse }
    }

    /// path仅来自上面四个固定GET入口，allowedMIME/limit按用途指定；capability只在根能力GET区分缺扩展。
    /// AsyncBytes逐字节有界读取，取消关闭真实URLSessionDataTask；HTTP错误不读取/记录正文，不自动重试。
    @concurrent
    private func read(path: [String], allowedMIME: Set<String>, limit: Int, capability: Bool = false) async throws -> PhotoAIResultsFile {
        try Task.checkCancellation()
        guard let root = URLComponents(url: apiURL, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(root.scheme?.lowercased() ?? ""), root.host != nil,
              root.user == nil, root.password == nil, root.query == nil, root.fragment == nil else { throw PhotoAIResultsError.invalidResponse }
        let url = (["fork", "photo-edit-advice"] + path).reduce(apiURL) { $0.appending(path: $1) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(allowedMIME.sorted().joined(separator: ", "), forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        do {
            let (bytes, response) = try await session.bytes(for: request)
            let transfer = bytes.task
            // 包括MIME/状态提前拒绝在内，每条退出路径都终止仍在传输的真实任务。
            defer { transfer.cancel() }
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, http.url == url else { throw PhotoAIResultsError.invalidResponse }
                guard http.statusCode == 200 else {
                    if capability, [404, 405, 501].contains(http.statusCode) {
                        throw PhotoAIResultsError.unsupported
                    }
                    if (200 ... 299).contains(http.statusCode) {
                        throw PhotoAIResultsError.invalidResponse
                    }
                    throw PhotoAIResultsError.http(http.statusCode)
                }
                guard let mime = http.mimeType?.lowercased(), allowedMIME.contains(mime) else { throw PhotoAIResultsError.invalidContentType }
                guard http.expectedContentLength <= Int64(limit) else { throw PhotoAIResultsError.sizeLimitExceeded }
                var data = Data()
                if http.expectedContentLength > 0 {
                    data.reserveCapacity(Int(http.expectedContentLength))
                }
                for try await byte in bytes {
                    guard data.count < limit else { throw PhotoAIResultsError.sizeLimitExceeded }
                    data.append(byte)
                    if data.count.isMultiple(of: 65536) {
                        try Task.checkCancellation()
                    }
                }
                try Task.checkCancellation()
                guard !data.isEmpty else { throw PhotoAIResultsError.invalidResponse }
                if mime == "text/markdown", String(data: data, encoding: .utf8) == nil {
                    throw PhotoAIResultsError.invalidResponse
                }
                return .init(data: data, mimeType: mime)
            } onCancel: { transfer.cancel() }
        } catch {
            try Task.checkCancellation()
            if let error = error as? PhotoAIResultsError {
                throw error
            }
            if error is CancellationError {
                throw CancellationError()
            }
            throw PhotoAIResultsError.transport
        }
    }
}
