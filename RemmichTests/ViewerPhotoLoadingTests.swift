import Combine
import Nuke
import SwiftUI
import Testing
import UIKit
@testable import Remmich

@Suite("Viewer photo loading", .serialized)
@MainActor
struct ViewerPhotoLoadingTests {
    /// selected覆盖当前页和相邻预载页；普通查看只读取明确edited=true的预览，不能隐式拉原片。
    @Test(arguments: [true, false])
    func ordinaryViewingRequestsPreviewOnly(selected: Bool) async throws {
        let fixture = try await makeFixture(selected: selected)
        defer { fixture.close() }
        try await waitUntil { fixture.state.metadata.last?.source == .preview }
        #expect(fixture.loader.urls.map(\.query) == ["size=preview&edited=true"])
        #expect(fixture.loader.urls.allSatisfy { $0.lastPathComponent == "thumbnail" })
    }

    /// 原片由显式requestID触发，后续页面任务重启不会重新降级或改变原片查询语义。
    @Test func originalRequiresExplicitRequestAndSurvivesTaskRestart() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        try await waitUntil { fixture.state.metadata.last?.source == .preview }
        fixture.state.requestID = 1
        try await waitUntil { fixture.state.metadata.last?.source == .original }
        #expect(fixture.loader.urls.map(\.lastPathComponent) == ["thumbnail", "original"])
        // 原图仍需显式操作，且不继承展示预览的edited查询。
        #expect(fixture.loader.urls.last?.query == nil)
        #expect(fixture.state.metadata.last?.pixelSize == .init(width: 64, height: 48))

