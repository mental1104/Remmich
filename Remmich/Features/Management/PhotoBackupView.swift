import SwiftUI
import UniformTypeIdentifiers

struct PhotoBackupView: View {
    let controller: LibraryManagementController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var backup: PhotoBackupController
    @State private var albumSync: PhotoBackupAlbumSyncController
    @State private var albumAutomation: PhotoBackupAlbumAutomation
    @State private var loadingQueue = false
    @State private var pageTask: Task<Void, Never>?
    @State private var starting = false
    @State private var pauseTask: Task<Void, Never>?
    @State private var importingHistory = false
    @State private var retryID: UUID?
    @State private var confirmationOwner: UUID?

    init(controller: LibraryManagementController, backup: PhotoBackupController, albumSync: PhotoBackupAlbumSyncController, albumAutomation: PhotoBackupAlbumAutomation) {
        self.controller = controller
        _backup = State(initialValue: backup)
        _albumSync = State(initialValue: albumSync)
        _albumAutomation = State(initialValue: albumAutomation)
    }

    private var accountLoaded: Bool {
        backup.hasCurrentAccount(using: controller)
    }

    private var visibleJobs: [PhotoBackupJob] {
        accountLoaded ? backup.jobs : []
    }

    private var working: Bool {
        (accountLoaded && backup.running) || starting
    }

    private var blocked: Bool {
        loadingQueue || starting || backup.running || backup.configuringAutomatic || controller.busy
    }

    private var issueCount: Int {
        guard accountLoaded else { return 0 }
        return backup.unattemptedSummary.failed + backup.unattemptedSummary.attemptedOrUnconfirmed
    }

    private var title: String {
        if loadingQueue {
            return "正在读取备份"
        }
        if controller.client == nil {
            return "连接服务器后开始"
        }
        if !accountLoaded {
            return "备份记录尚未读取"
        }
        if accountLoaded, backup.checkingHistory {
            return "正在核查已有备份"
        }
        if working {
            return backup.total == 0 ? "正在检查相簿" : "正在备份"
        }
        if backup.selected.isEmpty {
            return "选择要备份的相簿"
        }
        if backup.requiresSelectionScan {
            return "准备好备份"
        }
        if visibleJobs.contains(where: { $0.stage == .paused }) {
            return "备份已暂停"
        }
        if issueCount > 0 {
            return "部分项目需要查看"
        }
        if !visibleJobs.isEmpty, visibleJobs.allSatisfy({ $0.stage == .completed || $0.stage == .existing }) {
            return "备份已就绪"
        }
        return "准备好备份"
    }

    private var albumSummary: String {
        guard accountLoaded else { return "尚未读取" }
        guard !backup.selected.isEmpty else { return "尚未选择" }
        let names = backup.selected.sorted().compactMap { id in backup.albums.first { $0.id == id }?.title ?? albumSync.titles[id] }
        if names.count == 1, backup.selected.count == 1 {
            return names[0]
        }
        return "已选 \(backup.selected.count) 个相簿" + (backup.excluded.isEmpty ? "" : "，排除 \(backup.excluded.count) 个")
    }

