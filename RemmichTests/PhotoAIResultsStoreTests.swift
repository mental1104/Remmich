import Foundation
import Testing
@testable import Remmich

/// 真实Store→manager→受限client→私有URLSession；所有结果由合成HTTP生成，不直接写Store成功状态。
@Suite("Saved AI results reader") struct PhotoAIResultsStoreTests {
    /// open尚未获主actor执行权就关闭/换号；旧page连首GET也不能借新凭据发出，而非只挡迟到发布。
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    @MainActor func retiredPageCannotStartItsFirstGET(_ changeAccount: Bool) async throws {
        try await withAIResultsFixture { fixture in
            let work = try #require(fixture.store.open(using: fixture.manager)); fixture.track(work)
            if changeAccount {
                let other = AccountSession(apiURL: fixture.endpoint, accessToken: "synthetic-other", userID: UUID().uuidString,
                                           userEmail: "other@example.invalid", name: "Other", isAdmin: false, serverVersion: fixture.session.serverVersion)
                fixture.manager.configure(session: other, endpoint: fixture.endpoint)
            } else {
                fixture.store.close()
            }
            await work.value
            #expect(await fixture.server.requestCount() == 0)
            #expect(fixture.store.projects.isEmpty && fixture.store.project == nil)
        }
    }

    /// 模型开关关闭仍读取完整codex/upload；文件按明确GET读取，所有请求保持鉴权与代理前缀且零写入。
    @Test(.timeLimit(.minutes(1)), arguments: ["codex", "upload"])
    @MainActor func savedResultsRemainReadableWithAnalysisDisabled(_ kind: String) async throws {
        try await withAIResultsFixture(kind: kind) { fixture in
            await fixture.run(fixture.store.open(assetID: photoAIResultsFixtureAssetID.uuidString, using: fixture.manager))
            #expect(fixture.store.capability == .enabled && !fixture.store.analysisEnabled)
            #expect(fixture.store.project?.versions.count == 2)
            await fixture.run(fixture.store.selectVersion(photoAIResultsFixtureVersionID))
            let report = try #require(fixture.store.detail?.report)
            switch report {
            case let .codex(value):
                #expect(kind == "codex" && value.plan.score == 5 && value.plan.lightroom.first?.check == "Synthetic check")
                #expect(value.plan.snapseed.count == 1 && value.plan.photomator.count == 1 && value.plan.render.regions.isEmpty)
            case let .upload(value):
                #expect(kind == "upload" && value.review.nextStep == "Synthetic next step" && value.parent == nil)
                #expect(value.original.middlePercent == 60 && value.edited.darkPercent == 20)
            }
            for file in [PhotoAIResultsFileKind.original, .preview, .image, .report] {
                await fixture.run(fixture.store.readFile(file))
            }
            #expect(fixture.store.files[.original]?.data == aiResultsSyntheticJPEG)
            #expect(fixture.store.files[.report]?.data == Data("# Synthetic report\n".utf8))
            #expect(await fixture.server.onlySafeGETs())
            #expect(await fixture.server.requestCount() == 7)
        }
    }

    /// 关闭、缺路由、权限、存储失败和真实空项目各自可见；不会继续GET历史或把错误伪造为空成功。
    @Test(.timeLimit(.minutes(1)), arguments: ["disabled", "missing", "denied", "unavailable", "empty"])
    @MainActor func capabilityStatesDoNotMasqueradeAsEmptyHistory(_ mode: String) async throws {
        try await withAIResultsFixture { fixture in
            await fixture.server.setMode(mode)
            await fixture.run(fixture.store.open(using: fixture.manager))
            switch mode {
            case "disabled": #expect(fixture.store.capability == .disabled && fixture.store.error == nil)
            case "missing": #expect(fixture.store.capability == .unsupported && fixture.store.error != nil)
            case "empty": #expect(fixture.store.capability == .enabled && fixture.store.projects.isEmpty && fixture.store.error == nil)
            default: #expect(fixture.store.capability == .failed && fixture.store.error != nil)
            }
            #expect(await fixture.server.requestCount() == 1)
            #expect(await fixture.server.onlySafeGETs())
        }
    }