        let previousCount = fixture.state.metadata.count
        fixture.state.selected = false
        try await waitUntil { fixture.state.metadata.count > previousCount }
        #expect(fixture.state.metadata.last?.source == .original)
        #expect(fixture.loader.urls.count == 2)
    }

    /// The real View keeps its pending preview when the independent original request starts.
    @Test(arguments: [false, true])
    func originalUpgradeDoesNotCancelPreviewOrAllowALatePreviewDowngrade(_ originalFirst: Bool) async throws {
        let gate = PhotoDeliveryGate()
        let fixture = try await makeFixture(gate: gate)
        defer { fixture.close() }
        try await waitUntil { fixture.loader.urls.count == 1 }
        fixture.state.requestID = 1
        try await waitUntil { fixture.loader.urls.contains { $0.lastPathComponent == "original" } }
        #expect(fixture.loader.cancelledPaths.isEmpty)
        #expect(fixture.loader.urls.filter { $0.lastPathComponent == "thumbnail" }.count == 1)
        if originalFirst {
            await gate.release("original")
            try await waitUntil { fixture.state.metadata.last?.source == .original }
            await gate.release("thumbnail")
            try await waitUntil { fixture.loader.completedCount == 2 }
            let previewRequest = try #require(fixture.media.imageRequest(for: MediaLibraryController.viewerPreviewDescriptor(
                for: fixture.asset, targetPixels: .init(width: 20, height: 20)
            )))
            try await waitUntil { fixture.media.pipeline?.cache.cachedImage(for: previewRequest, caches: [.memory]) != nil }
            await Task.yield()
            #expect(fixture.state.metadata.last?.source == .original)
        } else {
            await gate.release("thumbnail")
            try await waitUntil { fixture.state.metadata.last?.source == .preview }
            #expect(fixture.loader.completedCount == 1)
            await gate.release("original")
            try await waitUntil { fixture.state.metadata.last?.source == .original }
        }
    }

    /// 展示预览失败仍保留已有缩略图；edited查询变化不能绕过失败fixture或引入自动原片回退。
    @Test func unavailablePreviewKeepsTheThumbnailWithoutFetchingOriginal() async throws {
        let fixture = try await makeFixture(failsPreview: true)
        defer { fixture.close() }
        try await waitUntil { fixture.loader.completedCount == 1 }
        #expect(fixture.loader.urls.map(\.query) == ["size=preview&edited=true"])
        #expect(fixture.state.metadata.last?.source == .thumbnail)
        func containsThumbnail(_ view: UIView) -> Bool {
            (view as? UIImageView)?.image === fixture.thumbnail || view.subviews.contains(where: containsThumbnail)
        }
        #expect(try containsThumbnail(#require(fixture.window.rootViewController?.view)))
    }

    /// 实际产品View收到同秒的新summary时必须重新请求预览，不因loadedTargetPixels相同继续使用旧图。
    @Test func sameSecondServerRevisionReloadsTheActualPreviewView() async throws {
        let fixture = try await makeFixture(revision: Date(timeIntervalSince1970: 100.1))
        defer { fixture.close() }
        try await waitUntil { fixture.state.metadata.last?.source == .preview }
        let initial = fixture.asset
        let bytes = Data(#"{"id":"\#(initial.id)","ownerId":"\#(initial.ownerID)","type":"IMAGE","updatedAt":"1970-01-01T00:01:40.200Z","width":24,"height":18,"thumbhash":null,"isFavorite":false,"visibility":"timeline","isTrashed":false}"#.utf8)
        let fresh = try JSONDecoder().decode(AssetViewerFreshAsset.self, from: bytes)
        fixture.state.revisedAsset = try fresh.replacing(initial)
        try await waitUntil { fixture.loader.urls.count == 2 && fixture.loader.completedCount == 2 }
        #expect(fixture.loader.urls.allSatisfy { $0.lastPathComponent == "thumbnail" && $0.query == "size=preview&edited=true" })
        #expect(fixture.state.metadata.last?.source == .preview)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 150 {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition(), "Viewer did not reach the expected loading state")
    }

    /// selected控制预载角色，failsPreview模拟失败，revision固定源版本；返回真实UIKit宿主及局部媒体loader。
    private func makeFixture(selected: Bool = true, failsPreview: Bool = false, revision: Date = .distantPast,
                             gate: PhotoDeliveryGate? = nil) async throws -> PhotoFixture
    {
        try await waitUntil { UIApplication.shared.connectedScenes.contains { $0 is UIWindowScene } }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        func image(width: CGFloat, height: CGFloat) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image {
                UIColor.red.setFill()
                $0.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
        let thumbnail = image(width: 8, height: 6)
        let loader = try PhotoDataLoader(preview: #require(image(width: 24, height: 18).pngData()),
                                         original: #require(image(width: 64, height: 48).pngData()),
                                         failsPreview: failsPreview, gate: gate)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Remmich-viewer-loading-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let exportStore = SQLiteLibraryIndexStore(databaseURL: root.appendingPathComponent("index/catalog.sqlite"))
        let transfers = LibraryTransferQueue(rootURL: root.appendingPathComponent("transfers"), nativeTasksProvider: { [] },
                                             sessionIdentifier: "io.github.espeonblue.viewer-loading-\(UUID().uuidString)")
        let exports = MediaExportController(store: exportStore, transfers: transfers)
        // This fixture covers the remote viewer with synthetic bytes; Photos routing has
        // its own strict, isolated suite and must not consult the device's real library here.
        let media = MediaLibraryController(imageDataLoader: loader, exports: exports, localMediaMatches: LocalMediaMatchController(observeChanges: false))
        let session = AccountSession(apiURL: URL(string: "https://viewer.invalid/api")!, accessToken: "test",
                                     userID: UUID().uuidString, userEmail: "test@example.com", name: "Test",
                                     isAdmin: false, serverVersion: AccountSession.fixture.serverVersion)
        media.configure(session: session, activeEndpoint: session.apiURL)
        let asset = TimelineAssetSummary(id: UUID().uuidString, ownerID: session.userID,
                                         capturedAt: .distantPast, uploadedAt: .distantPast, localOffsetHours: 0,
                                         mediaKind: .image, durationMilliseconds: nil, aspectRatio: 4.0 / 3,
                                         isFavorite: false, visibility: .timeline, livePhotoVideoID: nil, stack: nil,
                                         projectionType: nil, thumbhash: nil, thumbnailRevision: revision)
        let state = PhotoLoadingState(selected: selected)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        window.rootViewController = UIHostingController(rootView: PhotoLoadingView(
            asset: asset, media: media, thumbnail: thumbnail, state: state
        ))
        window.isHidden = false
        window.rootViewController?.view.layoutIfNeeded()
        return PhotoFixture(window: window, media: media, loader: loader, state: state, thumbnail: thumbnail, asset: asset)
    }
}

@MainActor
private struct PhotoFixture {
    let window: UIWindow
    let media: MediaLibraryController
    let loader: PhotoDataLoader
    let state: PhotoLoadingState
    let thumbnail: UIImage
    let asset: TimelineAssetSummary

    func close() {
        window.isHidden = true
        window.rootViewController = nil
        media.clearAll()
        loader.releasePending()
        // Export teardown can still retain its SQLite actor; leave the isolated temporary
        // directory for test-host/system cleanup instead of unlinking an open database.
    }
}

@MainActor
private final class PhotoLoadingState: ObservableObject {
    @Published var selected: Bool
    @Published var requestID: Int?
    @Published var revisedAsset: TimelineAssetSummary?
    var metadata: [AssetViewerRenderedImageMetadata] = []

    init(selected: Bool) {
        self.selected = selected
    }
}

private struct PhotoLoadingView: View {
    let asset: TimelineAssetSummary
    let media: MediaLibraryController
    let thumbnail: UIImage
    @ObservedObject var state: PhotoLoadingState

    var body: some View {
        ZoomableStillImageView(
            asset: state.revisedAsset ?? asset, media: media, isSelected: state.selected, sourceImage: thumbnail,
            targetPixels: .init(width: 20, height: 20), fitRect: CGRect(x: 0, y: 0, width: 200, height: 150),
            animatesFitChanges: false, showsBackground: false, reportsRenderedImageMetadata: true,
            fullResolutionRequestID: state.requestID, renderedImageMetadataChanged: { state.metadata.append($0) },
            fullResolutionLoadFailed: { _ in }, zoomChanged: { _ in }, livePhotoPressChanged: { _ in }, toggleChrome: {}
        )
    }
}

private final class PhotoDataLoader: DataLoading, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URL] = []
    private var completed = 0
    private let preview: Data
    private let original: Data
    private let failsPreview: Bool
    private let gate: PhotoDeliveryGate?
    private var cancelled: [String] = []

    init(preview: Data, original: Data, failsPreview: Bool, gate: PhotoDeliveryGate? = nil) {
        self.preview = preview
        self.original = original
        self.failsPreview = failsPreview
        self.gate = gate
    }

    var cancelledPaths: [String] {
        lock.withLock { cancelled }
    }

    func releasePending() {
        guard let gate else { return }
        Task { await gate.releaseAll() }
    }

    var urls: [URL] {
        lock.withLock { requests }
    }

    var completedCount: Int {
        lock.withLock { completed }
    }

    /// request为真实查看器读取；按size查询模拟预览失败，其余返回合成字节，不执行HTTP。
    func loadData(with request: URLRequest,
                  didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
                  completion: @escaping @Sendable (Error?) -> Void) -> any Nuke.Cancellable
    {
        let url = request.url!
        lock.withLock { requests.append(url) }
        let work = Task {
            await Task.yield()
            if let gate {
                await gate.wait(url.lastPathComponent)
            }
            guard !Task.isCancelled else { return }
            if failsPreview, URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(.init(name: "size", value: "preview")) == true {
                completion(URLError(.notConnectedToInternet))
            } else {
                let data = url.lastPathComponent == "original" ? original : preview
                didReceiveData(data, URLResponse(url: url, mimeType: "image/png",
                                                 expectedContentLength: data.count, textEncodingName: nil))
                completion(nil)
            }
            lock.withLock { completed += 1 }
        }
        return PhotoLoadCancellation(task: work, onCancel: { [self] in lock.withLock { cancelled.append(url.lastPathComponent) } })
    }
}

private final class PhotoLoadCancellation: Nuke.Cancellable, @unchecked Sendable {
    let task: Task<Void, Never>
    let onCancel: @Sendable () -> Void
    init(task: Task<Void, Never>, onCancel: @escaping @Sendable () -> Void) {
        self.task = task
        self.onCancel = onCancel
    }

    func cancel() {
        onCancel()
        task.cancel()
    }
}

private actor PhotoDeliveryGate {
    private var opened = Set<String>()
    private var allOpen = false
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    func wait(_ path: String) async {
        guard !allOpen, !opened.contains(path) else { return }
        await withCheckedContinuation { waiting[path, default: []].append($0) }
    }

    func release(_ path: String) {
        opened.insert(path)
        for continuation in waiting.removeValue(forKey: path) ?? [] {
            continuation.resume()
        }
    }

    func releaseAll() {
        allOpen = true
        let pending = waiting.values.flatMap(\.self)
        waiting.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}
