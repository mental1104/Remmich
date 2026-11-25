import Foundation
@testable import Remmich

nonisolated let photoCopilotFixtureAssetID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
nonisolated let photoCopilotFixtureSessionID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

/// 生成独立声明的完整合成wire JSON，不调用产品DTO编码器；正文可为空，nil表示不创建该角色消息。
/// assetID/sessionID用于错身份场景，status/busy/image保持服务原值供协议反例；其余context必需键全部显式存在。
nonisolated func photoCopilotSnapshotJSON(assetID: UUID = photoCopilotFixtureAssetID, sessionID: UUID = photoCopilotFixtureSessionID,
                                          status: String = "idle", busy: Bool = false, image: String = "preview",
                                          userText: String? = nil, assistantText: String? = nil) throws -> String
{
    var messages: [[String: Any]] = []
    if let userText {
        messages.append(["id": "33333333-3333-4333-8333-333333333333", "role": "user", "text": userText])
    }
    if let assistantText {
        messages.append(["id": "44444444-4444-4444-8444-444444444444", "role": "assistant", "text": assistantText])
    }
    let exifKeys = ["fileSizeInByte", "dateTimeOriginal", "make", "model", "lensModel", "focalLength", "fNumber", "exposureTime", "iso", "latitude", "longitude", "description"]
    let exif = Dictionary(uniqueKeysWithValues: exifKeys.map { ($0, NSNull()) })
    let context: [String: Any] = ["version": 1, "assetId": assetID.uuidString, "fileName": "synthetic.png", "type": "IMAGE",
                                  "mimeType": NSNull(), "width": NSNull(), "height": NSNull(), "exif": exif,
                                  "albums": [], "tags": [], "people": []]
    let value: [String: Any] = ["id": sessionID.uuidString, "assetId": assetID.uuidString, "fileName": "synthetic.png", "context": context,
                                "image": image, "status": status, "busy": busy, "error": NSNull(), "messages": messages]
    let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    guard let json = String(data: data, encoding: .utf8) else { throw PhotoCopilotError.invalidResponse }
    return json
}