    /// pending/failed是已有保存状态；不自动轮询/重试，codex不读文件，upload允许既有preview/image但不假称有报告。
    @Test(.timeLimit(.minutes(1)), arguments: ["pending", "failed"], ["codex", "upload"])
    @MainActor func unfinishedVersionsKeepTheirActualSavedState(_ state: String, _ kind: String) async throws {
        try await withAIResultsFixture(kind: kind, state: state) { fixture in
            await fixture.run(fixture.store.open(assetID: photoAIResultsFixtureAssetID.uuidString, using: fixture.manager))
            await fixture.run(fixture.store.selectVersion(photoAIResultsFixtureVersionID))
            #expect(fixture.store.detail?.version.state.rawValue == state && fixture.store.detail?.report == nil)
            #expect(!fixture.store.canRead(.original) && !fixture.store.canRead(.report) && !fixture.store.canRead(.annotation))
            #expect(fixture.store.canRead(.preview) == (kind == "upload"))
            #expect(fixture.store.canRead(.image) == (kind == "upload"))
            #expect(await fixture.server.requestCount() == 3)
            #expect(await fixture.server.onlySafeGETs())
        }
    }

    /// 同页刷新失败保留最后确认完整报告，旧标注404独立显示；错误不能清空建议或合成近似标注。
    @Test(.timeLimit(.minutes(1))) @MainActor func refreshAndMissingAnnotationPreserveConfirmedReport() async throws {
        try await withAIResultsFixture { fixture in
            await fixture.run(fixture.store.open(assetID: photoAIResultsFixtureAssetID.uuidString, using: fixture.manager))
            await fixture.run(fixture.store.selectVersion(photoAIResultsFixtureVersionID))
            let saved = try #require(fixture.store.detail)
            await fixture.server.setMode("annotation-missing")
            await fixture.run(fixture.store.readFile(.annotation))
            #expect(fixture.store.fileErrors[.annotation] != nil && fixture.store.files[.annotation] == nil)
            #expect(fixture.store.detail == saved)
            await fixture.server.setMode("unavailable")
            await fixture.run(fixture.store.refresh())
            #expect(fixture.store.detail == saved && fixture.store.error != nil && !fixture.store.loading)
            #expect(await fixture.server.onlySafeGETs())
        }
    }

    /// 真实详情GET已等待后换版本；迟到旧详情不能覆盖新选择、清忙门或发布另一版本报告。
    @Test(.timeLimit(.minutes(1))) @MainActor func lateDetailCannotReplaceTheSelectedVersion() async throws {
        try await withAIResultsFixture { fixture in
            await fixture.run(fixture.store.open(assetID: photoAIResultsFixtureAssetID.uuidString, using: fixture.manager))
            await fixture.server.holdNextDetail()
            let old = try #require(fixture.store.selectVersion(photoAIResultsFixtureVersionID)); fixture.track(old)
            try await aiResultsEventually { await fixture.server.isHeld() }
            await fixture.run(fixture.store.selectVersion(aiResultsSecondVersion))
            await fixture.server.release(); await old.value
            #expect(fixture.store.detail?.version.id == aiResultsSecondVersion && fixture.store.selectedVersionID == aiResultsSecondVersion)
            #expect(!fixture.store.loadingDetail && fixture.store.error == nil)
            #expect(await fixture.server.onlySafeGETs())
        }
    }

