import SwiftUI

/// 明确已有/新建目标和增量补入入口；创建单独预览确认，未知结果不重POST，不镜像删除或冒充上传完成。
struct PhotoBackupAlbumSyncSection: View {
    let sync: PhotoBackupAlbumSyncController
    let manager: LibraryManagementController
    let backup: PhotoBackupController
    let automatic: PhotoBackupAlbumAutomation
    /// 两种写入共用一个确认宿主，避免并列confirmationDialog互相遮蔽；目标ID来自已保存预览。
    private enum Confirmation { case members, create(UUID) }
    @State private var confirmation: Confirmation?
    @State private var confirmationOwner: UUID?
    @State private var creationNames: [String: String] = [:]

    /// 草稿/忙门使创建与现有组织同样不可执行；保留停止入口，不禁用整个Section。
    private var creationBlocked: Bool {
        sync.loading || manager.busy || backup.running || backup.configuringAutomatic || backup.requiresSelectionScan
    }

    /// 只检查当前包含映射；失效目标仍保留UUID标签供明确改选，不让Picker隐式退到同名第一项。
    private var unavailableTargets: Int {
        sync.state.mappings.count { mapping in
            backup.selected.contains(mapping.localAlbumID) && !sync.targets.contains { UUID(uuidString: $0.id) == mapping.targetID }
        }
    }

