import Foundation
import Synchronization
import Testing
import UIKit
@testable import Remmich

/// 真URLSession.AsyncBytes的边界回归；部分响应故意不发EOF，不能靠整包data(for:)后再检查大小通过。
@Suite("Saved AI result bounded bytes", .timeLimit(.minutes(1)))
@MainActor struct PhotoAIResultsStreamingTests {
    /// 未声明长度的JSON流在超过4MiB时必须立即退出并取消真实任务；fixture不会提供EOF来帮助读取结束。
    @Test(arguments: [false, true])
    func rejectsOversizedStreamBeforeEOF(_ declaredLength: Bool) async throws {
        let fixture = AIResultsStreamingFixture(mode: declaredLength ? .largeImageHeader : .largeJSON)
        defer { fixture.close() }
        let client = try fixture.manager.photoAIResults()
        await #expect(throws: PhotoAIResultsError.sizeLimitExceeded) {
            if declaredLength {
                _ = try await client.file(assetID: photoAIResultsFixtureAssetID, versionID: photoAIResultsFixtureVersionID, kind: .preview)
            } else {
                _ = try await client.projects()
            }
        }
        await fixture.probe.waitForStopped()
        let state = await fixture.probe.snapshot()
        #expect(state.stopped && !state.finished)
    }

    /// 在已返回headers但body仍未完成时取消，也必须取消真实transfer，而非仅抛弃页面发布权。
    @Test func cancelsTheRealBodyRead() async throws {
        let fixture = AIResultsStreamingFixture(mode: .unfinishedJSON)
        defer { fixture.close() }
        let client = try fixture.manager.photoAIResults()
        let task = Task { try await client.projects() }
        await fixture.probe.waitForStarted()
        task.cancel()
        switch await task.result {
        case .success: Issue.record("A cancelled body read returned a result.")
        case let .failure(error): #expect(error is CancellationError)
        }
        await fixture.probe.waitForStopped()
        let state = await fixture.probe.snapshot()
        #expect(state.stopped && !state.finished)
    }

    /// 合成PNG完整字节保持可解码；客户端不从报告地址加载图片，使用固定version文件路径与当前Bearer。
    @Test func receivesActualSyntheticPNG() async throws {
        let fixture = AIResultsStreamingFixture(mode: .png)
        defer { fixture.close() }
        let file = try await fixture.manager.photoAIResults().file(assetID: photoAIResultsFixtureAssetID, versionID: photoAIResultsFixtureVersionID, kind: .annotation)
        #expect(file.mimeType == "image/png" && file.data == aiResultsSyntheticPNG)
        let image = try #require(UIImage(data: file.data))
        #expect(image.size.width == 1 && image.size.height == 1)
    }

    /// text/markdown也必须是合法UTF8，不能让非法字节被替换解码后伪装成已保存报告。
    @Test func rejectsInvalidMarkdownBytes() async throws {
        let fixture = AIResultsStreamingFixture(mode: .invalidMarkdown)
        defer { fixture.close() }
        await #expect(throws: PhotoAIResultsError.invalidResponse) {
            try await fixture.manager.photoAIResults().file(assetID: photoAIResultsFixtureAssetID, versionID: photoAIResultsFixtureVersionID, kind: .report)
        }
    }
}

/// 只读测试响应的五种有限形状；没有任意URL、生产文件或模型输入。
private nonisolated enum AIResultsStreamingMode: Sendable { case largeJSON, largeImageHeader, unfinishedJSON, png, invalidMarkdown }

/// 观测真实协议开始/停止/EOF；等待由URLProtocol事件推进，close也释放未到门观察者。
private actor AIResultsStreamProbe {
    private var started = false
    private var stopped = false
    private var finished = false
    private var startObserver: CheckedContinuation<Void, Never>?
    private var stopObserver: CheckedContinuation<Void, Never>?

    /// 实际headers/body已由协议交付后记录开始，并唤醒取消场景。
    func didStart(finished: Bool) {
        started = true; self.finished = finished; startObserver?.resume(); startObserver = nil
    }

    /// URLSession确实调用stopLoading或最终清理后唤醒停止观察者。
    func didStop() {
        stopped = true; stopObserver?.resume(); stopObserver = nil; startObserver?.resume(); startObserver = nil
    }

    /// 等待真实协议开始；提前清理也不留下无法到达的continuation。
    func waitForStarted() async {
        if !started, !stopped {
            await withCheckedContinuation { startObserver = $0 }
        }
    }

    /// 等待真实transfer取消；有界测试上限防止产品退化为等EOF时无期限挂住。
    func waitForStopped() async {
        if !stopped {
            await withCheckedContinuation { stopObserver = $0 }
        }
    }

    /// 只返回值快照，不向测试开放可改业务状态。
    func snapshot() -> (started: Bool, stopped: Bool, finished: Bool) {
        (started, stopped, finished)
    }
}