    /// 文件GET真实等待中换版本、换路由或关页；旧私有字节不得进入当前页，关闭不调用任何Stop/POST。
    @Test(.timeLimit(.minutes(1)), arguments: ["version", "route", "close"])
    @MainActor func latePrivateFileCannotCrossItsOwner(_ boundary: String) async throws {
        try await withAIResultsFixture { fixture in
            await fixture.run(fixture.store.open(assetID: photoAIResultsFixtureAssetID.uuidString, using: fixture.manager))
            await fixture.run(fixture.store.selectVersion(photoAIResultsFixtureVersionID))
            await fixture.server.holdNextFile()
            let old = try #require(fixture.store.readFile(.original)); fixture.track(old)
            try await aiResultsEventually { await fixture.server.isHeld() }
            if boundary == "version" {
                await fixture.run(fixture.store.selectVersion(aiResultsSecondVersion))
            } else {
                fixture.store.close()
                if boundary == "route" {
                    fixture.manager.configure(session: fixture.session, endpoint: fixture.endpoint.appendingPathComponent("new-route"))
                }
            }
            await fixture.server.release(); await old.value
            #expect(fixture.store.files.isEmpty && fixture.store.loadingFiles.isEmpty && fixture.store.fileErrors.isEmpty)
            if boundary == "version" {
                #expect(fixture.store.detail?.version.id == aiResultsSecondVersion)
            } else {
                #expect(fixture.store.detail == nil && fixture.store.project == nil)
            }
            #expect(await fixture.server.onlySafeGETs())
        }
    }
}

private nonisolated let aiResultsSecondVersion = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
private nonisolated let aiResultsSyntheticPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl6V1sAAAAASUVORK5CYII=")!
/// ImageMagick生成的独立1×1灰色JPEG，供image/jpeg正例；不把PNG字节贴JPEG标签来伪造文件通过。
private nonisolated let aiResultsSyntheticJPEG = Data(base64Encoded: "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAAA//EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AJ//Z")!

/// 实际可观察条件有界等待；轮询真实HTTP门/Store结果，不凭固定sleep假造请求已进入。
@MainActor private func aiResultsEventually(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while await !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(2))
    }
    try #require(await condition(), "The actual private GET did not reach its held boundary.")
}

/// 每例独占账号/端点与真实Store；所有正常/错误/取消出口均先关闭读取、释放HTTP门、等待任务后移除协议注册。
@MainActor private func withAIResultsFixture(kind: String = "codex", state: String = "ready", operation: @MainActor (AIResultsStoreFixture) async throws -> Void) async throws {
    let fixture = AIResultsStoreFixture(kind: kind, state: state)
    do { try await withTaskCancellationHandler { try await operation(fixture) } onCancel: { Task { @MainActor in await fixture.close() } } }
    catch { await fixture.close(); throw error }
    await fixture.close()
}