    var body: some View {
        Section("手机相簿 → 服务器相簿") {
            if sync.hasCurrentAccount(using: manager) {
                Toggle("自动同步", isOn: Binding(get: { automatic.enabled }, set: { value in Task { await automatic.setEnabled(value, using: manager) } }))
                    .disabled(automatic.configuring || (!automatic.enabled && (manager.client == nil || backup.requiresSelectionScan || backup.running || backup.configuringAutomatic || sync.state.mappings.isEmpty)))
                Text("只添加已备份照片，不删除已有照片。")
                    .foregroundStyle(.secondary)
                Text(automatic.status).foregroundStyle(.secondary)
                Text(sync.status).foregroundStyle(.secondary)
                if sync.running {
                    ProgressView("已核对 \(sync.processed) 组，完整确认 \(sync.confirmed) 组")
                    Button(automatic.enabled ? "暂停并关闭自动同步" : "暂停同步", role: .destructive) {
                        sync.cancel()
                        if automatic.enabled || automatic.running {
                            Task { await automatic.setEnabled(false, using: manager) }
                        }
                    }
                } else {
                    if sync.loading {
                        ProgressView("读取当前目标")
                    }
                    if unavailableTargets > 0 {
                        Text("有 \(unavailableTargets) 个服务器相簿不可用，请点击对应项重新选择。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(backup.selected.sorted(), id: \.self) { localID in
                        NavigationLink {
                            Form {
                                Section("服务器相簿") {
                                    Picker("同步到", selection: Binding<UUID?>(
                                        get: { sync.state.mappings.first { $0.localAlbumID == localID }?.targetID },
                                        set: { sync.setMapping(localID: localID, targetID: $0, using: manager, backup: backup) }
                                    )) {
                                        Text("不进行同步").tag(UUID?.none)
                                        ForEach(sync.targets) { album in
                                            if let id = UUID(uuidString: album.id) {
                                                Text(album.albumName).tag(Optional(id))
                                            }
                                        }
                                        if let saved = sync.state.mappings.first(where: { $0.localAlbumID == localID }),
                                           !sync.targets.contains(where: { UUID(uuidString: $0.id) == saved.targetID })
                                        {
                                            Text("\(saved.targetName)（不可用）").tag(Optional(saved.targetID))
                                        }
                                    }.pickerStyle(.inline).disabled(creationBlocked)
                                }
                                Section("新建服务器相簿") { creationControls(localID: localID) }
                                Section { Text(sync.status).foregroundStyle(.secondary) }
                            }
                            .navigationTitle(localTitle(localID))
                            .confirmationDialog("新建服务器相簿？", isPresented: Binding(get: {
                                if case .create? = confirmation {
                                    return true
                                }
                                return false
                            }, set: {
                                if !$0 {
                                    confirmation = nil
                                }
                            }), titleVisibility: .visible, presenting: confirmation) { action in
                                if case let .create(id) = action {
                                    Button("新建并使用") {
                                        guard confirmationOwner == manager.generation else { return }
                                        sync.createAndMap(id, using: manager, backup: backup)
                                    }
                                }
                            } message: { action in
                                if case let .create(id) = action {
                                    Text("新建‘\(sync.state.creations.first { $0.id == id }?.name ?? "")’，即使同名也会另建相簿。")
                                }
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(localTitle(localID))
                                Text("→ \(sync.state.mappings.first { $0.localAlbumID == localID }?.targetName ?? "选择服务器相簿")")
                                    .foregroundStyle(.secondary)
                            }
                        }.disabled(creationBlocked)
                    }
                    Button("检查同步内容") { sync.prepare(using: manager, backup: backup) }
                        .disabled(sync.loading || manager.busy || backup.running || backup.configuringAutomatic || backup.requiresSelectionScan || sync.state.mappings.isEmpty || unavailableTargets > 0)
                    if sync.prepared {
                        Text("可同步 \(sync.previewCount) 项，另有 \(sync.unmatched) 项待核查。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("同步照片") { confirmationOwner = manager.generation; confirmation = .members }
                            .disabled(sync.previewCount == 0 || manager.busy || backup.running || backup.configuringAutomatic || backup.requiresSelectionScan || unavailableTargets > 0)
                    }
                    if !sync.state.operations.isEmpty {
                        Text("已同步 \(sync.state.operations.count { $0.phase == .confirmed }) 项。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("请读取当前账号的服务器相簿。")
                Button("读取服务器相簿") { Task { await sync.load(using: manager, backup: backup) } }
                    .disabled(sync.loading || manager.busy || backup.running || backup.configuringAutomatic || backup.requiresSelectionScan)
                if sync.loading {
                    ProgressView("正在读取相簿")
                }
            }
        }
        .confirmationDialog("确认相簿操作？", isPresented: Binding(get: {
            if case .members? = confirmation {
                return true
            }
            return false
        }, set: {
            if !$0 {
                confirmation = nil
            }
        }), titleVisibility: .visible, presenting: confirmation) { action in
            switch action {
            case .members:
                Button("确认同步") {
                    guard confirmationOwner == manager.generation else { return }
                    sync.synchronize(using: manager, backup: backup)
                }
            case let .create(id):
                Button("新建并使用") {
                    guard confirmationOwner == manager.generation else { return }
                    sync.createAndMap(id, using: manager, backup: backup)
                }
            }
        } message: { action in
            switch action {
            case .members:
                Text("将最多 \(sync.previewCount) 项照片添加到所选服务器相簿，保留已有内容。")
            case let .create(id):
                Text("创建 ‘\(sync.state.creations.first { $0.id == id }?.name ?? "")’。即使已有同名相簿也会另建一本。原目标及照片保留；照片要另行预览补入。结果未知时不会重发创建。")
            }
        }
    }

    private func localTitle(_ id: String) -> String {
        sync.titles[id] ?? backup.albums.first { $0.id == id }?.title ?? "手机相簿"
    }

    /// localID为已保存包含相簿；名称草稿只在本面板内，不改变备份/iCloud草稿，预览成功才保存创建意图。
    @ViewBuilder private func creationControls(localID: String) -> some View {
        if let intent = sync.state.creations.first(where: { $0.localAlbumID == localID && $0.unresolved }) {
            Text("待处理创建：\(intent.name)").font(.footnote)
            if intent.phase == .prepared {
                Button("确认新建…") { confirmationOwner = manager.generation; confirmation = .create(intent.id) }
                    .disabled(creationBlocked)
                Button("取消新建") { sync.abandonPreparedCreation(intent.id, using: manager, backup: backup) }
                    .disabled(creationBlocked)
            } else {
                Text(intent.receiptID == nil ? "创建结果待确认，请先核查再选择目标。" : "相簿已创建，请核查后使用。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("核查创建结果") { sync.recoverCreation(intent.id, using: manager, backup: backup) }
                    .disabled(creationBlocked)
            }
        } else {
            TextField("相簿名", text: Binding(get: { creationNames[localID] ?? sync.titles[localID] ?? "" }, set: { creationNames[localID] = $0 }))
                .disabled(creationBlocked)
            Button("新建相簿…") {
                sync.prepareCreation(localID: localID, name: creationNames[localID] ?? sync.titles[localID] ?? "", using: manager, backup: backup)
            }
            .disabled(creationBlocked || (creationNames[localID] ?? sync.titles[localID] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}