/// 每例独立host与管理器；复用生产NoRedirect/鉴权/会话关闭，不全局注册URLProtocol。
@MainActor private struct AIResultsStreamingFixture {
    let endpoint: URL
    let manager: LibraryManagementController
    let probe: AIResultsStreamProbe

    /// mode指定固定字节场景；manager仍构造真实LibraryMutationClient，再由其factory共享私有会话。
    init(mode: AIResultsStreamingMode) {
        endpoint = URL(string: "https://ai-stream-\(UUID().uuidString.lowercased()).invalid/proxy/api")!
        probe = AIResultsStreamProbe()
        AIResultsStreamingProtocol.install(endpoint: endpoint, mode: mode, probe: probe)
        manager = LibraryManagementController(configurationFactory: {
            let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [AIResultsStreamingProtocol.self]; return configuration
        })
        manager.configure(session: checksumLookupSession(endpoint: endpoint), endpoint: endpoint)
    }

    /// 只退休当前会话与私有host，释放观察者；不触碰其他测试或真实网络会话。
    func close() {
        manager.configure(session: nil, endpoint: nil)
        AIResultsStreamingProtocol.remove(endpoint: endpoint)
        Task { await probe.didStop() }
    }
}

/// 只响应本测试有限路径；开始后有些场景不发EOF，停止必须来自生产transfer取消。
private final nonisolated class AIResultsStreamingProtocol: URLProtocol, @unchecked Sendable {
    /// 每个随机host的不可变剧本配置。
    private struct Entry: Sendable { let endpoint: URL; let mode: AIResultsStreamingMode; let probe: AIResultsStreamProbe }
    private static let entries = Mutex<[String: Entry]>([:])
    private let activeProbe = Mutex<AIResultsStreamProbe?>(nil)

    /// endpoint仅为本例随机.invalid代理根，mode/probe绑定响应形状与真实生命周期观测。
    static func install(endpoint: URL, mode: AIResultsStreamingMode, probe: AIResultsStreamProbe) {
        entries.withLock { $0[endpoint.host!] = .init(endpoint: endpoint, mode: mode, probe: probe) }
    }

    /// 仅移除本例配置，不改变其他并行用例。
    static func remove(endpoint: URL) {
        _ = entries.withLock { $0.removeValue(forKey: endpoint.host!) }
    }

    /// 所有请求都先被接管，未知host不可回落实际网络。
    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    /// 不修正生产请求的路径、header或方法。
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    /// 校验真实请求后交付固定headers/字节；EOF仅合法完成场景发送，不伪造取消响应。
    override func startLoading() {
        guard let entry = Self.entries.withLock({ $0[request.url?.host ?? ""] }) else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
        activeProbe.withLock { $0 = entry.probe }
        let path: String
        let headers: [String: String]
        let bytes: Data
        let finishes: Bool
        let version = "fork/photo-edit-advice/assets/\(photoAIResultsFixtureAssetID.uuidString.lowercased())/versions/\(photoAIResultsFixtureVersionID.uuidString.lowercased())/files/"
        switch entry.mode {
        case .largeJSON:
            path = "fork/photo-edit-advice"; headers = ["Content-Type": "application/json"]; bytes = Data(repeating: 32, count: 4 * 1024 * 1024 + 1); finishes = false
        case .largeImageHeader:
            path = version + "preview"; headers = ["Content-Type": "image/jpeg", "Content-Length": "34603008"]; bytes = Data(); finishes = false
        case .unfinishedJSON:
            path = "fork/photo-edit-advice"; headers = ["Content-Type": "application/json"]; bytes = Data("{".utf8); finishes = false
        case .png:
            path = version + "annotation"; headers = ["Content-Type": "image/png"]; bytes = aiResultsSyntheticPNG; finishes = true
        case .invalidMarkdown:
            path = version + "report"; headers = ["Content-Type": "text/markdown; charset=utf-8"]; bytes = Data([0xFF]); finishes = true
        }
        guard request.httpMethod == "GET", request.url == entry.endpoint.appending(path: path), request.httpBody == nil,
              request.value(forHTTPHeaderField: "Authorization") == "Bearer checksum-owner", request.value(forHTTPHeaderField: "Cookie") == nil,
              request.value(forHTTPHeaderField: "Cache-Control") == "no-store", request.cachePolicy == .reloadIgnoringLocalCacheData,
              let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !bytes.isEmpty {
            client?.urlProtocol(self, didLoad: bytes)
        }
        if finishes {
            client?.urlProtocolDidFinishLoading(self)
        }
        Task { await entry.probe.didStart(finished: finishes) }
    }

    /// 只有真实URLSession取消才进入；记录实际停止，便于区分读到上限与等完整body结束。
    override func stopLoading() {
        if let probe = activeProbe.withLock({ $0 }) {
            Task { await probe.didStop() }
        }
    }
}

/// 独立1×1合成PNG；不使用私人媒体，也不假造PHLivePhoto等系统对象。
private nonisolated let aiResultsSyntheticPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=")!