    private var automaticSummary: String {
        guard accountLoaded else { return "尚未读取" }
        if backup.requiresSelectionScan, backup.foregroundAutomaticEnabled || backup.backgroundAutomaticEnabled {
            return "等待保存设置"
        }
        return switch (backup.foregroundAutomaticEnabled, backup.backgroundAutomaticEnabled) {
        case (true, true): "前台与后台已开启"
        case (true, false): "前台已开启"
        case (false, true): "后台已开启"
        default: "已关闭"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Label(title, systemImage: backup.running ? "arrow.triangle.2.circlepath" : "icloud.and.arrow.up")
                            .font(.title2.weight(.semibold))
                            .accessibilityIdentifier("backup-state")
                        if accountLoaded, backup.running {
                            if backup.total > 0 {
                                ProgressView(value: Double(backup.completed + backup.failed), total: Double(backup.total))
                                Text("已完成 \(backup.completed) / \(backup.total) 项").foregroundStyle(.secondary)
                            } else {
                                ProgressView("正在准备备份")
                            }
                        } else {
                            Text(!accountLoaded || backup.selected.isEmpty ? "备份照片与视频，保留手机原片。" : "已完成 \(visibleJobs.count { $0.stage == .completed }) · 服务器已有 \(visibleJobs.count { $0.stage == .existing }) · 待备份 \(backup.unattemptedSummary.eligibleJobIDs.count)")
                                .foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 8)
                    if let notice = backup.notice {
                        Text(notice).foregroundStyle(.secondary)
                    }
                    if issueCount > 0 || backup.notice != nil {
                        NavigationLink(issueCount > 0 ? "查看问题（\(issueCount)）" : "查看问题") { taskDetails }
                    }
                }
                Section {
                    NavigationLink { albumSelection } label: {
                        LabeledContent("备份相簿", value: albumSummary)
                    }.disabled(blocked || !accountLoaded)
                    Button {
                        if backup.running || starting {
                            pageTask?.cancel()
                            pauseTask = Task { await backup.stopManually(using: controller); pauseTask = nil }
                        } else {
                            starting = true
                            pageTask = Task {
                                defer { starting = false; pageTask = nil }
                                await backup.startBackup(using: controller)
                            }
                        }
                    } label: {
                        Text(working ? "暂停备份" : visibleJobs.isEmpty ? "开始备份" : "继续备份")
                            .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("backup-primary")
                    .disabled(loadingQueue || pauseTask != nil || backup.configuringAutomatic || controller.client == nil || !accountLoaded || (!backup.running && !starting && (backup.selected.isEmpty || controller.busy)))
                } footer: {
                    if backup.running || starting {
                        Text("暂停会同时关闭自动备份，已完成的项目会保留。")
                    }
                }
                Section {
                    NavigationLink { backupSettings } label: { LabeledContent("自动备份", value: automaticSummary) }
                    NavigationLink("备份设置") { backupSettings }
                    NavigationLink("相簿同步") {
                        Form { PhotoBackupAlbumSyncSection(sync: albumSync, manager: controller, backup: backup, automatic: albumAutomation) }
                            .navigationTitle("相簿同步")
                    }.disabled(!accountLoaded)
                }
            }
            .navigationTitle("照片备份")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { backup.cancelPageWork(); dismiss() } } }
        }
        .fileImporter(isPresented: $importingHistory, allowedContentTypes: [.database, .data], allowsMultipleSelection: false) { result in
            if case let .success(urls) = result, let url = urls.first {
                pageTask = Task { await backup.importHistory(url, using: controller); pageTask = nil }
            }
        }
        .confirmationDialog("重新核查这一项？", isPresented: Binding(get: { retryID != nil }, set: {
            if !$0 {
                retryID = nil
            }
        }), titleVisibility: .visible, presenting: retryID) { id in
            Button("核查并重试") {
                guard confirmationOwner == controller.generation, !blocked else { return }
                backup.retrySelectedJob(id, using: controller)
                retryID = nil
            }
        } message: { _ in Text("先检查服务器是否已有照片，再尝试备份，避免重复。") }
        .task { await reloadBackupQueue() }
        .onChange(of: controller.generation) { _, _ in
            pageTask?.cancel(); backup.cancelPageWork()
            if !albumAutomation.running {
                albumSync.cancel()
            }
            dismiss()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                albumSync.cancel()
            }
            if phase == .background {
                pageTask?.cancel()
                backup.automaticConditionsChanged(using: controller, scope: controller.backupScope, active: false)
                backup.cancel()
            }
        }
        .onDisappear {
            pageTask?.cancel(); backup.cancelPageWork()
            if !albumAutomation.running {
                albumSync.cancel()
            }
        }
        .interactiveDismissDisabled(backup.running && !backup.automaticRunning)
    }

    private var albumSelection: some View {
        Form {
            Section {
                if backup.loadingAlbums {
                    ProgressView("正在读取相簿")
                }
                ForEach(backup.albums) { album in
                    Toggle(album.title, isOn: membership(album.id, excluded: false)).disabled(blocked)
                }
                Button("重新读取相簿") { Task { await backup.loadAlbums() } }.disabled(blocked || backup.loadingAlbums)
            } header: { Text("备份这些相簿") } footer: { Text("选择将在下次开始备份时保存。") }
            Section {
                ForEach(backup.albums) { album in
                    Toggle(album.title, isOn: membership(album.id, excluded: true)).disabled(blocked)
                }
            } header: { Text("排除相簿") } footer: { Text("排除的相簿不会备份，已上传照片会保留。") }
            if !backup.unavailableAlbumIDs.isEmpty {
                Section {
                    Text("有 \(backup.unavailableAlbumIDs.count) 个相簿不可访问。")
                    Button("移除不可用的选择") { backup.removeUnavailableAlbumSelections() }.disabled(blocked)
                }
            }
            Section { Text(backup.status).foregroundStyle(.secondary) }
        }
        .navigationTitle("备份相簿")
        .task {
            if !backup.hasLoadedAlbums {
                await backup.loadAlbums()
            }
        }
    }

    private func membership(_ id: String, excluded: Bool) -> Binding<Bool> {
        Binding(get: { excluded ? backup.excluded.contains(id) : backup.selected.contains(id) }, set: { value in
            if excluded {
                if value {
                    backup.excluded.insert(id)
                } else {
                    backup.excluded.remove(id)
                }
            } else {
                if value {
                    backup.selected.insert(id)
                } else {
                    backup.selected.remove(id)
                }
            }
        })
    }

    private var backupSettings: some View {
        Form {
            if accountLoaded {
                Section {
                    Button(backup.importingHistory ? "正在读取备份记录" : "导入 Immich 备份记录") { importingHistory = true }
                        .disabled(blocked)
                    if backup.historyCount > 0 {
                        Text("已读取 \(backup.historyCount) 项").foregroundStyle(.secondary)
                    }
                } footer: { Text("复用官方客户端的照片记录，避免重新下载历史原片。") }
                if backup.selected.isEmpty {
                    Section { Text("先选择备份相簿，再开始一次备份以保存选择。") }
                } else if backup.requiresSelectionScan {
                    Section { Text("返回主页面开始一次备份以保存选择，再开启自动备份。") }
                }
                Section {
                    Toggle("前台自动备份", isOn: Binding(get: { backup.foregroundAutomaticEnabled }, set: { value in Task { await backup.setForegroundAutomaticEnabled(value, using: controller) } }))
                        .disabled(automaticBlocked(enabling: !backup.foregroundAutomaticEnabled))
                } footer: { Text("开启后在使用 App 时备份，使用最近保存的相簿选择。") }
                Section {
                    Toggle("后台自动备份", isOn: Binding(get: { backup.backgroundAutomaticEnabled }, set: { value in Task { await backup.setBackgroundAutomaticEnabled(value, using: controller) } }))
                        .disabled(automaticBlocked(enabling: !backup.backgroundAutomaticEnabled))
                } footer: { Text("由 iOS 安排时间，可能延后运行。") }
                Section {
                    Toggle("网络恢复后继续", isOn: Binding(get: { backup.foregroundNetworkRecoveryEnabled }, set: { value in Task { await backup.setForegroundNetworkRecoveryEnabled(value, using: controller) } }))
                        .disabled(automaticBlocked(enabling: !backup.foregroundNetworkRecoveryEnabled) || (!backup.foregroundNetworkRecoveryEnabled && !backup.foregroundAutomaticEnabled))
                } footer: { Text("仅在前台自动备份开启时，核查连接失败的项目后继续。") }
                Section {
                    Toggle("下载 iCloud 原片", isOn: $backup.allowCloud).disabled(blocked)
                } footer: { Text("下次开始备份时生效，下载可能使用移动数据。") }
            }
            Section { NavigationLink("任务详情与问题") { taskDetails } }
        }.navigationTitle("备份设置")
    }

    private func automaticBlocked(enabling: Bool) -> Bool {
        loadingQueue || starting || backup.configuringAutomatic || controller.client == nil
            || (enabling && (backup.running || backup.requiresSelectionScan || backup.selected.isEmpty || controller.busy))
    }

    private var taskDetails: some View {
        Form {
            Section { Text(accountLoaded ? backup.status : backup.notice ?? "请重新读取当前账号的备份记录。") }
            Section {
                Button("重新读取备份队列") {
                    guard pageTask == nil else { return }
                    pageTask = Task { await reloadBackupQueue(); pageTask = nil }
                }.disabled(blocked)
            }
            Section("备份项目（\(visibleJobs.count)）") {
                ForEach(Array(visibleJobs.enumerated()), id: \.element.id) { index, job in
                    NavigationLink("第 \(index + 1) 项 · \(job.source.kind.backupLabel) · \(job.stage.backupLabel)") {
                        Form {
                            Section {
                                Text(job.source.kind.backupLabel)
                                Text(job.stage.backupLabel)
                                if job.stage == .existing {
                                    Text("已根据历史记录核对服务器，未重新下载或上传原片。").foregroundStyle(.secondary)
                                }
                                if let reason = job.failure {
                                    Text(reason.backupLabel).foregroundStyle(.secondary)
                                }
                            }
                            if let notice = backup.notice {
                                Section("最近操作") { Text(notice).foregroundStyle(.secondary) }
                            }
                            if [.queued, .paused, .failed].contains(job.stage) {
                                Section {
                                    Button("核查并重试这一项") { confirmationOwner = controller.generation; retryID = job.id }
                                        .disabled(blocked || backup.requiresSelectionScan)
                                    Button("取消这一项", role: .destructive) { backup.cancelJob(job.id, using: controller) }.disabled(blocked)
                                } footer: { Text("取消只停止此备份任务，保留手机与服务器照片。") }
                            }
                        }.navigationTitle("项目详情")
                    }
                }
            }
        }.navigationTitle("任务与问题")
    }

    @MainActor private func reloadBackupQueue() async {
        #if DEBUG
            if PhotoBackupUITestHost.enabled {
                return
            }
        #endif
        guard !loadingQueue, !backup.running, !backup.configuringAutomatic, !controller.busy else { return }
        loadingQueue = true
        defer { loadingQueue = false }
        await backup.load(using: controller)
        guard !Task.isCancelled else { return }
        await albumSync.load(using: controller, backup: backup)
    }
}