/// 受限合成HTTP服务拥有真实记录和等待门；任何未知host/path、非GET、正文或不同鉴权直接失败。
private actor AIResultsStoreServer {
    struct Reply: Sendable { let status: Int; let mime: String; let data: Data }
    let endpoint: URL
    let kind: String
    let state: String
    private var mode = "normal"
    private var requests: [(String, String, String?)] = []
    private var holdDetail = false
    private var holdFile = false
    private var held = false
    private var gate: CheckedContinuation<Void, Never>?
    /// endpoint固定本例invalid地址，kind/state只选择独立wire fixture，不替代生产解码/状态逻辑。
    init(endpoint: URL, kind: String, state: String) {
        self.endpoint = endpoint; self.kind = kind; self.state = state
    }

    /// mode只改变下一次实际HTTP反馈，不直接修改Store。
    func setMode(_ mode: String) {
        self.mode = mode
    }

    /// 接下来首个详情GET挂起，供测试在真实await期间切版本。
    func holdNextDetail() {
        holdDetail = true
    }

    /// 接下来首个文件GET挂起，供测试在真实await期间撤销所有权。
    func holdNextFile() {
        holdFile = true
    }

    /// 实际HTTP协程已经进入门才为true。
    func isHeld() -> Bool {
        held
    }

    /// 清门并释放真实请求，兼用于取消/失败清理。
    func release() {
        gate?.resume(); gate = nil; held = false
    }

    /// 返回实际请求数量，证明没有隐式轮询/写调用。
    func requestCount() -> Int {
        requests.count
    }

    /// 全部实际请求需GET、当前鉴权和固定相对前缀；URL不携带凭据。
    func onlySafeGETs() -> Bool {
        requests.allSatisfy { $0.0 == "GET" && $0.1.hasPrefix(endpoint.appendingPathComponent("fork/photo-edit-advice").path) && $0.2 == "Bearer synthetic-ai-results" }
    }

    /// 从真实URLRequest提取有限值；json与文件状态都经真实客户端，GET禁止正文/任意路径或query。
    func response(url: URL, method: String, auth: String?, hasBody: Bool) async throws -> Reply {
        requests.append((method, url.path, auth))
        guard method == "GET", auth == "Bearer synthetic-ai-results", !hasBody, url.query == nil, url.host == endpoint.host else { throw URLError(.unsupportedURL) }
        let root = endpoint.appendingPathComponent("fork/photo-edit-advice").path
        if url.path == root {
            if mode == "missing" {
                return json(404, "{}")
            }
            if mode == "denied" {
                return json(403, "{}")
            }
            if mode == "unavailable" {
                return json(503, "{}")
            }
            let projects: [[String: Any]] = mode == "empty" || mode == "disabled" ? [] : [["assetId": photoAIResultsFixtureAssetID.uuidString, "assetName": "synthetic.jpg", "updatedAt": "2026-01-01T00:00:00.000Z"]]
            return try object(["enabled": mode != "disabled", "analysisEnabled": false, "projects": projects])
        }
        let asset = root + "/assets/" + photoAIResultsFixtureAssetID.uuidString.lowercased()
        guard url.path.lowercased().hasPrefix(asset.lowercased()) else { throw URLError(.unsupportedURL) }
        if url.path.lowercased() == asset.lowercased() {
            let versions = try [photoAIResultsFixtureVersionID, aiResultsSecondVersion].map {
                try JSONSerialization.jsonObject(with: Data(photoAIResultsDetailJSON(versionID: $0, kind: kind, state: state, legacyRegions: true).utf8))
            }
            return try object(["assetId": photoAIResultsFixtureAssetID.uuidString, "assetName": "synthetic.jpg", "versions": versions])
        }
        let parts = url.path.split(separator: "/")
        if parts.last == "original" || parts.last == "preview" || parts.last == "annotation" || parts.last == "image" || parts.last == "report" {
            guard parts.count >= 5, parts[parts.count - 2] == "files", let id = UUID(uuidString: String(parts[parts.count - 3])),
                  [photoAIResultsFixtureVersionID, aiResultsSecondVersion].contains(id) else { throw URLError(.unsupportedURL) }
            if holdFile {
                holdFile = false; held = true; await withCheckedContinuation { gate = $0 }
            }
            if parts.last == "annotation", mode == "annotation-missing" {
                return json(404, "{}")
            }
            if parts.last == "report" {
                return Reply(status: 200, mime: "text/markdown; charset=utf-8", data: Data("# Synthetic report\n".utf8))
            }
            return Reply(status: 200, mime: parts.last == "annotation" ? "image/png" : "image/jpeg", data: parts.last == "annotation" ? aiResultsSyntheticPNG : aiResultsSyntheticJPEG)
        }
        guard parts.count >= 2, parts[parts.count - 2] == "versions", let id = parts.last.flatMap({ UUID(uuidString: String($0)) }),
              [photoAIResultsFixtureVersionID, aiResultsSecondVersion].contains(id) else { throw URLError(.unsupportedURL) }
        if holdDetail {
            holdDetail = false; held = true; await withCheckedContinuation { gate = $0 }
        }
        return try json(200, photoAIResultsDetailJSON(versionID: id, kind: kind, state: state, legacyRegions: true))
    }

    /// 合成JSON响应由独立wire对象编码，不调用产品DTO构造成功结果。
    private func object(_ value: [String: Any]) throws -> Reply {
        try Reply(status: 200, mime: "application/json", data: JSONSerialization.data(withJSONObject: value))
    }

    /// status/text为有限合成HTTP反馈，保留实际状态与MIME供客户端校验。
    private func json(_ status: Int, _ text: String) -> Reply {
        Reply(status: status, mime: "application/json", data: Data(text.utf8))
    }
}

