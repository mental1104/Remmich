import Foundation
@testable import Remmich

nonisolated let photoAIResultsFixtureAssetID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
nonisolated let photoAIResultsFixtureVersionID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

/// 独立声明完整flat wire详情，不调用产品DTO编码器；参数仅切换合成身份、报告分支/状态与旧regions兼容。
/// ready才提供已保存报告，parentID同时控制版本父引用及upload父亮度；返回UTF8 JSON，所有required nullable显式存在。
nonisolated func photoAIResultsDetailJSON(assetID: UUID = photoAIResultsFixtureAssetID, versionID: UUID = photoAIResultsFixtureVersionID,
                                          kind: String = "codex", state: String = "ready", legacyRegions: Bool = false, parentID: UUID? = nil) throws -> String
{
    let histogram: [String: Any] = ["darkPercent": 20, "middlePercent": 60, "brightPercent": 20, "blackClippedPercent": 0, "whiteClippedPercent": 0]
    let step: [String: Any] = ["tool": "Synthetic tool", "change": "Synthetic change", "check": "Synthetic check"]
    var render: [String: Any] = ["crop": ["left": 0, "top": 0, "right": 0, "bottom": 0], "exposure": 0, "warmth": 0, "contrast": 0, "saturation": 1]
    if !legacyRegions {
        render["regions"] = []
    }
    let plan: [String: Any] = ["verdict": "Synthetic verdict", "score": 5, "diagnosis": "Synthetic diagnosis", "style": "Synthetic style",
                               "mask": "Synthetic mask", "curve": "Synthetic curve", "recoverable": "Synthetic scope", "limits": "Synthetic limits",
                               "lightroom": [step], "snapseed": [step], "photomator": [step], "render": render]
    var report: [String: Any] = ["kind": kind, "source": "preview", "original": histogram]
    if kind == "upload" {
        report["edited"] = histogram
        report["parent"] = NSNull()
        if parentID != nil {
            report["parent"] = histogram
        }
        report["review"] = ["verdict": "Synthetic upload verdict", "improvements": ["Synthetic improvement"],
                            "regressions": ["Synthetic regression"], "nextStep": "Synthetic next step"]
    } else {
        report["plan"] = plan
    }
    var value: [String: Any] = ["id": versionID.uuidString, "assetId": assetID.uuidString, "assetName": "synthetic.jpg",
                                "parentId": parentID?.uuidString as Any? ?? NSNull(), "kind": kind, "editor": NSNull(),
                                "filename": kind == "upload" ? "synthetic-edited.jpg" : "codex-preview.jpg", "extension": "jpg", "note": "Synthetic note",
                                "state": state, "committedAt": NSNull(), "createdAt": "2026-01-01T00:00:00.000Z", "analyzing": false,
                                "report": NSNull()]
    if kind == "upload" {
        value["editor"] = "lightroom"
    }
    if state == "ready" {
        value["report"] = report
    }
    let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    guard let string = String(data: data, encoding: .utf8) else { throw URLError(.cannotDecodeRawData) }
    return string
}