extension PhotoBackupSource.Kind {
    var backupLabel: String {
        switch self { case .photo: "照片"; case .video: "视频"; case .livePhoto: "实况照片"; case .rawJPEG: "RAW 与 JPEG" }
    }
}

extension PhotoBackupJob.Stage {
    var backupLabel: String {
        switch self {
        case .queued: "待备份"
        case .exporting: "准备中"
        case .uploadingMotion, .uploadingPrimary: "上传中"
        case .verifying: "核查中"
        case .paused: "已暂停"
        case .failed: "需要处理"
        case .cancelled: "已取消"
        case .completed: "已完成"
        case .existing: "服务器已有"
        }
    }
}

extension PhotoBackupFailure {
    var backupLabel: String {
        switch self {
        case .interrupted: "上次备份中断，请核查后继续。"
        case .sourceMissing: "无法访问原片，请检查相簿与照片权限。"
        case .sourceChanged: "照片已变化，请重新开始备份以更新。"
        case .unsupportedResources: "暂不支持备份此照片组合。"
        case .permission: "请检查照片与服务器权限。"
        case .network: "连接失败，请检查网络后重试。"
        case .livePhotoMismatch: "实况照片未完整匹配，需要核查。"
        case .unconfirmedResponse: "备份结果尚未确认，请重新读取后核查。"
        case .unavailable: "账号或服务器当前不可用。"
        case .historyNeedsReview: "历史记录尚未确认，已阻止原片下载与重复上传。可导入更新的 Immich 记录后重新核查。"
        case .storage: "无法保存备份进度，请检查存储空间。"
        }
    }
}
