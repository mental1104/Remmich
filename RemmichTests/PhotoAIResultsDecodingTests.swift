import Foundation
import Testing
@testable import Remmich

/// 合成已保存报告的完整schema回归；区分明确空值、缺失、旧版兼容与不可理解的新状态。
@Suite("Saved AI results decoding")
nonisolated struct PhotoAIResultsDecodingTests {
    /// pending/failed本来没有已保存报告；读取不能把它提升ready，也不发任何处理请求。
    @Test(arguments: ["pending", "failed"])
    func retainsUnfinishedState(_ state: String) throws {
        let json = try photoAIResultsDetailJSON(state: state)
        let detail = try JSONDecoder().decode(PhotoAIResultsDetail.self, from: Data(json.utf8))
        #expect(detail.version.state.rawValue == state && detail.report == nil && !detail.version.analyzing)
    }

    /// 旧报告唯一明确缺省是regions；其他已知必需字段、nullable和enum不能被悄悄修补。
    @Test(arguments: ["parentId", "editor", "committedAt", "report", "unknown-state", "unknown-kind", "bad-date", "progress-null",
                      "ready-null", "wrong-kind", "regions-null", "missing-warmth", "score-range", "empty-workflow", "invalid-region", "upload-parent"])
    func rejectsIncompleteOrUnsupportedReports(_ variant: String) throws {
        let source = try photoAIResultsDetailJSON(kind: variant == "upload-parent" ? "upload" : "codex")
        let object = try #require(JSONSerialization.jsonObject(with: Data(source.utf8)) as? [String: Any])
        let path: [String]
        let replacement: Any?
        switch variant {
        case "parentId", "editor", "committedAt", "report": path = [variant]; replacement = nil
        case "unknown-state": path = ["state"]; replacement = "future"
        case "unknown-kind": path = ["kind"]; replacement = "future"
        case "bad-date": path = ["createdAt"]; replacement = "not-a-timestamp"
        case "progress-null": path = ["progress"]; replacement = NSNull()
        case "ready-null": path = ["report"]; replacement = NSNull()
        case "wrong-kind": path = ["report", "kind"]; replacement = "upload"
        case "regions-null": path = ["report", "plan", "render", "regions"]; replacement = NSNull()
        case "missing-warmth": path = ["report", "plan", "render", "warmth"]; replacement = nil
        case "score-range": path = ["report", "plan", "score"]; replacement = 11
        case "empty-workflow": path = ["report", "plan", "snapseed"]; replacement = [] as [String]
        case "invalid-region":
            path = ["report", "plan", "render", "regions"]
            replacement = [["kind": "mask", "shape": "polygon", "target": "Synthetic", "x": 0, "y": 0, "width": 10, "height": 10, "exposure": 0]]
        default: path = ["report", "parent"]; replacement = nil
        }
        let bad = try JSONSerialization.data(withJSONObject: replacingAIResultField(object, path: path, replacement: replacement))
        #expect(throws: (any Error).self) { try JSONDecoder().decode(PhotoAIResultsDetail.self, from: bad) }
    }

    /// 按server schema保留边界区域（会由服务端裁边）和附加未来字段；不能把source文本变成URL请求。
    @Test func retainsCompleteRegionAndOpaqueSource() throws {
        let source = try photoAIResultsDetailJSON()
        var object = try #require(JSONSerialization.jsonObject(with: Data(source.utf8)) as? [String: Any])
        let region: [String: Any] = ["kind": "light", "shape": "rectangle", "target": "Synthetic region", "x": 97, "y": 97, "width": 100, "height": 100, "exposure": -1]
        object = replacingAIResultField(object, path: ["report", "plan", "render", "regions"], replacement: [region])
        object = replacingAIResultField(object, path: ["report", "source"], replacement: "https://opaque.invalid/never-requested")
        object["future-read-only-field"] = "kept outside known schema"
        let detail = try JSONDecoder().decode(PhotoAIResultsDetail.self, from: JSONSerialization.data(withJSONObject: object))
        let savedReport = try #require(detail.report)
        guard case let .codex(report) = savedReport else { Issue.record("The codex report was not decoded."); return }
        let result = try #require(report.plan.render.regions.first)
        #expect(result.x == 97 && result.width == 100 && result.exposure == -1)
        #expect(report.source == "https://opaque.invalid/never-requested")
    }

    /// progress仅是当前进程的有限阶段与毫秒时间，不假造百分比或持久错误；显式旧nullable仍真实为nil。
    @Test func readsProgressAndRequiredNulls() throws {
        let source = try photoAIResultsDetailJSON(state: "pending")
        var object = try #require(JSONSerialization.jsonObject(with: Data(source.utf8)) as? [String: Any])
        object["analyzing"] = true
        object["progress"] = ["stage": "analyzing", "queuedAt": 1_700_000_000_000, "summary": "Synthetic progress"]
        let detail = try JSONDecoder().decode(PhotoAIResultsDetail.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(detail.version.parentId == nil && detail.version.editor == nil && detail.version.committedAt == nil)
        #expect(detail.version.progress?.stage == .analyzing && detail.version.progress?.queuedAt == 1_700_000_000_000)
    }
}

/// object为独立合成JSON，path指定嵌套键；replacement=nil移除键，NSNull明确编码null，不调用产品编码器。
private nonisolated func replacingAIResultField(_ object: [String: Any], path: [String], replacement: Any?) -> [String: Any] {
    var result = object
    guard let key = path.first else { return result }
    if path.count == 1 {
        result[key] = replacement
    } else if let child = result[key] as? [String: Any] {
        result[key] = replacingAIResultField(child, path: Array(path.dropFirst()), replacement: replacement)
    }
    return result
}
