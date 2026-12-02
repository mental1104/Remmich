import Foundation

nonisolated struct LocalSearchMetadataPage: Sendable { let data: Data; let count: Int; let next: String? }
/// Completion requires both a valid terminal frame and normal HTTP EOF.
nonisolated struct LocalSearchRelationDecoder {
    private var line = Data(), received = 0, complete = false
    mutating func append(_ byte: UInt8) throws -> LocalSearchRelation? {
        received += 1
        guard received <= 536_870_912, line.count < 262_144 else { throw LocalSearchFailure.invalidSnapshot }
        guard byte == 10 else { line.append(byte); return nil }
        if line.last == 13 {
            line.removeLast()
        }
        if line.isEmpty {
            return nil
        }
        defer { line.removeAll(keepingCapacity: true) }
        guard !complete, let event = try JSONSerialization.jsonObject(with: line) as? [String: Any], let type = event["type"] as? String, let ack = event["ack"] as? String, ack.hasPrefix(type + "|"), ack.utf8.count <= 512, let data = event["data"] as? [String: Any] else { throw LocalSearchFailure.invalidSnapshot }
        if type == "SyncCompleteV1" {
            guard UUID(uuidString: String(ack.dropFirst(type.count + 1))) != nil else { throw LocalSearchFailure.invalidSnapshot }
            complete = true; return nil
        }
        guard type != "SyncResetV1", let asset = data["assetId"] as? String, UUID(uuidString: asset) != nil else { throw LocalSearchFailure.invalidSnapshot }
        switch type {
        case "AssetOcrV1", "AssetOcrDeleteV1":
            guard let id = data["id"] as? String, UUID(uuidString: id) != nil else { throw LocalSearchFailure.invalidSnapshot }
            let deleted = type == "AssetOcrDeleteV1"
            guard deleted || (data["text"] is String && data["isVisible"] is Bool) else { throw LocalSearchFailure.invalidSnapshot }
            return .init(kind: "ocr", key: "ocr:" + id.lowercased(), assetID: asset.lowercased(), text: data["text"] as? String ?? "", deleted: deleted || data["isVisible"] as? Bool == false)
        default: throw LocalSearchFailure.invalidSnapshot
        }
    }

    func finish() throws {
        guard complete, line.isEmpty else { throw LocalSearchFailure.invalidSnapshot }
    }
}
