import Foundation

/// 已入库AI结果的只读能力与项目目录；analysisEnabled只描述分析开关，不限制读取历史。
nonisolated struct PhotoAIResultsOverview: Decodable, Equatable, Sendable {
    let enabled: Bool
    let analysisEnabled: Bool
    let projects: [PhotoAIResultsProjectSummary]
}

/// 一个已有项目的原图库身份；updatedAt来自版本最大创建时间，并非图库资源revision。
nonisolated struct PhotoAIResultsProjectSummary: Decodable, Equatable, Identifiable, Sendable {
    let assetId: UUID
    let assetName: String
    let updatedAt: Date
    var id: UUID {
        assetId
    }

    private enum CodingKeys: String, CodingKey { case assetId, assetName, updatedAt }

    /// decoder为当前私有GET响应；时间必须是可解析ISO时间，不能将坏时间默认为现在。
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        assetId = try values.decode(UUID.self, forKey: .assetId)
        assetName = try values.decode(String.self, forKey: .assetName)
        updatedAt = try PhotoAIResultsDecoding.date(values.decode(String.self, forKey: .updatedAt))
    }
}

/// 同一个原图库照片的完整历史列表；工作台version ID不能当成图库Asset ID。
nonisolated struct PhotoAIResultsProject: Decodable, Equatable, Sendable {
    let assetId: UUID
    let assetName: String
    let versions: [PhotoAIResultsVersion]
}

/// 服务端已持久化版本的两种来源；未知种类应明确拒绝，不能猜作模型建议。
nonisolated enum PhotoAIResultsVersionKind: String, Decodable, Sendable { case codex, upload }
/// 已保存手工版本声明的编辑器；不是本机可调用编辑器能力。
nonisolated enum PhotoAIResultsEditor: String, Decodable, Sendable { case lightroom, snapseed, photomator, other }
/// 已有版本文件的允许格式；不接受任意扩展名或报告内路径。
nonisolated enum PhotoAIResultsFileExtension: String, Decodable, Sendable { case jpg, png, webp, tiff, heic }
/// 已保存处理状态；failed没有额外error字段，pending也不代表仍有进程工作。
nonisolated enum PhotoAIResultsVersionState: String, Decodable, Sendable { case pending, ready, failed }

/// 仅当前服务进程观测到的进度摘要；queuedAt为Unix毫秒，并非完成百分比。
nonisolated struct PhotoAIResultsProgress: Decodable, Equatable, Sendable {
    /// 服务端公开的有限阶段；客户端不据此生成、重试或停止任务。
    enum Stage: String, Decodable, Sendable { case queued, preparing, analyzing, rendering, saving }
    let stage: Stage
    let queuedAt: Double
    let summary: String
}

/// 原样读取表行的公开投影；三个nullable键必须出现，缺字段不能被误读成合法null。
nonisolated struct PhotoAIResultsVersion: Decodable, Equatable, Identifiable, Sendable {
    let id: UUID
    let assetId: UUID
    let assetName: String
    let parentId: UUID?
    let kind: PhotoAIResultsVersionKind
    let editor: PhotoAIResultsEditor?
    let filename: String
    let fileExtension: PhotoAIResultsFileExtension
    let note: String
    let state: PhotoAIResultsVersionState
    let committedAt: Date?
    let createdAt: Date
    let analyzing: Bool
    let progress: PhotoAIResultsProgress?

    private enum CodingKeys: String, CodingKey {
        case id, assetId, assetName, parentId, kind, editor, filename, note, state, committedAt, createdAt, analyzing, progress
        case fileExtension = "extension"
    }

    /// decoder仅提供当前版本；明确null与缺字段分开，progress可缺但出现时必须是完整对象。
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        assetId = try values.decode(UUID.self, forKey: .assetId)
        assetName = try values.decode(String.self, forKey: .assetName)
        parentId = try PhotoAIResultsDecoding.nullable(UUID.self, from: values, key: .parentId)
        kind = try values.decode(PhotoAIResultsVersionKind.self, forKey: .kind)
        editor = try PhotoAIResultsDecoding.nullable(PhotoAIResultsEditor.self, from: values, key: .editor)
        filename = try values.decode(String.self, forKey: .filename)
        fileExtension = try values.decode(PhotoAIResultsFileExtension.self, forKey: .fileExtension)
        note = try values.decode(String.self, forKey: .note)
        state = try values.decode(PhotoAIResultsVersionState.self, forKey: .state)
        committedAt = try PhotoAIResultsDecoding.nullable(String.self, from: values, key: .committedAt).map(PhotoAIResultsDecoding.date)
        createdAt = try PhotoAIResultsDecoding.date(values.decode(String.self, forKey: .createdAt))
        analyzing = try values.decode(Bool.self, forKey: .analyzing)
        progress = try values.contains(.progress) ? values.decode(PhotoAIResultsProgress.self, forKey: .progress) : nil
        if let progress, !progress.queuedAt.isFinite {
            throw PhotoAIResultsError.invalidResponse
        }
    }
}

