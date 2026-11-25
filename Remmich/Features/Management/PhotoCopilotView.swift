import SwiftUI

/// 当前服务器IMAGE的原生聊天sheet；只发送UUID和文字，不接入本机Photos或另造媒体/编辑管线。
struct PhotoCopilotView: View {
    let assetID: String
    let controller: LibraryManagementController
    @State private var store: PhotoCopilotStore
    @State private var confirmsCreation = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    /// assetID/controller固定真实Viewer上下文，store由Viewer保留同照片内存草稿和已选会话，关闭不Stop。
    init(assetID: String, controller: LibraryManagementController, store: PhotoCopilotStore) {
        self.assetID = assetID; self.controller = controller; _store = State(initialValue: store)
    }

    var body: some View {
        NavigationStack {
            Form {
                disclosure
                Section("连接与能力") {
                    if store.loading {
                        ProgressView("读取服务器会话…")
                    }
                    Text(availabilityLabel)
                    if let error = store.error {
                        Text(error).foregroundStyle(.red).textSelection(.enabled)
                    }
                    if let notice = store.notice {
                        Text(notice).foregroundStyle(.secondary)
                    }
                    if store.availability == .enabled {
                        Button("恢复会话 / 重新读取历史") { store.recover() }
                            .disabled(store.loading || store.submitting || controller.busy)
                    } else if !store.loading {
                        Button("重新探测") { store.open(assetID: assetID, using: controller) }
                    }
                }
                if store.availability == .enabled {
                    Section("服务端历史") {
                        if store.historyLoaded, store.history.isEmpty {
                            Text("当前照片暂无会话。")
                        }
                        ForEach(store.history) { item in
                            Button { store.select(item.id) } label: {
                                HStack {
                                    Text(item.title).lineLimit(2)
                                    Spacer()
                                    if store.snapshot?.id == item.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                            .disabled(store.loading || store.submitting || controller.busy)
                        }
                        Button("新建会话") { confirmsCreation = true }.disabled(!store.canCreate)
                        if store.creationUnconfirmed {
                            Text("上次新建结果未确认。请读取真实历史并明确选择；不会自动再次创建。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                if let snapshot = store.snapshot {
                    Section("当前会话") {
                        LabeledContent("文件", value: snapshot.fileName)
                        LabeledContent("会话", value: snapshot.id.uuidString)
                        LabeledContent("状态", value: snapshot.status.rawValue)
                        LabeledContent("正在执行", value: snapshot.busy ? "是" : "否")
                        LabeledContent("观察连接", value: connectionLabel)
                        LabeledContent("实际图像来源", value: imageLabel(snapshot.image))
                        if let error = snapshot.error {
                            Text(error).foregroundStyle(.red).textSelection(.enabled)
                        }
                        Button("请求停止当前会话", role: .destructive) { store.stop() }.disabled(!store.canStop)
                        Text("停止返回后仍以服务端 busy / 状态为准；关闭页面只断开观察，已受理任务可能继续执行。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Section("照片上下文") {
                        DisclosureGroup("查看服务端实际上下文") { context(snapshot.context) }
                        Text("这是本会话返回的上下文，恢复已有会话不保证包含最近的照片编辑或元数据修改。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Section("完整对话") {
                        if snapshot.messages.isEmpty {
                            Text("尚无消息。")
                        }
                        ForEach(snapshot.messages) { message in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(message.role == .user ? "你" : "Photo Copilot").font(.caption).foregroundStyle(.secondary)
                                Text(verbatim: message.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityIdentifier("photo-copilot-message-\(message.id.uuidString)")
                        }
                    }
                    Section("发送消息") {
                        TextField("询问当前照片…", text: $store.draft, axis: .vertical).lineLimit(3 ... 10)
                            .disabled(store.submitting)
                            .accessibilityIdentifier("photo-copilot-draft")
                        Text("\(store.draft.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count) / 16000")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("发送") { store.send() }.disabled(!store.canSend).accessibilityIdentifier("photo-copilot-send")
                        if store.submitting {
                            ProgressView("等待服务端回执；不会自动重复提交…")
                        }
                        if store.needsRecovery {
                            Text("先恢复并核对真实历史。草稿可能已被服务端受理，再次发送会成为一条新消息。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Photo Copilot")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { store.close(); dismiss() } } }
            .confirmationDialog("新建当前照片的会话？", isPresented: $confirmsCreation, titleVisibility: .visible) {
                Button("新建会话") { store.create() }
            } message: {
                Text("新会话重新读取服务端照片上下文。创建不会上传手机照片；发送消息前需同意模型使用披露。")
            }
        }
        .task(id: assetID) {
            if scenePhase == .active {
                await store.open(assetID: assetID, using: controller)?.value
            }
        }
        .onChange(of: controller.generation) { _, _ in store.close(); dismiss() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                store.open(assetID: assetID, using: controller)
            } else {
                store.close()
            }
        }
        .onDisappear { store.close() }
    }

    /// 首次发送前明确披露真实发送方、图像/EXIF/GPS/人物/标签/相簿范围，用户同意仅保留在同账号/照片内存。
    private var disclosure: some View {
        Section("发送前请了解") {
            Text("聊天文字会保存在 Immich。发送后，服务端会把照片图像及文件名、EXIF（含 GPS）、人物、标签和相簿信息交给服务器配置的模型服务；NAS 进程不代表模型在 NAS 离线运行。")
            Text("此页面不上传本机 Photos 的照片、Live 动态或本机元数据，也不会请求图库授权。Live Photo 仅使用服务端静态主体；无法提供图像时会明确显示仅上下文。")
                .font(.footnote).foregroundStyle(.secondary)
            Toggle("我已了解，允许本会话发送上述信息", isOn: $store.disclosureAccepted)
                .accessibilityIdentifier("photo-copilot-model-disclosure")
        }
    }

    /// 能力开关/缺路由/读取失败分别呈现；enabled从来不代表模型登录或配置已验证。
    private var availabilityLabel: String {
        switch store.availability {
        case .checking: "正在探测 Photo Copilot。"
        case .enabled: "服务器已启用；模型配置与可用性仍以实际请求结果为准。"
        case .disabled: "服务器未启用 Photo Copilot。"
        case .unsupported: "当前服务器不提供此功能。"
        case .failed: "能力读取失败，请检查登录、权限或连接。"
        }
    }

    /// 连接状态只反映此页面SSE，不推断模型停止或服务持续权限证明。
    private var connectionLabel: String {
        switch store.connection {
        case .connecting: "正在连接"
        case .connected: "已连接"
        case .disconnected: "未连接 / 已断开"
        }
    }

    /// image来自真实返回枚举；unavailable明确为无图，不从本机浏览来源猜测AI收到的内容。
    private func imageLabel(_ image: PhotoCopilotImageSource) -> String {
        switch image {
        case .original: "服务端原图"
        case .converted: "服务端转换图像"
        case .embeddedPreview: "原图内嵌预览"
        case .preview: "服务端未编辑预览"
        case .unavailable: "未提供图像，仅上下文"
        }
    }

    /// value只呈现本会话完整上下文；null显示未提供，关联名称来自服务器实际可见范围，不补造本机字段。
    @ViewBuilder private func context(_ value: PhotoCopilotContext) -> some View {
        LabeledContent("文件", value: value.fileName)
        LabeledContent("照片 UUID", value: value.assetId.uuidString)
        LabeledContent("类型 / MIME", value: "\(value.type) / \(value.mimeType ?? "未提供")")
        LabeledContent("宽 / 高", value: "\(number(value.width)) / \(number(value.height))")
        LabeledContent("文件大小", value: number(value.exif.fileSizeInByte))
        LabeledContent("拍摄时间", value: value.exif.dateTimeOriginal ?? "未提供")
        LabeledContent("制造商 / 相机", value: "\(value.exif.make ?? "未提供") / \(value.exif.model ?? "未提供")")
        LabeledContent("镜头", value: value.exif.lensModel ?? "未提供")
        LabeledContent("焦距 / 光圈", value: "\(number(value.exif.focalLength)) / \(number(value.exif.fNumber))")
        LabeledContent("曝光 / ISO", value: "\(value.exif.exposureTime ?? "未提供") / \(number(value.exif.iso))")
        LabeledContent("纬度 / 经度", value: "\(number(value.exif.latitude)) / \(number(value.exif.longitude))")
        LabeledContent("描述", value: value.exif.description ?? "未提供")
        LabeledContent("相簿", value: value.albums.map(\.name).joined(separator: "、"))
        LabeledContent("标签", value: value.tags.map(\.value).joined(separator: "、"))
        LabeledContent("人物", value: value.people.map(\.name).joined(separator: "、"))
    }

    /// number是服务端可空数值；缺省保留未提供语义，不把未知GPS/尺寸补零。
    private func number(_ value: Double?) -> String {
        value.map { String($0) } ?? "未提供"
    }
}
