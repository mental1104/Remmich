import Foundation
import Observation

/// 已入库AI结果的纯GET页面状态；账号/端点/页面及版本各有发布门，不触发分析、生成或任何写操作。
@MainActor @Observable final class PhotoAIResultsStore {
    /// enabled仅代表存储开关，analysisEnabled独立呈现；关闭/缺路由/失败不能混为空历史。
    enum Capability: Equatable { case checking, enabled, disabled, unsupported, failed }
    private(set) var capability = Capability.checking
    private(set) var analysisEnabled = false
    private(set) var projects: [PhotoAIResultsProjectSummary] = []
    private(set) var project: PhotoAIResultsProject?
    private(set) var detail: PhotoAIResultsDetail?
    private(set) var selectedVersionID: UUID?
    private(set) var files: [PhotoAIResultsFileKind: PhotoAIResultsFile] = [:]
    private(set) var fileErrors: [PhotoAIResultsFileKind: String] = [:]
    private(set) var loadingFiles: Set<PhotoAIResultsFileKind> = []
    private(set) var loading = false
    private(set) var loadingDetail = false
    private(set) var error: String?
    @ObservationIgnored private weak var manager: LibraryManagementController?
    @ObservationIgnored private var context: Context?
    @ObservationIgnored private var epoch = UUID()
    @ObservationIgnored private var versionEpoch = UUID()
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var detailRequest: Task<Void, Never>?
    @ObservationIgnored private var fileRequests: [PhotoAIResultsFileKind: Task<Void, Never>] = [:]

    /// 固定已验证会话、namespace、端点及可选照片；nil asset只读项目总览，不能访问任意文件路径。
    private nonisolated struct Context: Sendable {
        let page: UUID
        let owner: UUID
        let scope: MediaAccountScope
        let endpoint: URL
        let assetID: UUID?
    }

    /// assetID=nil为Library已有项目，其余为真实Viewer或项目选择；根能力GET成功后才读取历史，模型关闭不挡历史。
    @discardableResult func open(assetID: String? = nil, using manager: LibraryManagementController) -> Task<Void, Never>? {
        close()
        let id = assetID.flatMap(UUID.init(uuidString:))
        guard assetID == nil || id != nil, let scope = manager.backupScope, let endpoint = manager.client?.apiURL else {
            capability = .failed; error = "当前账号或照片不可用，请先连接服务器。"; return nil
        }
        let current = Context(page: epoch, owner: manager.generation, scope: scope, endpoint: endpoint, assetID: id)
        context = current; self.manager = manager; loading = true
        return readPage(current, using: manager)
    }

    /// 同页显式刷新退休旧请求但保留已确认报告/图像；只有fresh成功才替换，错误不能伪造空历史。
    @discardableResult func refresh() -> Task<Void, Never>? {
        guard let previous = context, let manager, isCurrent(previous), !loading else { return nil }
        epoch = UUID(); request?.cancel(); detailRequest?.cancel()
        versionEpoch = UUID()
        for task in fileRequests.values {
            task.cancel()
        }
        fileRequests = [:]; loadingFiles = []; loadingDetail = false
        let current = Context(page: epoch, owner: previous.owner, scope: previous.scope, endpoint: previous.endpoint, assetID: previous.assetID)
        context = current; error = nil; loading = true
        return readPage(current, using: manager)
    }

    /// 当前页的有限GET序列：能力/项目→可选资产历史→可选当前版本；不根据pending轮询或恢复分析任务。
    private func readPage(_ current: Context, using manager: LibraryManagementController) -> Task<Void, Never> {
        let selected = selectedVersionID
        let work = Task { [self] in
            defer {
                if isCurrent(current) {
                    loading = false; request = nil
                }
            }
            do {
                try validate(current)
                let client = try manager.photoAIResults()
                let overview = try await client.projects(); try validate(current)
                capability = overview.enabled ? .enabled : .disabled
                analysisEnabled = overview.analysisEnabled; projects = overview.projects
                guard overview.enabled else { projects = []; project = nil; retireVersion(); return }
                guard let id = current.assetID else { return }
                let result = try await client.versions(assetID: id); try validate(current)
                project = result
                if let selected, result.versions.contains(where: { $0.id == selected }) {
                    let fresh = try await client.version(assetID: id, versionID: selected); try validate(current)
                    detail = fresh; files = [:]; fileErrors = [:]
                } else if selected != nil {
                    retireVersion()
                }
            } catch {
                guard isCurrent(current), !Task.isCancelled, !(error is CancellationError) else { return }
                if capability == .checking {
                    capability = (error as? PhotoAIResultsError) == .unsupported ? .unsupported : .failed
                }
                self.error = error.localizedDescription
            }
        }
        request = work; return work
    }

