import Foundation

/// 本页所需的有限失败分类；只输出安全ASCII说明，不携带服务正文、密钥、对话或照片上下文。
nonisolated enum PhotoCopilotError: Error, Equatable, Sendable, LocalizedError {
    case unsupported, unavailable, invalidMessage, invalidResponse, invalidContentType, truncatedStream, streamLimitExceeded, transport
    case http(Int)

    /// 返回本地安全说明；POST的transport/取消仍可能已受理，调用方不能据此重发。
    var errorDescription: String? {
        switch self {
        case .unsupported: "Photo Copilot is not supported by this server."
        case .unavailable: "Connect to the current account before opening Photo Copilot."
        case .invalidMessage: "Enter a message of 1 to 16000 UTF-16 code units without NUL."
        case .invalidResponse: "The Photo Copilot response could not be verified. Reload the known conversation."
        case .invalidContentType: "The server returned an unexpected Photo Copilot content type."
        case .truncatedStream: "The Photo Copilot stream ended inside an event. Reconnect without resending the message."
        case .streamLimitExceeded: "The Photo Copilot stream exceeded its safe limits. Reload the known conversation."
        case .transport: "The connection ended without a confirmed result. Reload before another action."
        case let .http(status): "Photo Copilot returned HTTP \(status). Reload before another action."
        }
    }
}

/// 服务端实际选用图源，不从客户端本地优先缓存或文件扩展名猜测模型看到了什么。
nonisolated enum PhotoCopilotImageSource: String, Decodable, Equatable, Sendable, CaseIterable {
    case original, converted, preview, unavailable
    case embeddedPreview = "embedded-preview"
}

/// 状态名与busy分别保留服务事实；不自行推断stopping或断流已经完成。
nonisolated enum PhotoCopilotSessionStatus: String, Decodable, Equatable, Sendable, CaseIterable {
    case idle, starting, running, stopping, completed, interrupted, failed
}

/// 只允许服务公开的用户/助手正文，不接受隐藏推理或任意系统消息角色。
nonisolated enum PhotoCopilotMessageRole: String, Decodable, Equatable, Sendable { case user, assistant }

/// 当前用户在一张照片上的历史会话摘要；UUID身份与可为空的标题字符串来自服务器。
nonisolated struct PhotoCopilotSessionSummary: Decodable, Equatable, Identifiable, Sendable {
    let id: UUID
    let title: String
}

/// 服务端完整可见消息；空助手正文是合法流式起始，客户端按UUID替换而非追加delta。
nonisolated struct PhotoCopilotMessage: Decodable, Equatable, Identifiable, Sendable {
    let id: UUID
    let role: PhotoCopilotMessageRole
    let text: String
}

/// 模型上下文中的可见相簿，不包含客户端本地相簿或服务端目录路径。
nonisolated struct PhotoCopilotAlbum: Decodable, Equatable, Identifiable, Sendable { let id: UUID; let name: String }
/// 模型上下文中的实际标签，不是允许客户端修改标签的授权。
nonisolated struct PhotoCopilotTag: Decodable, Equatable, Identifiable, Sendable { let id: UUID; let value: String }
/// 模型上下文中的可见人物名称，不额外识别人脸或推断身份。
nonisolated struct PhotoCopilotPerson: Decodable, Equatable, Identifiable, Sendable { let id: UUID; let name: String }

/// 当前服务的12个公开EXIF字段；每个key必须存在，显式null与缺字段不能混同。
nonisolated struct PhotoCopilotExif: Decodable, Equatable, Sendable {
    let fileSizeInByte: Double?
    let dateTimeOriginal: String?
    let make: String?
    let model: String?
    let lensModel: String?
    let focalLength: Double?
    let fNumber: Double?
    let exposureTime: String?
    let iso: Double?
    let latitude: Double?
    let longitude: Double?
    let description: String?
    private enum CodingKeys: String, CodingKey {
        case fileSizeInByte, dateTimeOriginal, make, model, lensModel, focalLength, fNumber, exposureTime, iso, latitude, longitude, description
    }

    /// decoder只读取本次服务快照，全部nullable字段仍要求键存在，未知附加字段保持兼容。
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        fileSizeInByte = try values.copilotNullable(Double.self, forKey: .fileSizeInByte)
        dateTimeOriginal = try values.copilotNullable(String.self, forKey: .dateTimeOriginal)
        make = try values.copilotNullable(String.self, forKey: .make)
        model = try values.copilotNullable(String.self, forKey: .model)
        lensModel = try values.copilotNullable(String.self, forKey: .lensModel)
        focalLength = try values.copilotNullable(Double.self, forKey: .focalLength)
        fNumber = try values.copilotNullable(Double.self, forKey: .fNumber)
        exposureTime = try values.copilotNullable(String.self, forKey: .exposureTime)
        iso = try values.copilotNullable(Double.self, forKey: .iso)
        latitude = try values.copilotNullable(Double.self, forKey: .latitude)
        longitude = try values.copilotNullable(Double.self, forKey: .longitude)
        description = try values.copilotNullable(String.self, forKey: .description)
        guard [fileSizeInByte, focalLength, fNumber, iso, latitude, longitude].allSatisfy({ $0?.isFinite != false }) else { throw PhotoCopilotError.invalidResponse }
    }
}