/// 详情wire仍是扁平Version+report；领域层拆开两部分，防止把报告当成可写编辑参数。
nonisolated struct PhotoAIResultsDetail: Decodable, Equatable, Sendable {
    let version: PhotoAIResultsVersion
    let report: PhotoAIResultsReport?
    private enum CodingKeys: String, CodingKey { case report }

    /// decoder为同一详情响应；ready必须有合法报告，其他状态保留明确null，种类也必须一致。
    init(from decoder: any Decoder) throws {
        version = try PhotoAIResultsVersion(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        report = try PhotoAIResultsDecoding.nullable(PhotoAIResultsReport.self, from: values, key: .report)
        guard (version.state == .ready) == (report != nil), report == nil || report?.kind == version.kind else {
            throw PhotoAIResultsError.invalidResponse
        }
    }
}

/// 五条固定私有文件GET；original为2400px以内sRGB分析输入，绝不是图库原始字节。
nonisolated enum PhotoAIResultsFileKind: String, CaseIterable, Sendable { case original, preview, image, annotation, report }

/// 已按白名单MIME及字节上限接收的内存文件；不保存磁盘、不执行HTML或跟随文内URL。
nonisolated struct PhotoAIResultsFile: Equatable, Sendable {
    let data: Data
    let mimeType: String
}

/// 不携带响应正文、私有路径、token或报告内容的只读错误；精确HTTP码供页面区分权限和缺失。
nonisolated enum PhotoAIResultsError: LocalizedError, Equatable, Sendable {
    case unavailable, unsupported, invalidResponse, invalidContentType, sizeLimitExceeded, transport
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .unavailable: "Connect to the server before reading saved AI results."
        case .unsupported: "The server does not provide the saved AI results route."
        case .invalidResponse: "The saved AI results response does not match the supported schema."
        case .invalidContentType: "The saved AI result file has an unsupported content type."
        case .sizeLimitExceeded: "The saved AI result exceeds the safe read limit."
        case .transport: "The saved AI results request failed. Refresh to read again."
        case let .http(code): "The server returned HTTP \(code)."
        }
    }
}

/// 本领域自己的解码小边界；不改变全局JSONDecoder日期策略或其他管理DTO。
nonisolated enum PhotoAIResultsDecoding {
    /// raw为服务端ISO字符串；同时接受官方秒与小数秒格式，解析失败保持错误。
    static func date(_ raw: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: raw) else { throw PhotoAIResultsError.invalidResponse }
        return date
    }

    /// type为nullable值类型，values/key为本次响应容器；缺key直接失败，只允许显式null产生nil。
    static func nullable<T: Decodable, K: CodingKey>(_ type: T.Type, from values: KeyedDecodingContainer<K>, key: K) throws -> T? {
        guard values.contains(key) else { throw DecodingError.keyNotFound(key, .init(codingPath: values.codingPath, debugDescription: "Missing required nullable field.")) }
        return try values.decodeIfPresent(type, forKey: key)
    }
}
