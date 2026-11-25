import Foundation
import Observation

/// 照片聊天页的账号/端点/页面所有者；正文只来自服务，关闭只撤观察，不代用户Stop或重放POST。
@MainActor @Observable final class PhotoCopilotStore {
    /// 能力开关不是模型readiness；失败与关闭/缺失保留不同状态，不能当空历史。
    enum Availability: Equatable { case checking, enabled, disabled, unsupported, failed }
    /// connected只由真实SSE响应头确认；断流保留最后快照而不推导终态。
    enum Connection: Equatable { case disconnected, connecting, connected }

    private(set) var availability = Availability.checking
    private(set) var connection = Connection.disconnected
    private(set) var history: [PhotoCopilotSessionSummary] = []
    private(set) var historyLoaded = false
    private(set) var snapshot: PhotoCopilotSnapshot?
    private(set) var loading = false
    private(set) var submitting = false
    private(set) var needsRecovery = false
    private(set) var creationUnconfirmed = false
    private(set) var error: String?
    private(set) var notice: String?
    var draft = ""
    var disclosureAccepted = false
    @ObservationIgnored private weak var manager: LibraryManagementController?
    @ObservationIgnored private var context: Context?
    @ObservationIgnored private var selection: UUID?
    @ObservationIgnored private var rememberedKey: String?
    @ObservationIgnored private var page = UUID()
    @ObservationIgnored private var subscription = UUID()
    @ObservationIgnored private var streamSerial = 0
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var stream: Task<Void, Never>?

    /// 固定当前认证manager代际、namespace、端点与照片；相同asset不能绕过换号/换路由门。
    private nonisolated struct Context: Sendable {
        let assetID: UUID
        let scope: MediaAccountScope
        let owner: UUID
        let endpoint: URL
        let page: UUID

        /// 只用于本Viewer内存选择/草稿隔离，不持久化照片上下文或对话正文。
        var key: String {
            "\(scope.cacheNamespace)|\(endpoint.absoluteString)|\(assetID.uuidString)"
        }
    }

    /// trim后的字符数沿服务端16000上限；没有已连观察/披露/明确恢复时不能发送。
    var canSend: Bool {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return availability == .enabled && connection == .connected && snapshot != nil && snapshot?.busy == false
            && !loading && !submitting && !needsRecovery && disclosureAccepted && !text.isEmpty
            && text.utf16.count <= 16000 && !text.contains("\0") && manager?.busy == false
    }

    /// 新建是显式新意图；未知创建必须先核历史并明确选择，不能把重开页面当重POST授权。
    var canCreate: Bool {
        availability == .enabled && historyLoaded && !loading && !submitting && snapshot?.busy != true && !needsRecovery
            && !creationUnconfirmed && manager?.busy == false
    }

    /// Stop只基于实际busy快照，不把本地取消或201视为已停止；正在受理另一POST时先保留串行写边界。
    var canStop: Bool {
        snapshot?.busy == true && !submitting && !loading && manager?.busy == false
    }

    /// controller/assetID来自当前Viewer；只在打开sheet时探测，已记选择仅在同账号/端点/照片历史仍存在时恢复。
    @discardableResult func open(assetID: String, using controller: LibraryManagementController) -> Task<Void, Never>? {
        close()
        guard let id = UUID(uuidString: assetID), let scope = controller.backupScope, let endpoint = controller.client?.apiURL else {
            availability = .failed; error = "请先连接当前照片的服务器。"; return nil
        }
        let current = Context(assetID: id, scope: scope, owner: controller.generation, endpoint: endpoint, page: page)
        if rememberedKey != current.key {
            draft = ""; selection = nil; disclosureAccepted = false; needsRecovery = false; creationUnconfirmed = false
        }
        rememberedKey = current.key; context = current; manager = controller
        snapshot = nil; history = []; historyLoaded = false; availability = .checking; error = nil; notice = nil; loading = true
        return launch(current) { [self] in
            let client = try controller.photoCopilot()
            let enabled = try await client.status(); try validate(current)
            availability = enabled ? .enabled : .disabled
            guard enabled else { notice = "服务器关闭了 Photo Copilot。"; return }
            let fresh = try await client.history(assetID: current.assetID); try validate(current)
            history = fresh; historyLoaded = true
            if let selection, history.contains(where: { $0.id == selection }) {
                try await restore(selection, current: current, controller: controller)
            } else {
                notice = "请选择已有会话，或明确新建；启用开关不代表模型已就绪。"
            }
        }
    }