    /// id必须是已读完整历史中的版本；切版先清图并取消旧detail/files，旧回包不得清新版本忙门或串图。
    @discardableResult func selectVersion(_ id: UUID) -> Task<Void, Never>? {
        guard let current = context, let assetID = current.assetID, let manager, !loading,
              project?.versions.contains(where: { $0.id == id }) == true else { return nil }
        retireVersion(); selectedVersionID = id; loadingDetail = true; error = nil
        let selected = versionEpoch
        let work = Task { [self] in
            defer {
                if isCurrent(current, version: selected) {
                    loadingDetail = false; detailRequest = nil
                }
            }
            do {
                try validate(current, version: selected)
                let result = try await manager.photoAIResults().version(assetID: assetID, versionID: id)
                try validate(current, version: selected)
                detail = result
            } catch {
                guard isCurrent(current, version: selected), !Task.isCancelled, !(error is CancellationError) else { return }
                self.error = error.localizedDescription
            }
        }
        detailRequest = work; return work
    }

    /// 反映现有files服务约束，不保证文件存在；旧codex标注缺失仍由GET404独立显示，绝不合成替代图。
    func canRead(_ kind: PhotoAIResultsFileKind) -> Bool {
        guard !loading, !loadingDetail, let version = detail?.version else { return false }
        if version.kind == .codex {
            return version.state == .ready
        }
        if kind == .annotation {
            return false
        }
        return (kind != .original && kind != .report) || version.state == .ready
    }

    /// 只读已选版本的有限file类型；保留报告，失败只标该文件，取消/换版/换号后的私有字节不可发布。
    @discardableResult func readFile(_ kind: PhotoAIResultsFileKind) -> Task<Void, Never>? {
        guard canRead(kind), let current = context, let assetID = current.assetID, let manager,
              let id = selectedVersionID, detail?.version.id == id, !loadingFiles.contains(kind), files[kind] == nil else { return nil }
        let selected = versionEpoch
        loadingFiles.insert(kind); fileErrors[kind] = nil
        let work = Task { [self] in
            defer {
                if isCurrent(current, version: selected) {
                    loadingFiles.remove(kind); fileRequests[kind] = nil
                }
            }
            do {
                try validate(current, version: selected)
                let result = try await manager.photoAIResults().file(assetID: assetID, versionID: id, kind: kind)
                try validate(current, version: selected)
                files[kind] = result
            } catch {
                guard isCurrent(current, version: selected), !Task.isCancelled, !(error is CancellationError) else { return }
                fileErrors[kind] = error.localizedDescription
            }
        }
        fileRequests[kind] = work; return work
    }

    /// 页面退出/后台/换号或端点退役取消GET并清内存私有报告/图片；不改变服务器已入库内容或后台任务。
    func close() {
        epoch = UUID(); request?.cancel(); request = nil; retireVersion()
        context = nil; manager = nil; projects = []; project = nil; analysisEnabled = false
        loading = false; error = nil; capability = .checking
    }

    /// 仅退休当前版本的读取和内存字节，允许同页面选择另一版本；旧defer受versionEpoch保护。
    private func retireVersion() {
        versionEpoch = UUID(); detailRequest?.cancel(); detailRequest = nil
        for task in fileRequests.values {
            task.cancel()
        }
        fileRequests = [:]; files = [:]; fileErrors = [:]; loadingFiles = []
        detail = nil; selectedVersionID = nil; loadingDetail = false
    }

    /// current/可选version是请求发起时的所有者；每次await前后检查，同一endpoint的账号换代也必须拒绝。
    private func validate(_ current: Context, version: UUID? = nil) throws {
        try Task.checkCancellation()
        guard isCurrent(current, version: version) else { throw CancellationError() }
    }

    /// 同步发布门不触发网络；版本nil只限制整页，非nil还要求当前版本请求代际未变。
    private func isCurrent(_ current: Context, version: UUID? = nil) -> Bool {
        guard let manager else { return false }
        return context?.page == current.page && epoch == current.page && manager.generation == current.owner
            && manager.backupScope == current.scope && manager.client?.apiURL == current.endpoint
            && (version == nil || versionEpoch == version)
    }
}
