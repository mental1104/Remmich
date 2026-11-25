import Foundation

/// 增量SSE分帧器；跨网络chunk保留UTF-8原始字节，支持CR/LF/CRLF、多data行与有限总流量。
/// 只生成经过照片/会话验证的完整快照或独立心跳；不解析事件游标，不跳过坏JSON。
nonisolated struct PhotoCopilotSSEParser {
    private let assetID: UUID
    private let sessionID: UUID
    private let maximumFrameBytes: Int
    private let maximumStreamBytes: Int
    private var line = Data()
    private var dataLines: [String] = []
    private var previousCR = false
    private var firstLine = true
    private var frameBytes = 0
    private var streamBytes = 0

    /// assetID/sessionID固定本次订阅身份；两个上限单位为字节，默认4MiB单帧/128MiB本连接总量，不静默截断。
    init(assetID: UUID, sessionID: UUID, maximumFrameBytes: Int = 4 * 1024 * 1024, maximumStreamBytes: Int = 128 * 1024 * 1024) throws {
        guard maximumFrameBytes > 0, maximumStreamBytes >= maximumFrameBytes else { throw PhotoCopilotError.streamLimitExceeded }
        self.assetID = assetID; self.sessionID = sessionID
        self.maximumFrameBytes = maximumFrameBytes; self.maximumStreamBytes = maximumStreamBytes
    }

    /// byte为真实AsyncBytes下一字节；返回完整事件或nil，注释/心跳以外的坏帧明确失败。
    mutating func append(_ byte: UInt8) throws -> PhotoCopilotEvent? {
        guard streamBytes < maximumStreamBytes, frameBytes < maximumFrameBytes else { throw PhotoCopilotError.streamLimitExceeded }
        streamBytes += 1; frameBytes += 1
        if byte == 13 {
            previousCR = true
            return try finishLine()
        }
        if byte == 10 {
            if previousCR {
                previousCR = false; return nil
            }
            return try finishLine()
        }
        previousCR = false; line.append(byte)
        return nil
    }

    /// bytes为任意网络片段；与逐字节入口共用同一状态机，不能把chunk当作一帧。
    mutating func append(_ bytes: Data) throws -> [PhotoCopilotEvent] {
        var events: [PhotoCopilotEvent] = []
        for byte in bytes {
            if let event = try append(byte) {
                events.append(event)
            }
        }
        return events
    }

    /// EOF不得把未闭合行或未空行结束的data当作完成事件；干净边界由网络层另报连接结束。
    func finish() throws {
        guard line.isEmpty, dataLines.isEmpty else { throw PhotoCopilotError.truncatedStream }
    }

    /// 完成一条UTF-8行；空行才提交全部data，其余字段只计入大小，不作为权限或恢复游标。
    private mutating func finishLine() throws -> PhotoCopilotEvent? {
        guard var text = String(data: line, encoding: .utf8) else { throw PhotoCopilotError.invalidResponse }
        line.removeAll(keepingCapacity: true)
        if firstLine {
            firstLine = false; if text.hasPrefix("\u{FEFF}") {
                text.removeFirst()
            }
        }
        if text.isEmpty {
            frameBytes = 0
            guard !dataLines.isEmpty else { return nil }
            let payload = Data(dataLines.joined(separator: "\n").utf8)
            dataLines.removeAll(keepingCapacity: true)
            do {
                let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any]
                if object?.count == 1, object?["heartbeat"] != nil {
                    struct Heartbeat: Decodable { let heartbeat: Bool }
                    guard try JSONDecoder().decode(Heartbeat.self, from: payload).heartbeat else { throw PhotoCopilotError.invalidResponse }
                    return .heartbeat
                }
                let snapshot = try JSONDecoder().decode(PhotoCopilotSnapshot.self, from: payload)
                try snapshot.validate(assetID: assetID, sessionID: sessionID)
                return .snapshot(snapshot)
            } catch { throw PhotoCopilotError.invalidResponse }
        }
        if text.hasPrefix(":") {
            return nil
        }
        let field: String
        var value: String
        if let colon = text.firstIndex(of: ":") {
            field = String(text[..<colon]); value = String(text[text.index(after: colon)...])
            if value.first == " " {
                value.removeFirst()
            }
        } else {
            field = text; value = ""
        }
        if field == "data" {
            dataLines.append(value)
        }
        return nil
    }
}