    /// 页面关闭/换图/后台/账号路由退役只断开本页HTTP和SSE；保留同key草稿及选择，不发Stop。
    func close() {
        page = UUID(); subscription = UUID(); request?.cancel(); stream?.cancel(); request = nil; stream = nil
        context = nil; manager = nil; loading = false; submitting = false; connection = .disconnected
    }

    /// 已知会话显式恢复和unknown消息核查共用一次POST(sessionId)，不创建新会话或重发问题。
    @discardableResult func select(_ id: UUID) -> Task<Void, Never>? {
        guard let current = context, let manager, !loading, !submitting, history.contains(where: { $0.id == id }), !manager.busy else { return nil }
        retireStream(); loading = true; error = nil
        return launch(current) { [self] in try await restore(id, current: current, controller: manager) }
    }

    /// 用户显式请求新会话；POST一经发出，失败/取消都必须核真实历史，不能重放或按同名自动认领。
    @discardableResult func create() -> Task<Void, Never>? {
        guard canCreate, let current = context, let manager else { return nil }
        retireStream(); loading = true; submitting = true; error = nil
        return launch(current) { [self] in
            creationUnconfirmed = true
            let value = try await manager.perform(publishChange: false) { try await $0.photoCopilot().open(assetID: current.assetID) }
            try validate(current)
            creationUnconfirmed = false; needsRecovery = false; selection = value.id; snapshot = value
            notice = "会话已建立；发送前请阅读并同意下方模型信息披露。"
            observe(value.id, current: current)
            let fresh = try await manager.photoCopilot().history(assetID: current.assetID); try validate(current)
            history = fresh; historyLoaded = true
        }
    }

