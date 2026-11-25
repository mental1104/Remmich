import ImageIO
import SwiftUI

/// Library的已有项目发现页；只在进入/明确刷新时读取，不在集合卡预拉取或调用模型。
struct PhotoAIProjectsView: View {
    let controller: LibraryManagementController
    @State private var store = PhotoAIResultsStore()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        List {
            PhotoAIResultsStatus(store: store)
            if store.capability == .enabled, !store.loading, store.error == nil, store.projects.isEmpty {
                ContentUnavailableView("暂无已有 AI 项目", systemImage: "doc.text.image", description: Text("这里只展示服务端已保存的结果，不会自动分析或生成。"))
            }
            ForEach(store.projects, id: \.assetId) { project in
                NavigationLink {
                    PhotoAIResultsView(assetID: project.assetId.uuidString, controller: controller)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(project.assetName)
                        Text(project.updatedAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("已入库 AI 结果").navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .task {
            if scenePhase == .active {
                await store.open(using: controller)?.value
            }
        }
        .onChange(of: controller.generation) { _, _ in store.close(); dismiss() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                store.open(using: controller)
            } else {
                store.close()
            }
        }
        .onDisappear { store.close() }
    }
}

/// 单照片已有版本与完整建议/评估的原生只读页；文件是私有工作台字节，不替换Viewer或保存到Photos。
struct PhotoAIResultsView: View {
    let assetID: String
    let controller: LibraryManagementController
    var isSheet = false
    @State private var store = PhotoAIResultsStore()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Form {
            PhotoAIResultsStatus(store: store)
            if let project = store.project {
                Section("已有版本 · \(project.assetName)") {
                    if project.versions.isEmpty {
                        Text("这张照片尚无已保存版本；此页不会自动生成。")
                    }
                    ForEach(project.versions, id: \.id) { version in
                        Button { store.selectVersion(version.id) } label: {
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(version.filename).foregroundStyle(.primary)
                                    Text("\(kindLabel(version)) · \(stateLabel(version)) · \(version.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if store.selectedVersionID == version.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                        .disabled(store.loading)
                    }
                }
            }
            if store.loadingDetail {
                Section { ProgressView("读取已有报告…") }
            }
            if let detail = store.detail {
                versionMetadata(detail.version)
                if let report = detail.report {
                    reportSections(report)
                } else {
                    Section("已保存报告") {
                        Text(detail.version.state == .failed ? "此版本分析失败，尚无可读报告。已有文件仍按服务端可用范围展示。" : "此版本尚无已保存报告。等待状态不代表任务正在运行，可刷新查看更新。")
                    }
                }
                files(detail.version)
            }
        }
        .navigationTitle("已有 AI 结果").navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            if isSheet {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { store.close(); dismiss() } }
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

    /// version来自当前详情GET；父UUID只作为已有关系展示，不猜版本UUID是图库资产或已发布叠放。
    private func versionMetadata(_ version: PhotoAIResultsVersion) -> some View {
        Section("版本资料") {
            LabeledContent("类型 / 状态", value: "\(kindLabel(version)) / \(stateLabel(version))")
            LabeledContent("软件", value: editorLabel(version))
            LabeledContent("备注", value: version.note)
            LabeledContent("既有提交时间", value: version.committedAt?.formatted(date: .abbreviated, time: .shortened) ?? "未提交")
            Text(version.analyzing ? "已有分析正在处理，可刷新查看更新。" : "当前无活动分析，可刷新查看更新。")
                .font(.footnote).foregroundStyle(.secondary)
            DisclosureGroup("详细版本资料") {
                LabeledContent("版本 UUID", value: version.id.uuidString)
                LabeledContent("父版本 UUID", value: version.parentId?.uuidString ?? "无")
                if let progress = version.progress {
                    Text(progress.summary)
                    Text("入队时间：\(Date(timeIntervalSince1970: progress.queuedAt / 1000).formatted())").font(.caption)
                }
            }
        }
    }

    /// report严格按kind判别；完整呈现已有文本/软件流/统计，不把模型建议变成客户端操作。
    @ViewBuilder private func reportSections(_ report: PhotoAIResultsReport) -> some View {
        switch report {
        case let .codex(value):
            Section("已保存建议") {
                LabeledContent("分析图像来源", value: value.source)
                LabeledContent("判断", value: value.plan.verdict)
                LabeledContent("后期可救分", value: "\(value.plan.score) / 10")
                LabeledContent("主要问题", value: value.plan.diagnosis)
                LabeledContent("方向与风格", value: value.plan.style)
                LabeledContent("蒙版", value: value.plan.mask)
                LabeledContent("曲线", value: value.plan.curve)
                LabeledContent("可改善范围", value: value.plan.recoverable)
                LabeledContent("限制", value: value.plan.limits)
            }
            histogram("分析输入亮度", value.original)
            workflow("Lightroom", value.plan.lightroom)
            workflow("Snapseed", value.plan.snapseed)
            workflow("Photomator", value.plan.photomator)
            render(value.plan.render)
        case let .upload(value):
            Section("已有上传版本评估") {
                LabeledContent("分析图像来源", value: value.source)
                LabeledContent("判断", value: value.review.verdict)
                Text("改善").font(.headline)
                ForEach(Array(value.review.improvements.enumerated()), id: \.offset) { _, text in Text(verbatim: text) }
                Text("退步或过度处理").font(.headline)
                ForEach(Array(value.review.regressions.enumerated()), id: \.offset) { _, text in Text(verbatim: text) }
                LabeledContent("下一项建议", value: value.review.nextStep)
            }
            histogram("分析输入亮度", value.original)
            if let parent = value.parent {
                histogram("直接父版本亮度", parent)
            }
            histogram("上传版本亮度", value.edited)
        }
    }

    /// title区分同报告内输入/父版/成品，五值为实际8位sRGB像素比例，不解读为RAW可恢复动态范围。
    private func histogram(_ title: String, _ value: PhotoAIResultsHistogram) -> some View {
        Section(title) {
            LabeledContent("暗部", value: percent(value.darkPercent))
            LabeledContent("中间调", value: percent(value.middlePercent))
            LabeledContent("亮部", value: percent(value.brightPercent))
            LabeledContent("近黑剪切", value: percent(value.blackClippedPercent))
            LabeledContent("近白剪切", value: percent(value.whiteClippedPercent))
            Text("实际分析输入的 8 位 sRGB 统计；不能证明 RAW 剩余动态范围。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// title为软件，steps保留服务端完整顺序和检查点，不把三种软件滑块刻度互相换算。
    private func workflow(_ title: String, _ steps: [PhotoAIResultsStep]) -> some View {
        Section("\(title) 步骤") {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(index + 1). \(step.tool)").font(.headline)
                    Text(verbatim: step.change)
                    Text("检查点：\(step.check)").foregroundStyle(.secondary)
                }
                .textSelection(.enabled)
            }
        }
    }

    /// value只说明既有成品的参数与选区；旧报告无regions时为空，不伪造服务端标注或执行编辑。
    private func render(_ value: PhotoAIResultsRender) -> some View {
        Section("已保存渲染参数") {
            DisclosureGroup("查看参数与选区") {
                LabeledContent("裁掉比例（左/上/右/下）", value: "\(percent(value.crop.left)) / \(percent(value.crop.top)) / \(percent(value.crop.right)) / \(percent(value.crop.bottom))")
                LabeledContent("曝光 EV", value: String(value.exposure))
                LabeledContent("暖度 / 对比度 / 饱和度", value: "\(value.warmth) / \(value.contrast) / \(value.saturation)")
                ForEach(Array(value.regions.enumerated()), id: \.offset) { index, region in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(index + 1). \(region.target)").font(.headline)
                        Text("\(region.kind.rawValue) / \(region.shape.rawValue) · 曝光 \(region.exposure) EV")
                        Text("位置 \(region.x)%, \(region.y)% · 范围 \(region.width)% × \(region.height)%")
                    }
                }
                Text("坐标相对于分析输入；这里只读取已有参数，不应用到照片。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    /// version固定用途；每个文件均由受限clientData带当前鉴权取回，不从Markdown加载外图或打开外链。
    private func files(_ version: PhotoAIResultsVersion) -> some View {
        Section("已有图像与报告文件") {
            Text("分析输入是保存的最长 2400px JPEG，并非图库原始字节。成品/标注来自独立工作台，不替换当前照片，不保存到本机图库。")
                .font(.footnote).foregroundStyle(.secondary)
            ForEach([PhotoAIResultsFileKind.original, .preview, .annotation, .image, .report], id: \.self) { kind in
                if store.canRead(kind) {
                    VStack(alignment: .leading, spacing: 8) {
                        Button("读取\(fileTitle(kind))") { store.readFile(kind) }
                            .disabled(store.loadingFiles.contains(kind) || store.files[kind] != nil)
                        if store.loadingFiles.contains(kind) {
                            ProgressView("读取私有文件…")
                        }
                        if let error = store.fileErrors[kind] {
                            Text(error).font(.footnote).foregroundStyle(.red)
                        }
                        if let file = store.files[kind] {
                            if kind == .report {
                                Text(verbatim: String(data: file.data, encoding: .utf8) ?? "报告不是有效 UTF-8 文本。")
                                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            } else {
                                PhotoAIPrivateImage(data: file.data, title: fileTitle(kind))
                                    .id("\(version.id.uuidString)-\(kind.rawValue)")
                            }
                        }
                    }
                }
            }
        }
    }

    /// 数值只格式化为百分比，不截断或补零服务端测量。
    private func percent(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(2))) + "%"
    }

    /// version仅用于将真实保存类型译为用户名称，不改DTO或报告分支。
    private func kindLabel(_ version: PhotoAIResultsVersion) -> String {
        version.kind == .codex ? "自动成品" : "手工版本"
    }

    /// 显示真实保存状态；等待不等于有活动分析，不推断后台任务完成。
    private func stateLabel(_ version: PhotoAIResultsVersion) -> String {
        switch version.state {
        case .pending: "等待"
        case .ready: "已完成"
        case .failed: "失败"
        }
    }

    /// 软件名称采用产品正式名称；nil保留未记录，不从文件名猜软件。
    private func editorLabel(_ version: PhotoAIResultsVersion) -> String {
        switch version.editor {
        case .some(.lightroom): "Lightroom"
        case .some(.snapseed): "Snapseed"
        case .some(.photomator): "Photomator"
        case .some(.other): "其他"
        case .none: "未记录"
        }
    }

    /// 有限文件用途显示名，original必须标分析输入，不能误称图库原图。
    private func fileTitle(_ kind: PhotoAIResultsFileKind) -> String {
        switch kind {
        case .original: "分析输入（非图库原图）"
        case .preview: "成品 / 上传版预览"
        case .annotation: "已有标注图"
        case .image: "已有成品 / 上传图像"
        case .report: "已有 Markdown 报告"
        }
    }
}

/// 共用只读状态说明；显式刷新仅GET，analysis关闭仍显示已入库项目及报告。
private struct PhotoAIResultsStatus: View {
    let store: PhotoAIResultsStore
    var body: some View {
        Section {
            Text("仅读取已入库的结果；不提问、不生成、不上传，不触发分析或修改。")
                .font(.footnote).foregroundStyle(.secondary)
            if store.loading {
                ProgressView("读取已有结果…")
            }
            switch store.capability {
            case .checking: Text("正在读取工作台配置。")
            case .enabled:
                Text(store.analysisEnabled ? "存储功能已启用；开关不代表模型或存储已就绪。" : "分析开关关闭；已有历史仍可读取。")
            case .disabled: Text("服务器未配置此结果存储功能。")
            case .unsupported: Text("当前服务器不提供此读取接口。")
            case .failed: Text("读取失败，请检查账号、权限或服务器。")
            }
            if let error = store.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            Button("刷新已有结果") { store.refresh() }.disabled(store.loading)
                .accessibilityIdentifier("photo-ai-results-refresh")
        }
    }
}

/// 私有内存图像使用ImageIO有界缩略图，不从文件内容/元数据发现URL，不写磁盘或Photos。
private struct PhotoAIPrivateImage: View {
    let data: Data
    let title: String
    @State private var image: UIImage?
    @State private var decoded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            if let image {
                Image(uiImage: image).resizable().scaledToFit().accessibilityLabel(title)
            } else if decoded {
                Text("当前设备无法呈现此已保存图像；报告仍可读取。")
            } else {
                ProgressView("解码已保存图像…")
            }
        }
        .task(id: data) {
            // 仅解码最大1600px用于页面对照，避免把大上传原字节全部展开到内存；不改保存数据。
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1600,
                                            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: false]
            guard !Task.isCancelled else { return }
            if let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
               let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary), !Task.isCancelled
            {
                image = UIImage(cgImage: thumbnail)
            }
            decoded = true
        }
    }
}