/// 完整的当前照片上下文；首片只接受版本1的IMAGE，恢复缓存不意味着服务器已刷新过这些字段。
nonisolated struct PhotoCopilotContext: Decodable, Equatable, Sendable {
    let version: Int
    let assetId: UUID
    let fileName: String
    let type: String
    let mimeType: String?
    let width: Double?
    let height: Double?
    let exif: PhotoCopilotExif
    let albums: [PhotoCopilotAlbum]
    let tags: [PhotoCopilotTag]
    let people: [PhotoCopilotPerson]
    private enum CodingKeys: String, CodingKey { case version, assetId, fileName, type, mimeType, width, height, exif, albums, tags, people }

    /// decoder为真实context；required nullable字段缺失、未知版本/类型或非有限数字都不能伪作完整上下文。
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        assetId = try values.decode(UUID.self, forKey: .assetId)
        fileName = try values.decode(String.self, forKey: .fileName)
        type = try values.decode(String.self, forKey: .type)
        mimeType = try values.copilotNullable(String.self, forKey: .mimeType)
        width = try values.copilotNullable(Double.self, forKey: .width)
        height = try values.copilotNullable(Double.self, forKey: .height)
        exif = try values.decode(PhotoCopilotExif.self, forKey: .exif)
        albums = try values.decode([PhotoCopilotAlbum].self, forKey: .albums)
        tags = try values.decode([PhotoCopilotTag].self, forKey: .tags)
        people = try values.decode([PhotoCopilotPerson].self, forKey: .people)
        guard version == 1, type == "IMAGE", width?.isFinite != false, height?.isFinite != false else { throw PhotoCopilotError.invalidResponse }
    }
}

/// HTTP与SSE共用的完整会话快照；error键required nullable，不能把坏响应当空历史或一次正文增量。
nonisolated struct PhotoCopilotSnapshot: Decodable, Equatable, Sendable {
    let id: UUID
    let assetId: UUID
    let fileName: String
    let context: PhotoCopilotContext
    let image: PhotoCopilotImageSource
    let status: PhotoCopilotSessionStatus
    let busy: Bool
    let error: String?
    let messages: [PhotoCopilotMessage]
    private enum CodingKeys: String, CodingKey { case id, assetId, fileName, context, image, status, busy, error, messages }

    /// decoder为一次完整服务快照；验证内部照片身份与消息唯一性，不推导status和busy的未定义组合。
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        assetId = try values.decode(UUID.self, forKey: .assetId)
        fileName = try values.decode(String.self, forKey: .fileName)
        context = try values.decode(PhotoCopilotContext.self, forKey: .context)
        image = try values.decode(PhotoCopilotImageSource.self, forKey: .image)
        status = try values.decode(PhotoCopilotSessionStatus.self, forKey: .status)
        busy = try values.decode(Bool.self, forKey: .busy)
        error = try values.copilotNullable(String.self, forKey: .error)
        messages = try values.decode([PhotoCopilotMessage].self, forKey: .messages)
        guard context.assetId == assetId, context.fileName == fileName, Set(messages.map(\.id)).count == messages.count else { throw PhotoCopilotError.invalidResponse }
    }

    /// assetID是本页照片，sessionID为已知会话或新建nil；错照片/错会话均拒绝而不发布。
    func validate(assetID: UUID, sessionID: UUID? = nil) throws {
        guard assetId == assetID, sessionID == nil || id == sessionID else { throw PhotoCopilotError.invalidResponse }
    }
}

/// .connected只在真实200/SSE MIME后发布；heartbeat不改变正文，snapshot必须完整替换。
nonisolated enum PhotoCopilotEvent: Equatable, Sendable {
    case connected, heartbeat
    case snapshot(PhotoCopilotSnapshot)
}

private extension KeyedDecodingContainer {
    /// key为当前合同required nullable键，type为其非null类型；缺键抛错，明确null才返回nil。
    nonisolated func copilotNullable<Value: Decodable>(_ type: Value.Type, forKey key: Key) throws -> Value? {
        guard contains(key) else { throw DecodingError.keyNotFound(key, .init(codingPath: codingPath, debugDescription: "Missing required nullable field.")) }
        return try decodeIfPresent(type, forKey: key)
    }
}
