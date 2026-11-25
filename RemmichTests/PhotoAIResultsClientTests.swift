import Foundation
import Testing
@testable import Remmich

/// 真实manager→私有URLSession的只读AI合同；所有响应是合成数据，未知路径直接失败，绝不连接模型或媒体库。
@Suite("Saved AI results client")
@MainActor struct PhotoAIResultsClientTests {
    /// 分析开关关闭不影响历史读取；两种报告都经过真实HTTP，旧regions缺省兼容且Markdown只保留文本字节。
    @Test(arguments: ["codex", "upload"])
    func readsSavedResultsWithoutAnalysisOrWrites(_ kind: String) async throws {
        let detailJSON = try photoAIResultsDetailJSON(kind: kind, legacyRegions: true)
        let root = #"{"enabled":true,"analysisEnabled":false,"projects":[{"assetId":"\#(photoAIResultsFixtureAssetID)","assetName":"synthetic.jpg","updatedAt":"2026-01-01T00:00:00Z"}]}"#
        let history = #"{"assetId":"\#(photoAIResultsFixtureAssetID)","assetName":"renamed.jpg","versions":[\#(detailJSON)]}"#
        let fixture = ChecksumLookupHTTPFixture(exchanges: [
            .init(method: "GET", path: aiResultsRoot, status: 200, json: root),
            .init(method: "GET", path: aiResultsAssetPath, status: 200, json: history),
            .init(method: "GET", path: aiResultsVersionPath, status: 200, json: detailJSON),
            .init(method: "GET", path: aiResultsVersionPath + "/files/report", status: 200, json: "# Synthetic report\n[link](https://external.invalid/private)", contentType: "text/markdown; charset=utf-8"),
        ])
        defer { fixture.close() }
        let client = try fixture.manager.photoAIResults()
        let overview = try await client.projects()
        #expect(overview.enabled && !overview.analysisEnabled && overview.projects.count == 1)
        let project = try await client.versions(assetID: photoAIResultsFixtureAssetID)
        #expect(project.versions.count == 1 && project.assetName == "renamed.jpg")
        let detail = try await client.version(assetID: photoAIResultsFixtureAssetID, versionID: photoAIResultsFixtureVersionID)
        #expect(detail.version == project.versions[0] && detail.version.state == .ready)
        switch try #require(detail.report) {
        case let .codex(value):
            #expect(value.original.middlePercent == 60 && value.plan.score == 5)
            #expect(value.plan.render.regions.isEmpty && value.plan.photomator.count == 1)
        case let .upload(value):
            #expect(value.parent == nil && value.edited.middlePercent == 60)
            #expect(value.review.improvements == ["Synthetic improvement"])
        }
        let file = try await client.file(assetID: photoAIResultsFixtureAssetID, versionID: photoAIResultsFixtureVersionID, kind: .report)
        #expect(file.mimeType == "text/markdown" && String(data: file.data, encoding: .utf8)?.contains("external.invalid") == true)
        let requests = await fixture.script.requests()
        #expect(requests.count == 4 && requests.allSatisfy { $0.method == "GET" && $0.body == nil && $0.cookie == nil })
        #expect(requests.allSatisfy { $0.authorization == "Bearer checksum-owner" && $0.url.host == fixture.endpoint.host })
        #expect(!fixture.manager.busy && fixture.manager.revision == 0)
    }

    /// 缺扩展只属于根能力GET；详情404保留文件/版本不存在语义，其他权限/存储码和非200成功不能伪装空结果。
    @Test(arguments: [(true, 404), (true, 405), (true, 501), (true, 401), (true, 403), (true, 503),
                      (false, 404), (false, 503), (true, 201), (false, 202)])
    func preservesExactHTTPFailures(_ capability: Bool, _ status: Int) async throws {
        let fixture = ChecksumLookupHTTPFixture(exchanges: [.init(method: "GET", path: capability ? aiResultsRoot : aiResultsVersionPath, status: status, json: "{}")])
        defer { fixture.close() }
        let client = try fixture.manager.photoAIResults()
        let expected: PhotoAIResultsError = capability && [404, 405, 501].contains(status) ? .unsupported :
            (200 ... 299).contains(status) ? .invalidResponse : .http(status)
        do {
            if capability {
                _ = try await client.projects()
            } else {
                _ = try await client.version(assetID: photoAIResultsFixtureAssetID, versionID: photoAIResultsFixtureVersionID)
            }
            Issue.record("An invalid HTTP response was accepted.")
        } catch let error as PhotoAIResultsError { #expect(error == expected) }
        let requests = await fixture.script.requests()
        #expect(requests.count == 1 && requests[0].method == "GET")
    }

    /// disabled是真实能力状态；必须连接才可拿client，读取disabled不触发项目历史或写操作。
    @Test func distinguishesDisconnectedAndDisabled() async throws {
        let manager = LibraryManagementController()
        #expect(throws: PhotoAIResultsError.unavailable) { try manager.photoAIResults() }
        let fixture = ChecksumLookupHTTPFixture(exchanges: [.init(method: "GET", path: aiResultsRoot, status: 200,
                                                                  json: #"{"enabled":false,"analysisEnabled":false,"projects":[]}"#)])
        defer { fixture.close() }
        let overview = try await fixture.manager.photoAIResults().projects()
        #expect(!overview.enabled && overview.projects.isEmpty)
        let requests = await fixture.script.requests()
        #expect(requests.count == 1)
    }

    /// 错照片/版本不能在合法200后被发布；列表逐成员身份与唯一ID也必须验证。
    @Test(arguments: ["detail-asset", "detail-version", "history-asset", "history-member", "history-duplicate"])
    func rejectsCrossAssetAndDuplicateIdentities(_ variant: String) async throws {
        let other = try #require(UUID(uuidString: "33333333-3333-4333-8333-333333333333"))
        let detail = try photoAIResultsDetailJSON(assetID: variant == "detail-asset" || variant == "history-member" ? other : photoAIResultsFixtureAssetID,
                                                  versionID: variant == "detail-version" ? other : photoAIResultsFixtureVersionID)
        let isHistory = variant.hasPrefix("history")
        let history = #"{"assetId":"\#(variant == "history-asset" ? other : photoAIResultsFixtureAssetID)","assetName":"synthetic.jpg","versions":[\#(detail)\#(variant == "history-duplicate" ? "," + detail : "")]}"#
        let fixture = ChecksumLookupHTTPFixture(exchanges: [.init(method: "GET", path: isHistory ? aiResultsAssetPath : aiResultsVersionPath,
                                                                  status: 200, json: isHistory ? history : detail)])
        defer { fixture.close() }
        let client = try fixture.manager.photoAIResults()
        await #expect(throws: PhotoAIResultsError.invalidResponse) {
            if isHistory {
                _ = try await client.versions(assetID: photoAIResultsFixtureAssetID)
            } else {
                _ = try await client.version(assetID: photoAIResultsFixtureAssetID, versionID: photoAIResultsFixtureVersionID)
            }
        }
    }

    /// 文件按用途核MIME，不接受HTML/SVG等主动内容；合法Markdown也不得通过无效UTF8读取。
    @Test(arguments: [(PhotoAIResultsFileKind.original, "image/png"), (.preview, "text/html"), (.annotation, "image/jpeg"),
                      (.image, "image/svg+xml"), (.report, "text/html"), (.report, "application/octet-stream")])
    func rejectsUnexpectedFileMIME(_ kind: PhotoAIResultsFileKind, _ mime: String) async throws {
        let fixture = ChecksumLookupHTTPFixture(exchanges: [.init(method: "GET", path: aiResultsVersionPath + "/files/" + kind.rawValue,
                                                                  status: 200, json: "synthetic", contentType: mime)])
        defer { fixture.close() }
        await #expect(throws: PhotoAIResultsError.invalidContentType) {
            try await fixture.manager.photoAIResults().file(assetID: photoAIResultsFixtureAssetID, versionID: photoAIResultsFixtureVersionID, kind: kind)
        }
    }

    /// 页面取消或管理会话换代实际退休URLSession请求；旧响应不变成新客户端成功，GET从不占写入busy。
    @Test(arguments: ["task", "account", "endpoint", "clear"])
    func retiresHeldReads(_ transition: String) async throws {
        let fixture = ChecksumLookupHTTPFixture(exchanges: [.init(method: "GET", path: aiResultsRoot, status: 200,
                                                                  json: #"{"enabled":true,"analysisEnabled":false,"projects":[]}"#, held: true)])
        defer { fixture.close() }
        let client = try fixture.manager.photoAIResults()
        let generation = fixture.manager.generation
        let task = Task {
            defer { Task { await fixture.script.operationFinished() } }
            return try await client.projects()
        }
        let entered = await fixture.script.waitForHeld()
        guard entered else { task.cancel(); _ = await task.result; Issue.record("The held request was not reached."); return }
        if transition == "task" {
            task.cancel()
        } else if transition == "clear" {
            fixture.manager.configure(session: nil, endpoint: nil)
        } else {
            let endpoint = transition == "endpoint" ? fixture.endpoint.appending(path: "other-api") : fixture.endpoint
            fixture.manager.configure(session: checksumLookupSession(endpoint: endpoint, user: "88888888-8888-4888-8888-888888888888", token: "other"), endpoint: endpoint)
        }
        await fixture.script.release()
        switch await task.result {
        case .success: Issue.record("A retired request returned a result.")
        case let .failure(error):
            if transition == "task" {
                #expect(error is CancellationError)
            }
        }
        await fixture.script.waitForHeldResponderExit()
        #expect(!fixture.manager.busy)
        #expect((fixture.manager.generation == generation) == (transition == "task"))
        let requests = await fixture.script.requests()
        #expect(requests.count == 1 && requests[0].method == "GET")
    }
}

private nonisolated let aiResultsRoot = "fork/photo-edit-advice"
private nonisolated let aiResultsAssetPath = "fork/photo-edit-advice/assets/\(photoAIResultsFixtureAssetID.uuidString.lowercased())"
private nonisolated let aiResultsVersionPath = "\(aiResultsAssetPath)/versions/\(photoAIResultsFixtureVersionID.uuidString.lowercased())"