/// 每例私有URLSession协议；锁只保护endpoint注册，生产请求/鉴权/解码/取消仍由真实Client执行。
private final nonisolated class AIResultsStoreURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var servers: [String: AIResultsStoreServer] = [:]
    private var work: Task<Void, Never>?
    /// 注册仅本例唯一host，不拦截其他测试或真实会话。
    static func install(_ server: AIResultsStoreServer, endpoint: URL) {
        lock.withLock { servers[endpoint.host!] = server }
    }

    /// 实际请求退役后移除此host。
    static func remove(_ endpoint: URL) {
        _ = lock.withLock { servers.removeValue(forKey: endpoint.host!) }
    }

    /// 私有会话不允许任何未知请求越过本协议走真实网络。
    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    /// 保留真实请求，不改path/header来伪造满足合同。
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    /// 将实际有限HTTP响应送给URLSession；取消后不投递迟到字节。
    override func startLoading() {
        guard let url = request.url, let server = Self.lock.withLock({ Self.servers[url.host ?? ""] }) else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return }
        let method = request.httpMethod ?? "", auth = request.value(forHTTPHeaderField: "Authorization"), hasBody = request.httpBody != nil || request.httpBodyStream != nil
        work = Task { [self] in
            do {
                let value = try await server.response(url: url, method: method, auth: auth, hasBody: hasBody)
                try Task.checkCancellation()
                guard let response = HTTPURLResponse(url: url, statusCode: value.status, httpVersion: nil, headerFields: ["Content-Type": value.mime]) else { throw URLError(.badServerResponse) }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: value.data); client?.urlProtocolDidFinishLoading(self)
            } catch {
                if !Task.isCancelled {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
        }
    }

    /// URLSession真实取消会撤销正在等待HTTP的协程，测试清理负责释放非合作门。
    override func stopLoading() {
        work?.cancel()
    }
}

/// 同时持有真实管理会话/Store及合成server；没有照片、SQLite或生产网络依赖。
@MainActor private final class AIResultsStoreFixture {
    let endpoint: URL
    let session: AccountSession
    let manager: LibraryManagementController
    let store = PhotoAIResultsStore()
    let server: AIResultsStoreServer
    private var tasks: [Task<Void, Never>] = []
    private var closed = false
    /// kind/state固定本例wire状态；endpoint+用户均唯一，避免并行测试串数据。
    init(kind: String, state: String) {
        endpoint = URL(string: "https://ai-results-\(UUID().uuidString.lowercased()).invalid/proxy/api")!
        session = AccountSession(apiURL: endpoint, accessToken: "synthetic-ai-results", userID: UUID().uuidString,
                                 userEmail: "synthetic@example.invalid", name: "Synthetic", isAdmin: false, serverVersion: AccountSession.fixture.serverVersion)
        server = AIResultsStoreServer(endpoint: endpoint, kind: kind, state: state)
        manager = LibraryManagementController(configurationFactory: {
            let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [AIResultsStoreURLProtocol.self]; return configuration
        })
        AIResultsStoreURLProtocol.install(server, endpoint: endpoint); manager.configure(session: session, endpoint: endpoint)
    }

    /// 独立旧任务仍需纳入清理，不靠Store的当前指针代表全部未退役任务。
    func track(_ task: Task<Void, Never>) {
        tasks.append(task)
    }

    /// 业务入口必须实际创建任务，nil记录失败，不能把门禁未执行当成功。
    func run(_ task: Task<Void, Never>?) async {
        guard let task else { Issue.record("Expected a real saved-results GET task."); return }
        track(task); await task.value
    }

    /// 幂等关闭用于正常/异常和外层测试取消，释放真实门后等待所有Store任务退役。
    func close() async {
        guard !closed else { return }; closed = true
        store.close(); for task in tasks {
            task.cancel()
        }
        await server.release()
        for task in tasks {
            await task.value
        }
        manager.configure(session: nil, endpoint: nil); AIResultsStoreURLProtocol.remove(endpoint)
    }
}