    /// 消息只发送一次；较新的SSE快照优先，成功回执只能清理仍相同的已受理草稿，不覆盖新输入。
    @discardableResult func send() -> Task<Void, Never>? {
        guard canSend, let current = context, let manager, let session = snapshot?.id else { return nil }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines), submittedDraft = draft, serial = streamSerial, observing = subscription
        submitting = true; error = nil; notice = nil
        return launch(current) { [self] in
            // 先锁住不明结果；即使POST被取消/响应丢失，close/reopen也不能偷偷重发同一问题。
            needsRecovery = true
            let value = try await manager.perform(publishChange: false) { try await $0.photoCopilot().send(assetID: current.assetID, sessionID: session, message: text) }
            try validate(current)
            guard selection == session, subscription == observing else { throw CancellationError() }
            if streamSerial == serial {
                snapshot = value
            }
            if draft == submittedDraft {
                draft = ""
            }
            needsRecovery = connection != .connected; notice = "消息已受理；结果以当前完整流式快照为准。"
        }
    }

    /// Stop是明确服务端动作；保留stopping/busy直到真实快照终态，不把连接断开当作已停止。
    @discardableResult func stop() -> Task<Void, Never>? {
        guard canStop, let current = context, let manager, let session = snapshot?.id else { return nil }
        let serial = streamSerial, observing = subscription
        submitting = true; error = nil; notice = "正在请求停止；尚未确认模型终态。"
        return launch(current) { [self] in
            needsRecovery = true
            let value = try await manager.perform(publishChange: false) { try await $0.photoCopilot().stop(assetID: current.assetID, sessionID: session) }
            try validate(current)
            guard selection == session, subscription == observing else { throw CancellationError() }
            if streamSerial == serial {
                snapshot = value
            }
            needsRecovery = connection != .connected; notice = "停止请求已返回；仍以busy和服务端状态为准。"
        }
    }

    /// 新建未知只读history；已知session只恢复/重订阅。草稿不按相同正文猜匹配，也不自动清空或重发。
    @discardableResult func recover() -> Task<Void, Never>? {
        guard let current = context, let manager, !loading, !submitting, !manager.busy else { return nil }
        retireStream(); loading = true; error = nil
        return launch(current) { [self] in
            let client = try manager.photoCopilot()
            let fresh = try await client.history(assetID: current.assetID); try validate(current)
            history = fresh; historyLoaded = true
            if !creationUnconfirmed, let selection, fresh.contains(where: { $0.id == selection }) {
                try await restore(selection, current: current, controller: manager)
            } else {
                notice = creationUnconfirmed ? "上次新建结果未确认。请从真实历史明确选择，不会再次创建。" : "请从当前历史选择会话。"
            }
        }
    }

    /// 唯一已知会话恢复点；服务端允许POST恢复且无模型重发，成功后重建新的有序观察代际。
    private func restore(_ id: UUID, current: Context, controller: LibraryManagementController) async throws {
        let value = try await controller.perform(publishChange: false) { try await $0.photoCopilot().open(assetID: current.assetID, sessionID: id) }
        try validate(current)
        selection = id; snapshot = value; needsRecovery = false; creationUnconfirmed = false
        notice = "已恢复服务端历史；原会话上下文可能是先前快照，不宣称已包含最近编辑。"
        observe(id, current: current)
    }

    /// session/current固定订阅所有权；每个事件是完整替换，心跳不改正文，坏流/EOF保留快照并等待显式恢复。
    private func observe(_ session: UUID, current: Context) {
        guard let manager else { return }
        retireStream(); let observing = subscription
        connection = .connecting
        stream = Task { [self] in
            do {
                let events = try await manager.photoCopilot().events(assetID: current.assetID, sessionID: session)
                try validate(current)
                for try await event in events {
                    try validate(current)
                    guard subscription == observing, selection == session else { throw CancellationError() }
                    switch event {
                    case .connected: connection = .connected
                    case .heartbeat: break
                    case let .snapshot(value): snapshot = value; streamSerial += 1
                    }
                }
                try validate(current)
                guard subscription == observing else { return }
                connection = .disconnected; needsRecovery = true; notice = "观察连接已结束。保留最后快照，需恢复会话；不推断已停止。"
            } catch {
                guard isCurrent(current), subscription == observing, !(error is CancellationError), !Task.isCancelled else { return }
                connection = .disconnected; needsRecovery = true; self.error = "观察连接中断，请恢复会话核查；最后快照仍保留。"
            }
        }
    }

    /// 仅取消本页流；订阅token退休后旧帧与迟到HTTP回执均不可再发布，未改变服务器模型任务。
    private func retireStream() {
        subscription = UUID(); stream?.cancel(); stream = nil; connection = .disconnected
    }

    /// action是真实有限HTTP序列；任务仅在同page/context下清忙门，不能由旧defer清掉新页面。
    private func launch(_ current: Context, action: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        let work = Task { [self] in
            defer {
                if isCurrent(current) {
                    loading = false; submitting = false; request = nil
                }
            }
            do { try validate(current); try await action(); try validate(current) }
            catch {
                guard isCurrent(current), !(error is CancellationError), !Task.isCancelled else { return }
                if availability == .checking {
                    availability = error as? PhotoCopilotError == .unsupported ? .unsupported : .failed
                }
                self.error = error.localizedDescription
                if creationUnconfirmed || needsRecovery {
                    notice = "操作结果未确认。保留草稿，先恢复或核查历史，不自动重复提交。"
                }
            }
        }
        request = work; return work
    }

    /// current必须仍绑定同账号/端点/manager/page；普通取消不能转换为界面失败或新请求。
    private func validate(_ current: Context) throws {
        try Task.checkCancellation()
        guard isCurrent(current) else { throw CancellationError() }
    }

    /// 同步发布门只比较捕获身份，不做网络或模型探测；所有await后的结果也必须通过它。
    private func isCurrent(_ current: Context) -> Bool {
        guard let manager else { return false }
        return context?.page == current.page && page == current.page && manager.generation == current.owner
            && manager.backupScope == current.scope && manager.client?.apiURL == current.endpoint
    }
}
