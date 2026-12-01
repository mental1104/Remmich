import Nuke
import OSLog
import SwiftUI
import UIKit

struct TimelineMemoryGradientBackdrop: UIViewRepresentable {
    let visible: Bool
    let extended: Bool
    let reduceMotion: Bool

    func makeUIView(context _: Context) -> TimelineMemoryGradientBackdropView {
        let view = TimelineMemoryGradientBackdropView()
        view.setVisible(visible, animated: false)
        view.setExtended(extended, animated: false)
        return view
    }

    func updateUIView(_ uiView: TimelineMemoryGradientBackdropView, context _: Context) {
        uiView.setVisible(visible, animated: !reduceMotion)
        uiView.setExtended(extended, animated: !reduceMotion)
    }
}

@MainActor
final class TimelineMemoryGradientBackdropView: UIView {
    private let blur = UIBlurEffect(style: .systemUltraThinMaterial)
    private let effectView = UIVisualEffectView()
    private let gradientMask = CAGradientLayer()
    private var visibilityAnimator: UIViewPropertyAnimator?
    private var visible: Bool?
    private var extended: Bool?

    private let extendedLocations: [NSNumber] = [0, 0.48, 0.78, 0.94, 1]
    private let statusLocations: [NSNumber] = [0, 0.18, 0.30, 0.42, 0.52]

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        effectView.isUserInteractionEnabled = false
        effectView.effect = blur
        addSubview(effectView)
        gradientMask.colors = [
            UIColor.black.cgColor,
            UIColor.black.withAlphaComponent(0.78).cgColor,
            UIColor.black.withAlphaComponent(0.32).cgColor,
            UIColor.black.withAlphaComponent(0.08).cgColor,
            UIColor.clear.cgColor,
        ]
        gradientMask.locations = extendedLocations
        gradientMask.startPoint = CGPoint(x: 0.5, y: 0)
        gradientMask.endPoint = CGPoint(x: 0.5, y: 1)
        effectView.layer.mask = gradientMask
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        effectView.frame = bounds
        gradientMask.frame = effectView.bounds
    }

    func setBlurVisible(_ visible: Bool) {
        effectView.effect = visible ? blur : nil
    }

    func setVisible(_ visible: Bool, animated: Bool) {
        guard self.visible != visible else { return }
        self.visible = visible
        visibilityAnimator?.stopAnimation(true)
        visibilityAnimator = nil
        guard animated else {
            alpha = visible ? 1 : 0
            return
        }
        let animator = UIViewPropertyAnimator(duration: 0.25, curve: .easeInOut) { [weak self] in
            self?.alpha = visible ? 1 : 0
        }
        visibilityAnimator = animator
        animator.addCompletion { [weak self, weak animator] _ in
            guard let self, let animator, visibilityAnimator === animator else { return }
            visibilityAnimator = nil
        }
        animator.startAnimation()
    }

    func setExtended(_ extended: Bool, animated: Bool) {
        guard self.extended != extended else { return }
        self.extended = extended

        let targetLocations = extended ? extendedLocations : statusLocations
        gradientMask.removeAnimation(forKey: "memory-gradient-coverage")
        let sourceLocations = gradientMask.presentation()?.locations ?? gradientMask.locations
        gradientMask.locations = targetLocations

        guard animated, let sourceLocations else {
            return
        }

        let animation = CABasicAnimation(keyPath: "locations")
        animation.fromValue = sourceLocations
        animation.toValue = targetLocations
        animation.duration = 0.25
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        gradientMask.add(animation, forKey: "memory-gradient-coverage")
    }
}

nonisolated enum TimelineViewportAnchor: Equatable {
    case latest
    case asset(id: String, viewportCenterOffset: CGFloat)
}

nonisolated enum TimelineScrollMotionPhase: String, Equatable {
    case idle
    case interacting
    case decelerating

    var isMoving: Bool {
        self != .idle
    }
}

nonisolated enum TimelineRotationScrollPolicy {
    static func shouldCancelRotation(
        phase: TimelineScrollMotionPhase,
        rotationOwnsScrollCallbacks: Bool
    ) -> Bool {
        phase.isMoving && !rotationOwnsScrollCallbacks
    }

    static func releasesRotationOwnership(phase: TimelineScrollMotionPhase) -> Bool {
        phase == .idle
    }
}

nonisolated enum TimelineViewportAnchorRetention {
    static let latestBoundary: CGFloat = 24

    static func restoredUnitAnchor(
        viewportCenterOffset: CGFloat,
        viewportHeight: CGFloat,
        rowHeight: CGFloat
    ) -> UnitPoint {
        let travel = viewportHeight - rowHeight
        guard abs(travel) > 0.5 else { return .center }
        let y = min(1, max(0, 0.5 + viewportCenterOffset / travel))
        return UnitPoint(x: 0.5, y: y)
    }
}

nonisolated struct TimelineAssetFrameSnapshot: Equatable {
    let layoutKey: TimelineDeterministicLayout.Key
    let containerSize: CGSize
    let frames: [String: CGRect]

    var visualCenter: CGPoint {
        CGPoint(x: containerSize.width / 2, y: containerSize.height / 2)
    }

    var visibleFrames: [String: CGRect] {
        guard containerSize.width > 0, containerSize.height > 0 else { return [:] }
        let viewport = CGRect(origin: .zero, size: containerSize)
        return frames.filter { _, frame in
            frame.width > 0 && frame.height > 0 && frame.intersects(viewport)
        }
    }

    func assetNearestVisualCenter() -> (id: String, verticalOffset: CGFloat)? {
        let visible = visibleFrames
        guard let minimumVerticalDistance = visible.values.map({
            abs($0.midY - visualCenter.y)
        }).min() else { return nil }

        // Cells in one row share a vertical center. First choose that row,
        // then choose its cell closest to the horizontal visual center.
        let rowTolerance: CGFloat = 1
        return visible
            .filter { _, frame in
                abs(abs(frame.midY - visualCenter.y) - minimumVerticalDistance) <= rowTolerance
            }
            .min { lhs, rhs in
                abs(lhs.value.midX - visualCenter.x) < abs(rhs.value.midX - visualCenter.x)
            }
            .map { entry in
                (entry.key, entry.value.midY - visualCenter.y)
            }
    }
}

nonisolated enum TimelineAssetFrameSnapshotPolicy {
    static func isCoherent(_ snapshot: TimelineAssetFrameSnapshot) -> Bool {
        !snapshot.visibleFrames.isEmpty
    }
}

nonisolated enum TimelineRotationCapturePolicy {
    static func shouldCapture(
        generation: Int,
        isRotating: Bool,
        isTimelineActive: Bool,
        sourceSizes: [CGSize],
        targetSize: CGSize
    ) -> Bool {
        guard generation > 0,
              isRotating,
              isTimelineActive,
              targetSize.width > 0,
              targetSize.height > 0
        else { return false }

        return sourceSizes.contains { sourceSize in
            abs(sourceSize.width - targetSize.width) > 1
                || abs(sourceSize.height - targetSize.height) > 1
        }
    }
}

@MainActor
private final class TimelineViewportRuntime {
    var isTimelineActive = false
    var visibleDescriptors: [String: MediaRequestDescriptor] = [:]
    var visibleAssets: [String: Date] = [:]
    var viewportUpdateTask: Task<Void, Never>?
    var chromeTracker = PhotosChromeTracker()
    var lastResidencyPlan = TimelineResidencyPlan.empty
    var lastResidencyTarget: MediaPixelSize?
}

struct PhotosChromeTracker {
    private(set) var isCompact = false
    private var travel: CGFloat = 0
    private var reachedLatestDuringCurrentScroll = false
    private var leftLatestDuringCurrentScroll = false

    mutating func update(
        offsetDelta: CGFloat,
        bottomGap: CGFloat,
        userScrolling: Bool,
        programmaticJump: Bool
    ) -> Bool? {
        if !userScrolling {
            scrollingEnded()
        }
        if bottomGap <= 24 {
            travel = 0
            if userScrolling, offsetDelta >= 0, leftLatestDuringCurrentScroll {
                reachedLatestDuringCurrentScroll = true
            }
            guard isCompact else { return nil }
            isCompact = false
            return false
        }
        if userScrolling {
            leftLatestDuringCurrentScroll = true
        }
        guard !reachedLatestDuringCurrentScroll, userScrolling, !programmaticJump else {
            travel = 0
            return nil
        }
        guard offsetDelta != 0 else { return nil }
        if travel != 0, travel.sign != offsetDelta.sign {
            travel = 0
        }
        travel += offsetDelta
        guard abs(travel) >= 48 else { return nil }
        let next = travel < 0
        travel = 0
        guard next != isCompact else { return nil }
        isCompact = next
        return next
    }

    mutating func scrollingEnded() {
        travel = 0
        reachedLatestDuringCurrentScroll = false
        leftLatestDuringCurrentScroll = false
    }
}

nonisolated enum TimelineLibraryRange: Int, CaseIterable {
    case all
    case day
    case week
    case month
    case year

    func next(for direction: PhotosPinchDirection) -> Self? {
        let step = direction == .coarser ? 1 : -1
        return Self(rawValue: rawValue + step)
    }
}

nonisolated struct TimelinePresentationSelection: Equatable {
    let range: TimelineLibraryRange
    let assetLayout: PhotosAssetLayout
}

nonisolated struct TimelineLibraryRangeRequest: Equatable {
    let range: TimelineLibraryRange
    let generation: Int
}

nonisolated enum TimelineAssetLayoutLadder {
    static func layout(
        after direction: PhotosPinchDirection,
        from layout: PhotosAssetLayout
    ) -> PhotosAssetLayout? {
        switch (layout, direction) {
        case (.square, .coarser): .naturalAspect
        case (.naturalAspect, .finer): .square
        default: nil
        }
    }
}

nonisolated enum TimelinePresentationLadder {
    static func selection(
        after direction: PhotosPinchDirection,
        from selection: TimelinePresentationSelection
    ) -> TimelinePresentationSelection? {
        switch (selection.range, selection.assetLayout, direction) {
        case (.all, .square, .coarser):
            TimelinePresentationSelection(range: .all, assetLayout: .naturalAspect)
        case (.all, .naturalAspect, .finer):
            TimelinePresentationSelection(range: .all, assetLayout: .square)
        case (.all, .naturalAspect, .coarser):
            TimelinePresentationSelection(range: .day, assetLayout: .naturalAspect)
        case (.day, _, .finer):
            TimelinePresentationSelection(range: .all, assetLayout: .naturalAspect)
        default:
            selection.range.next(for: direction).map {
                TimelinePresentationSelection(range: $0, assetLayout: selection.assetLayout)
            }
        }
    }
}

struct PhotosView: View {
    private nonisolated static let coarserLayoutVisualEndpoint: CGFloat = 0.6
    private nonisolated static let finerLayoutVisualEndpoint: CGFloat = 1.5

    private static let logger = Logger(
        subsystem: "io.github.ender-wang.Remmich",
        category: "PhotosTimeline"
    )

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismissCollection

    let store: PhotosTimelineStore
    let presentation: PhotosPresentationState
    let media: MediaLibraryController
    let assetDetails: any AssetDetailReading
    @Binding var navigationPath: [PhotosRangeRoute]
    @Binding var tabBarTop: CGFloat
    var rotationState: TimelineRotationState?
    var scrollToLatestRequest = 0
    var requestedLibraryRange: TimelineLibraryRangeRequest?
    var requestedLibraryRangeHandled: () -> Void = {}
    var contentName = "Photos"
    var rootAccessibilityID = "photos-root"
    var collectionTitle: String?
    var collectionSubtitle: String?
    var collectionInfoAction: (() -> Void)?
    let compactChromeChanged: (Bool) -> Void
    var viewerVisibilityChanged: (Bool) -> Void = { _ in }
    var loadingVisibilityChanged: ((Bool) -> Void)?
    var tabSelectionState: NativeTabSelectionState?
    var tabDestination: NativeTabDestination = .photos
    var isCollectionPageActive = true
    var assetSelectionActive = false
    var libraryTimelineClearance: EdgeInsets?
    var viewerPresentations: AssetViewerPresentationStore?
    var refreshSource: (() async -> Void)?
    var loadTimeline: (() async -> Void)?
    var libraryMemories: [TimelineMemorySummary]?
    var loadOlderMemories: (() async -> Void)?
    let showAccount: (() -> Void)?
    var sidebarNavigation: ((LibrarySidebarAction, UUID) -> Void)?

    @Namespace private var viewerNamespace
    @State private var viewportRuntime = TimelineViewportRuntime()
    @State private var windowTopInset: CGFloat = 0
    @State private var collectionHeaderHeight: CGFloat = 0
    @State private var compactChrome = false
    @State private var semanticMemoryScaleVisible = true
    @State private var viewerOwnsTimelineChrome = false
    @State private var viewerChromeReleaseTask: Task<Void, Never>?
    @State private var hiddenLivePhotoBadgeAssetID: String?
    @State private var hiddenReturningThumbnailAssetID: String?
    @State private var libraryRange: TimelineLibraryRange = .all
    @State private var viewerRoute: AssetViewerRoute?
    @State private var viewerPresentationID: UUID?
    @State private var viewerPresentationOwnerID = UUID()
    @State private var assetPreview: TimelineAssetPreviewSession?
    @State private var viewerSourceImage: UIImage?
    @State private var viewerSourceTarget: AssetViewerDismissalTarget?
    @State private var memoryCardFrames: [String: CGRect] = [:]
    @State private var memoryLaneFrame: CGRect?
    @State private var memoryCoverAssetIDs: [String: String] = [:]
    @State private var hiddenMemoryCardID: String?
    @State private var loadingMemoryID: String?
    @State private var memoryPresentationTask: Task<Void, Never>?
    @State private var memoryViewerErrorMessage: String?
    @State private var memoryViewerContentOpacity = 1.0
    @State private var memoryViewerOpensFromSource = true
    @State private var memoryViewerIsSwitching = false
    @State private var memoryViewerDismissalRequest = 0
    @State private var semanticCatalog: TimelineSemanticCatalog?
    @State private var semanticCatalogRevision: UInt64 = 0
    @State private var semanticCatalogIsOpeningWindow = false
    @State private var openingLoaderReleased = false
    @State private var semanticRuntime = TimelineSemanticRuntime()
    @State private var scopedAssetTransitions = ScopedAssetTransitionRuntime()
    @State private var semanticLatestRequest = 0
    @State private var semanticLatestTask: Task<Void, Never>?
    @State private var scenes = PhotosSceneState()
    @State private var sceneReloadRequest = 0
    @State private var selection = TimelineAssetSelection()
    @State private var sidebarPresented = false

    private var isSelectingAssets: Bool {
        assetSelectionActive || selection.active
    }

    private var selectionToggle: some View {
        Button(selection.active ? "Cancel" : "Select") {
            if selection.active {
                selection.cancel()
            } else {
                if !semanticScale.isAssets {
                    semanticScaleChanged(.square)
                }
                selection.begin()
            }
        }
        .buttonStyle(.glass).buttonBorderShape(.capsule)
        .accessibilityIdentifier("timeline-select-toggle")
    }

    private var showsSelectionControl: Bool {
        collectionTitle == nil && libraryMemories == nil && navigationPath.isEmpty
            && libraryRange == .all && isTabContentActivated && viewerRoute == nil && !hasInteractivePreview
            && (tabDestination == .photos || tabDestination == .videos)
    }

    private var showsSidebarControl: Bool {
        sidebarNavigation != nil && showsSelectionControl
    }

    private var sidebarButton: some View {
        Button { sidebarPresented = true } label: {
            Image(systemName: "sidebar.left").frame(width: 44, height: 44)
        }
        .buttonStyle(.glass).buttonBorderShape(.circle)
        .disabled(isSelectingAssets)
        .accessibilityLabel("Library navigation")
        .accessibilityIdentifier("library-sidebar-toggle")
        .popover(isPresented: $sidebarPresented, arrowEdge: .top) {
            LibraryNavigationSidebar(manager: media.management, destination: tabDestination,
                                     navigate: { action, owner in
                                         sidebarPresented = false
                                         guard owner == media.management.generation else { return }
                                         sidebarNavigation?(action, owner)
                                     }, close: { sidebarPresented = false },
                                     sceneControl: isSceneRoot ? AnyView(PhotosSceneControl(state: scenes, reload: reloadScenes)) : nil)
        }
    }

    init(
        store: PhotosTimelineStore,
        presentation: PhotosPresentationState,
        media: MediaLibraryController,
        assetDetails: any AssetDetailReading,
        navigationPath: Binding<[PhotosRangeRoute]>,
        tabBarTop: Binding<CGFloat>,
        rotationState: TimelineRotationState? = nil,
        timelineRuntime: TimelineSemanticRuntime? = nil,
        scrollToLatestRequest: Int = 0,
        requestedLibraryRange: TimelineLibraryRangeRequest? = nil,
        requestedLibraryRangeHandled: @escaping () -> Void = {},
        contentName: String = "Photos",
        rootAccessibilityID: String = "photos-root",
        collectionTitle: String? = nil,
        collectionSubtitle: String? = nil,
        collectionInfoAction: (() -> Void)? = nil,
        compactChromeChanged: @escaping (Bool) -> Void,
        viewerVisibilityChanged: @escaping (Bool) -> Void = { _ in },
        loadingVisibilityChanged: ((Bool) -> Void)? = nil,
        tabSelectionState: NativeTabSelectionState? = nil,
        tabDestination: NativeTabDestination = .photos,
        isCollectionPageActive: Bool = true,
        assetSelectionActive: Bool = false,
        libraryTimelineClearance: EdgeInsets? = nil,
        viewerPresentations: AssetViewerPresentationStore? = nil,
        refreshSource: (() async -> Void)? = nil,
        loadTimeline: (() async -> Void)? = nil,
        libraryMemories: [TimelineMemorySummary]? = nil,
        loadOlderMemories: (() async -> Void)? = nil,
        showAccount: (() -> Void)? = nil,
        sidebarNavigation: ((LibrarySidebarAction, UUID) -> Void)? = nil
    ) {
        self.store = store
        self.presentation = presentation
        self.media = media
        self.assetDetails = assetDetails
        _navigationPath = navigationPath
        _tabBarTop = tabBarTop
        self.rotationState = rotationState
        _semanticRuntime = State(initialValue: timelineRuntime ?? TimelineSemanticRuntime())
        let preparedOpening = timelineRuntime?.preparedOpeningCatalog
        _semanticCatalog = State(initialValue: preparedOpening)
        _semanticCatalogRevision = State(initialValue: preparedOpening == nil ? 0 : store.semanticContentRevision)
        _semanticCatalogIsOpeningWindow = State(initialValue: preparedOpening != nil)
        self.scrollToLatestRequest = scrollToLatestRequest
        self.requestedLibraryRange = requestedLibraryRange
        self.requestedLibraryRangeHandled = requestedLibraryRangeHandled
        self.contentName = contentName
        self.rootAccessibilityID = rootAccessibilityID
        self.collectionTitle = collectionTitle
        self.collectionSubtitle = collectionSubtitle
        self.collectionInfoAction = collectionInfoAction
        self.compactChromeChanged = compactChromeChanged
        self.viewerVisibilityChanged = viewerVisibilityChanged
        self.viewerPresentations = viewerPresentations
        self.refreshSource = refreshSource
        self.loadTimeline = loadTimeline
        self.libraryMemories = libraryMemories
        self.loadOlderMemories = loadOlderMemories
        self.loadingVisibilityChanged = loadingVisibilityChanged
        self.tabSelectionState = tabSelectionState
        self.tabDestination = tabDestination
        self.isCollectionPageActive = isCollectionPageActive
        self.assetSelectionActive = assetSelectionActive
        self.libraryTimelineClearance = libraryTimelineClearance
        self.showAccount = showAccount
        self.sidebarNavigation = sidebarNavigation
    }

    /// 场景只接主Photos根页；相簿、Library、视频、回忆及范围页保持原始独立生命周期。
    private var isSceneRoot: Bool {
        tabDestination == .photos && collectionTitle == nil && libraryMemories == nil && store.sceneSource != nil
    }

    private var showsSceneControl: Bool {
        isSceneRoot && navigationPath.isEmpty && libraryRange == .all && isTabContentActivated && viewerRoute == nil && !hasInteractivePreview
    }

    /// Viewer遮住主页面时仍预留同一高度，防止关闭后标题栏重新出现使照片跳位。
    private var sceneHeaderClearance: CGFloat {
        isSceneRoot && navigationPath.isEmpty && libraryRange == .all ? 52 : 0
    }

    private var isSceneActive: Bool {
        showsSceneControl && scenePhase == .active && semanticScale.isAssets && !isSelectingAssets
            && !store.isOpeningWindow && !semanticCatalogIsOpeningWindow
    }

    /// 原目录不一致/打开选择模式立即回退；不可用分组不触碰原catalog或Viewer范围。
    private var renderedScenePlan: TimelineScenePlan? {
        guard isSceneRoot, !isSelectingAssets, !store.isOpeningWindow, !semanticCatalogIsOpeningWindow,
              semanticCatalogRevision == store.semanticContentRevision else { return nil }
        return scenes.renderPlan(owner: media.management.generation, revision: store.semanticContentRevision)
    }

    /// 调度键不含逐帧可见ID或分组显示revision；每月合并请求，不因展开本地组重复查询。
    private struct SceneContext: Equatable {
        let owner: UUID
        let metadata: UInt64
        let management: Int
        let active: Bool
        let enabled: Bool
        let reload: Int
    }

    private var sceneContext: SceneContext {
        .init(owner: media.management.generation, metadata: store.semanticContentRevision,
              management: media.management.revision, active: isSceneActive, enabled: scenes.enabled, reload: sceneReloadRequest)
    }

    /// 新场景生命周期单独成some View边界，避免把现有大范围View修饰链继续嵌套进类型推断。
    private var sceneAwareTimeline: some View {
        timelineWithNavigationBar
            .task(id: sceneContext) { scheduleScenes() }
            .onChange(of: media.management.generation) { _, _ in scenes.invalidate(); selection.cancel(); sidebarPresented = false }
            .onChange(of: isTabContentActivated) {
                _, active in if !active {
                    selection.cancel()
                    sidebarPresented = false
                }
            }
            .onChange(of: media.management.revision) { _, _ in scenes.reloadEvidence(); scheduleScenes() }
            .onDisappear { scenes.pause() }
    }

    /// 只向原repo提交可见的完整月份；图库初始半桶、选图、Viewer或粗粒度浏览时不发scene查询。
    private func scheduleScenes() {
        guard isSceneActive, scenes.enabled, semanticCatalogRevision == store.semanticContentRevision,
              let source = store.sceneSource else { scenes.pause(); return }
        scenes.schedule(snapshots: store.sceneSnapshots(visibleAssetIDs: scenes.visibleAssetIDs), source: source,
                        owner: media.management.generation, revision: store.semanticContentRevision)
    }

    /// 用户明确Reload只查证据；先撤销旧折叠以保持原片可见，不触发服务器扫描或写入。
    private func reloadScenes() {
        scenes.reloadEvidence(); sceneReloadRequest += 1
    }

    private var timelineContent: some View {
        ZStack {
            if let libraryMemories {
                libraryMemoryCards(libraryMemories)
            } else {
                switch store.loadState {
                case .idle, .loading:
                    Color.clear
                case .empty:
                    EmptyStateView(
                        title: "No \(contentName)",
                        message: media.canDownloadAssets
                            ? "\(contentName) from your Immich library will appear here."
                            : "Saved \(contentName.lowercased()) in the Remmich album will appear here.",
                        systemImage: contentName == "Videos" ? "video" : "photo.on.rectangle"
                    )
                case let .failed(message):
                    ErrorStateView(title: "Couldn’t Load \(contentName)") {
                        Task { await store.retryInitialLoad() }
                    }
                    .accessibilityHint(message)
                case .loaded:
                    rangePresentation
                }
            }
        }
        .overlay {
            if loadingVisibilityChanged == nil, libraryMemories == nil {
                LoadingStateView(isLoading: isTimelineContentLoading)
            }
        }
        .onChange(of: isTimelineContentLoading, initial: true) { _, loading in
            loadingVisibilityChanged?(loading)
        }
        .navigationBarBackButtonHidden(hasInteractivePreview || collectionTitle != nil || !navigationPath.isEmpty || libraryRange != .all)
        .nativeEdgeBackAction(active: isCollectionPageActive && viewerRoute == nil
            && (hasInteractivePreview || !navigationPath.isEmpty || libraryRange != .all),
            animatesContent: assetPreview == nil, action: navigateBack)
        .environment(\.timelineAssetPreviewAction, previewAction)
        .environment(\.timelineHiddenSourceAssetID, hiddenReturningThumbnailAssetID ?? assetPreview?.hiddenSourceAssetID)
        .environment(\.timelineHiddenSourceAssetIDs, viewerPresentations?.hiddenSourceIDs(ownerID: viewerPresentationOwnerID) ?? [])
        .environment(\.timelineHiddenBadgeAssetIDs, viewerPresentations?.hiddenBadgeIDs(ownerID: viewerPresentationOwnerID) ?? [])
        .overlay { previewOverlay }
        .sensoryFeedback(.impact(weight: .light, intensity: 0.5), trigger: assetPreview?.id) { _, new in
            new != nil
        }
        .fullScreenCover(item: fullScreenViewerRoute) { route in
            assetViewer(route: route, opensFromSource: true)
        }
        .overlay {
            if let route = memoryOverlayRoute {
                assetViewer(
                    route: route,
                    opensFromSource: memoryViewerOpensFromSource
                )
                .allowsHitTesting(memoryViewerContentOpacity > 0.01)
                .zIndex(10)
            }
        }
        .alert(
            "Couldn’t Open Memory",
            isPresented: Binding(
                get: { memoryViewerErrorMessage != nil },
                set: { presented in
                    if !presented {
                        memoryViewerErrorMessage = nil
                    }
                }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(L10n.string(memoryViewerErrorMessage ?? "The memory’s assets aren’t available."))
        }
        .overlay(alignment: .top) {
            if UIDevice.current.userInterfaceIdiom == .phone {
                let showsBack = !hasInteractivePreview
                    && (!navigationPath.isEmpty || (collectionTitle == nil && libraryRange != .all))
                GeometryReader { geometry in
                    HStack {
                        TimelineBackButton(identifier: "timeline-range-back", back: navigateBack,
                                           returnToTimeline: returnToRootTimeline)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .padding(.leading, libraryTimelineClearance?.leading ?? 0)
                    .padding(.trailing, libraryTimelineClearance?.trailing ?? 0)
                    .padding(.top, libraryTimelineClearance?.top ?? 0)
                    .offset(x: showsBack || reduceMotion ? 0 : -max(0, geometry.frame(in: .global).minX) - 76)
                    .opacity(reduceMotion && !showsBack ? 0 : 1)
                    .allowsHitTesting(showsBack)
                    .accessibilityHidden(!showsBack)
                    .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.32, bounce: 0), value: showsBack)
                    // Retarget the mounted spring to retain velocity when
                    // navigation reverses, independently of collection updates.
                    .transaction { $0.disablesAnimations = false }
                }
                .frame(height: 60 + (libraryTimelineClearance?.top ?? 0))
            }
            if navigationPath.isEmpty, let collectionTitle {
                HStack(alignment: .top, spacing: 12) {
                    Button(action: collectionBack) {
                        Image(systemName: "chevron.backward")
                            .font(.title3.weight(.semibold)).frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Back")
                    .highPriorityGesture(LongPressGesture(minimumDuration: 0.35)
                        .exclusively(before: TapGesture())
                        .onEnded { result in
                            switch result {
                            case .first:
                                if libraryRange != .all {
                                    returnToRootTimeline()
                                } else {
                                    collectionBack()
                                }
                            case .second: collectionBack()
                            }
                        })
                    VStack(spacing: 4) {
                        Text(collectionTitle)
                            .font(.headline)
                            .lineLimit(nil)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        if let collectionSubtitle {
                            Text(collectionSubtitle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 4)
                    .accessibilityElement(children: .combine)
                    if let collectionInfoAction {
                        Button(action: collectionInfoAction) {
                            Image(systemName: "info.circle").font(.title3).frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .accessibilityLabel("Album Details")
                    } else {
                        Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    guard abs(collectionHeaderHeight - height) > 0.5 else { return }
                    collectionHeaderHeight = height
                }
                .background {
                    ZStack {
                        TimelineMemoryGradientBackdrop(visible: true, extended: true, reduceMotion: reduceMotion)
                            .ignoresSafeArea(edges: .top)
                        Color.clear.contentShape(.rect).onTapGesture {}.accessibilityHidden(true)
                    }
                }
                .opacity(hasInteractivePreview ? 0 : 1)
                .allowsHitTesting(!hasInteractivePreview)
                .accessibilityHidden(hasInteractivePreview)
            }
        }
        .toolbar {
            // Album roots already own Back in their multiline header overlay.
            if UIDevice.current.userInterfaceIdiom == .pad, !hasInteractivePreview,
               !navigationPath.isEmpty || (collectionTitle == nil && libraryRange != .all)
            {
                ToolbarItem(placement: .topBarLeading) {
                    TimelineBackButton(identifier: "timeline-range-back", back: navigateBack,
                                       returnToTimeline: returnToRootTimeline)
                }
                .sharedBackgroundVisibility(.hidden)
            }
            if UIDevice.current.userInterfaceIdiom == .pad,
               let title = navigationPath.last?.navigationTitle
            {
                ToolbarItem(placement: .principal) {
                    TimelineRangeNavigationTitle(title: title)
                }
            }
            if UIDevice.current.userInterfaceIdiom == .pad, showsSidebarControl {
                ToolbarItem(placement: .topBarLeading) { sidebarButton }
                    .sharedBackgroundVisibility(.hidden)
            }
            if UIDevice.current.userInterfaceIdiom == .pad, showsSelectionControl {
                ToolbarItem(placement: .topBarTrailing) { selectionToggle }
                    .sharedBackgroundVisibility(.hidden)
            } else if let showAccount, !showsSelectionControl {
                AccountToolbarButton {
                    dismissPreview()
                    showAccount()
                }
            }
        }
    }

    @ViewBuilder private var timelineWithNavigationBar: some View {
        if tabDestination == .library {
            // The Library destination owns the title and bar appearance even when
            // the timeline is one of two independently hosted media lanes.
            timelineContent
        } else {
            let isPhone = UIDevice.current.userInterfaceIdiom == .phone
            timelineContent
                .navigationTitle(navigationPath.last?.navigationTitle ?? "")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(isPhone || (collectionTitle != nil && navigationPath.isEmpty) ? .hidden : .visible, for: .navigationBar)
                .toolbarBackgroundVisibility(isPhone || navigationPath.isEmpty ? .hidden : .visible, for: .navigationBar)
        }
    }

    var body: some View {
        sceneAwareTimeline
            .onAppear {
                viewportRuntime.isTimelineActive = isTimelineActive
                rotationState?.setVisualHandoffEligible(
                    false,
                    for: tabDestination
                )
                media.beginTimelinePresentation()
                if isTimelineActive {
                    media.beginTimelineContentPresentation(contentName)
                }
            }
            .task(id: liveAcceptanceRevision) {
                #if DEBUG
                    guard isTabContentActivated, let probe = LiveDeviceAcceptanceProbe.current,
                          let assets = semanticCatalog?.assets, !assets.isEmpty else { return }
                    if probe.scenario == .arrivals, tabDestination == .photos {
                        libraryRange = .all
                        probe.arrivalViewport(reveal: { id in semanticRuntime.controller?.liveRevealArrival(assetID: id) ?? false },
                                              decoded: { ids in semanticRuntime.controller?.liveArrivalImages(expectedIDs: ids) ?? [] })
                    } else if probe.scenario == .metadata, tabDestination == .photos {
                        probe.startMetadataSelfcheck()
                    } else if probe.scenario == .cohort, tabDestination == .photos {
                        probe.startCohort(media: media)
                    } else if probe.scenario == .video, probe.wantsVideoBatch, tabDestination == .videos {
                        probe.startVideoBatch(media: media, open: { asset in
                            presentViewer(AssetViewerRoute(selectedAsset: asset, initialAssets: [asset],
                                                           origin: .timeline(bucketID: semanticBucketID(for: asset), contentName: contentName)))
                        }, close: {
                            if let id = viewerPresentationID {
                                viewerPresentations?.finish(id: id)
                            }
                            closeViewer()
                        })
                    } else if probe.scenario == .video, probe.wantsServerOnlyVideo, tabDestination == .videos {
                        if let asset = await probe.serverOnlyVideoCandidate(media: media), probe.claimNavigation(.video) {
                            presentViewer(AssetViewerRoute(selectedAsset: asset, initialAssets: [asset],
                                                           origin: .timeline(bucketID: semanticBucketID(for: asset), contentName: contentName)))
                        }
                    } else if probe.scenario == .details, tabDestination == .photos {
                        probe.startDetails(open: { semanticRuntime.controller?.liveDetailSelection(preview: false) == true },
                                           preview: { semanticRuntime.controller?.liveDetailSelection(preview: true) == true },
                                           closePreview: { dismissPreview() })
                    } else if probe.scenario == .day, tabDestination == .photos {
                        let groups = Dictionary(grouping: assets, by: { TimelineCaptureDay(capturedAt: $0.timelineLocalDate) })
                        if let asset = assets.first(where: { (groups[TimelineCaptureDay(capturedAt: $0.timelineLocalDate)]?.count ?? 0) >= 4 }), probe.claimNavigation(.day) {
                            selectRoute(.day(semanticBucketID(for: asset), TimelineCaptureDay(capturedAt: asset.timelineLocalDate)), representativeAssetID: asset.id)
                        }
                    } else if probe.scenario == .video, tabDestination == .videos,
                              let asset = assets.first(where: { $0.mediaKind == .video && (1000 ... 15000).contains($0.durationMilliseconds ?? 0) }) ?? assets.first(where: { $0.mediaKind == .video }), probe.claimNavigation(.video)
                    {
                        presentViewer(AssetViewerRoute(selectedAsset: asset, initialAssets: assets,
                                                       origin: .timeline(bucketID: semanticBucketID(for: asset), contentName: contentName)))
                    }
                #endif
            }
            .task(id: isTabContentActivated) {
                guard isTabContentActivated else { return }
                if let loadTimeline {
                    await loadTimeline()
                } else {
                    await store.load()
                }
            }
            .task(id: semanticCatalogBuildRevision) {
                guard let revision = semanticCatalogBuildRevision else { return }
                let openingWindow = store.isOpeningWindow
                if openingWindow, semanticCatalogIsOpeningWindow, semanticCatalogRevision == revision {
                    return
                }
                if tabDestination == .videos, loadTimeline != nil, semanticCatalog == nil, !openingWindow {
                    await presentPreloadedVideoWindow(revision: revision)
                    guard !Task.isCancelled, revision == store.semanticContentRevision else { return }
                }
                let assets = store.semanticAssetsSnapshot()
                let build = Task.detached(priority: .userInitiated) {
                    TimelineSemanticCatalog(assets: assets)
                }
                let catalog = await withTaskCancellationHandler {
                    await build.value
                } onCancel: {
                    build.cancel()
                }
                guard !Task.isCancelled, revision == store.semanticContentRevision else { return }
                semanticCatalog = catalog
                semanticCatalogRevision = revision
                semanticCatalogIsOpeningWindow = openingWindow
            }
            .task(id: waitsForOpeningTile && isTabContentActivated) {
                guard waitsForOpeningTile, isTabContentActivated else { return }
                // The history deadline can expire before UIKit mounts this grid.
                // Give the logo its own bounded handoff from the visible window.
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { return }
                openingLoaderReleased = true
            }
            .onChange(of: isTimelineActive) { _, isVisible in
                viewportRuntime.isTimelineActive = isVisible
                // The collection performs deterministic rotation directly. It does
                // not register for the retired SwiftUI scroll-settlement gate.
                rotationState?.setVisualHandoffEligible(false, for: tabDestination)
                if isVisible {
                    media.beginTimelineContentPresentation(contentName)
                }
            }
            .onChange(of: scrollToLatestRequest) {
                if hasInteractivePreview {
                    dismissPreview()
                    return
                }
                retireDismissedPreview()
                if memoryOverlayRoute != nil {
                    memoryViewerDismissalRequest &+= 1
                    return
                }
                semanticLatestTask?.cancel()
                semanticLatestTask = Task { @MainActor in
                    defer { store.completeJump(); semanticLatestTask = nil }
                    guard let newest = store.bucketSummaries.first?.id,
                          await store.prepareJump(to: newest), !Task.isCancelled else { return }
                    if store.semanticAssetsSnapshot().isEmpty {
                        await store.loadOlderSemanticPage()
                    }
                    let revision = store.semanticContentRevision
                    let openingWindow = store.isOpeningWindow
                    let assets = store.semanticAssetsSnapshot()
                    let build = Task.detached(priority: .userInitiated) { TimelineSemanticCatalog(assets: assets) }
                    let catalog = await withTaskCancellationHandler { await build.value } onCancel: { build.cancel() }
                    guard !Task.isCancelled else { return }
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        if revision >= semanticCatalogRevision {
                            semanticCatalog = catalog
                            semanticCatalogRevision = revision
                            semanticCatalogIsOpeningWindow = openingWindow
                        }
                        navigationPath = []
                        libraryRange = .all
                        semanticLatestRequest &+= 1
                    }
                }
            }
            .onChange(of: requestedLibraryRange, initial: true) { _, requestedLibraryRange in
                guard let requestedLibraryRange else { return }
                dismissPreview()
                navigationPath.removeAll()
                libraryRange = requestedLibraryRange.range
                requestedLibraryRangeHandled()
            }
            .onChange(of: libraryRange, initial: true) { _, range in
                setSemanticMemoryScaleVisible(range == .all)
            }
            .onChange(of: isTabContentActivated) { _, active in
                if !active {
                    store.resumeOpeningHistory()
                    dismissPreview()
                }
            }
            .onChange(of: media.scope?.cacheNamespace) {
                assetPreview?.close()
                assetPreview = nil
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    assetPreview?.close()
                    assetPreview = nil
                }
            }
            .onDisappear {
                assetPreview?.close()
                assetPreview = nil
                semanticLatestTask?.cancel()
                semanticLatestTask = nil
                if memoryOverlayRoute != nil {
                    closeViewer()
                }
                rotationState?.setVisualHandoffEligible(false, for: tabDestination)
                viewportRuntime.viewportUpdateTask?.cancel()
                viewportRuntime.viewportUpdateTask = nil
                memoryPresentationTask?.cancel()
                memoryPresentationTask = nil
                loadingMemoryID = nil
                store.completeJump()
            }
            .accessibilityIdentifier(rootAccessibilityID)
            .overlay(alignment: .bottomTrailing) {
                rangeUITestControls
            }
    }

    private var liveAcceptanceRevision: String? {
        #if DEBUG
            guard LiveDeviceAcceptanceProbe.current != nil, isTabContentActivated else { return nil }
            return "\(tabDestination):\(semanticCatalog?.assets.count ?? 0)"
        #else
            return nil
        #endif
    }

    private var rangePresentation: some View {
        rangeContent
    }

    private var dayIconSystemImage: String {
        timelineDayIconSystemImage(contentName: contentName)
    }

    @ViewBuilder
    private var rangeUITestControls: some View {
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-ui-testing-range-library") {
                HStack(spacing: 0) {
                    Text(String(describing: libraryRange))
                        .opacity(0.01)
                        .accessibilityIdentifier("timeline-test-\(contentName.lowercased())-range")

                    Text(presentation.preferences.assetLayout.rawValue)
                        .opacity(0.01)
                        .accessibilityIdentifier("timeline-test-\(contentName.lowercased())-layout")

                    Button {
                        uiTestPinch(.finer)
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                            .opacity(0.01)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Refine \(contentName) timeline")
                    .accessibilityIdentifier("timeline-test-\(contentName.lowercased())-finer")

                    Button {
                        uiTestPinch(.coarser)
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                            .opacity(0.01)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Coarsen \(contentName) timeline")
                    .accessibilityIdentifier("timeline-test-\(contentName.lowercased())-coarser")

                    Button {
                        setCompactChrome(true)
                    } label: {
                        Image(systemName: "rectangle.compress.vertical")
                            .opacity(0.01)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Compact \(contentName) timeline navigation")
                    .accessibilityIdentifier("timeline-test-\(contentName.lowercased())-compact")

                    if libraryRange == .week {
                        Button(action: uiTestOpenNewestWeek) {
                            Image(systemName: "calendar")
                                .opacity(0.01)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Open newest \(contentName) week")
                        .accessibilityIdentifier("timeline-test-\(contentName.lowercased())-open-week")
                    }
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)
                .padding(.bottom, 76)
            }
        #else
            EmptyView()
        #endif
    }

    private func uiTestPinch(_ direction: PhotosPinchDirection) {
        let magnification: CGFloat = direction == .coarser ? 0.6 : 1.5
        guard let gesture = PhotosPinchGesture(magnification: magnification) else { return }
        pinchLibraryRange(gesture)
    }

    private func uiTestOpenNewestWeek() {
        guard libraryRange == .week,
              let newest = store.bucketSummaries.first?.id,
              let monthStart = newest.displayDate,
              let representativeDate = Calendar(identifier: .gregorian).date(
                  byAdding: .day,
                  value: 6,
                  to: monthStart
              ),
              let week = TimelineWeekID(day: TimelineCaptureDay(capturedAt: representativeDate))
        else { return }
        selectRoute(.week(newest, week, .library))
    }

    private var rangeContent: some View {
        ZStack {
            semanticTimeline
                .opacity(navigationPath.isEmpty ? 1 : 0)
                .allowsHitTesting(navigationPath.isEmpty)
                .accessibilityHidden(!navigationPath.isEmpty)

            if let route = navigationPath.last {
                rangeDestination(route)
            }
        }
    }

    private var semanticScale: TimelineSemanticScale {
        switch libraryRange {
        case .all: presentation.preferences.assetLayout == .square ? .square : .natural
        case .day: .day
        case .week: .week
        case .month: .month
        case .year: .year
        }
    }

    private func presentPreloadedVideoWindow(revision: UInt64) async {
        let limit = TimelineGridOrder.openingWindowLimit()
        let newest = store.newestSemanticAssets(limit: limit + 1)
        guard newest.count > limit else { return }
        let assets = Array(newest.prefix(limit))
        let build = Task.detached(priority: .userInitiated) { TimelineSemanticCatalog(assets: assets) }
        let window = await withTaskCancellationHandler { await build.value } onCancel: { build.cancel() }
        guard !Task.isCancelled, revision == store.semanticContentRevision else { return }
        let events = store.openingDisplayEvents()
        semanticCatalog = window
        semanticCatalogRevision = revision
        semanticCatalogIsOpeningWindow = true
        await TimelineOpeningWindow.waitForDisplay(events)
        guard revision == store.semanticContentRevision else { return }
        store.resumeOpeningHistory()
    }

    private var semanticTimeline: some View {
        GeometryReader { geometry in
            let frame = geometry.frame(in: .global)
            let isPhone = UIDevice.current.userInterfaceIdiom == .phone
            let barHeight: CGFloat = if tabBarTop > 0 {
                max(0, frame.maxY - tabBarTop)
            } else if tabDestination == .library {
                0
            } else {
                TimelineRangeGridLayout.minimumBottomNavigationHeight(isPhone: isPhone, viewportSize: geometry.size)
            }
            let topInset = libraryTimelineClearance?.top ?? (media.canDownloadAssets
                ? TimelineMemoryLaneSafeArea.topInset(proposed: geometry.safeAreaInsets.top, window: windowTopInset)
                : geometry.safeAreaInsets.top)
            // Keep the row's scroll clearance while compact chrome hides it,
            // so showing the row does not move the timeline underneath it.
            let bottomClearance = max(libraryTimelineClearance?.bottom ?? 0, isPhone ? barHeight : 0)
            let reservesMemoryLane = tabDestination == .library && semanticScale.isAssets
                && navigationPath.isEmpty
                && store.memoryLaneState == .loaded
                && !store.memories.isEmpty
            let albumHeaderClearance = (collectionTitle != nil && navigationPath.isEmpty ? collectionHeaderHeight : 0)
                + sceneHeaderClearance
            let topClearance = topInset + albumHeaderClearance + (reservesMemoryLane ? TimelineMemoryLaneSafeArea.laneHeight : 0)
            let pinnedHeaderTopClearance = topInset + albumHeaderClearance + (memoryLaneVisible ? TimelineMemoryLaneSafeArea.laneHeight : 0)
            Group {
                if let semanticCatalog {
                    TimelineSemanticCollectionView(
                        catalog: semanticCatalog, revision: semanticCatalogRevision,
                        scale: semanticScale, media: media, presenceRevision: isSelectingAssets ? media.localMediaMatches.revision : 0, namespace: viewerNamespace,
                        bottomClearance: bottomClearance, topClearance: topClearance,
                        pinnedHeaderTopClearance: pinnedHeaderTopClearance,
                        runtime: semanticRuntime,
                        latestRequest: semanticLatestRequest,
                        isActive: isTabContentActivated && navigationPath.isEmpty && viewerRoute == nil,
                        includesDateCardsInPinch: tabDestination != .albums && tabDestination != .library,
                        isOpeningWindow: semanticCatalogIsOpeningWindow,
                        tracksStartupPhotos: tabDestination == .photos,
                        openingStore: store,
                        openingTileDisplayed: waitsForOpeningTile ? { openingLoaderReleased = true } : nil,
                        scenePlan: renderedScenePlan,
                        assetSelectionActive: isSelectingAssets,
                        selectedAssetIDs: selection.ids,
                        toggleScene: scenes.toggle,
                        hiddenThumbnailID: hiddenReturningThumbnailAssetID ?? assetPreview?.hiddenSourceAssetID,
                        hiddenLivePhotoID: hiddenLivePhotoBadgeAssetID,
                        additionalHiddenThumbnailIDs: viewerPresentations?.hiddenSourceIDs(ownerID: viewerPresentationOwnerID) ?? [],
                        additionalHiddenBadgeIDs: viewerPresentations?.hiddenBadgeIDs(ownerID: viewerPresentationOwnerID) ?? [],
                        selectAsset: { asset, assets in
                            if selection.active {
                                selection.toggle(asset); return
                            }
                            presentViewer(AssetViewerRoute(selectedAsset: asset, initialAssets: assets,
                                                           origin: .timeline(bucketID: semanticBucketID(for: asset), contentName: contentName)))
                        },
                        applySelection: { selected, deselected in
                            selection.apply(selected: selected, deselected: deselected)
                        },
                        previewAsset: previewAction,
                        selectGroup: { route, coverID in
                            selectRoute(semanticRoute(route, coverID: coverID), representativeAssetID: coverID)
                        },
                        scaleChanged: semanticScaleChanged,
                        transitionScaleChanged: semanticTransitionScaleChanged,
                        scrolled: { delta, gap, userScrolling in
                            if delta != 0 {
                                updateReturningAssetSources(updatePreview: userScrolling)
                            }
                            guard !viewerOwnsTimelineChrome else { return }
                            if let compact = viewportRuntime.chromeTracker.update(offsetDelta: delta, bottomGap: gap,
                                                                                  userScrolling: userScrolling, programmaticJump: false)
                            {
                                setCompactChrome(compact)
                            }
                        },
                        visibleAssetsChanged: { assets, target, renderedScale in
                            if isSceneActive {
                                scenes.rememberVisible(Set(assets.map(\.id)))
                                scheduleScenes()
                            }
                            let plan = renderedScale.isAssets
                                ? (semanticRuntime.thumbnailPreheatPlan ?? store.residencyPlan(visibleAssetIDs: Set(assets.map(\.id))))
                                : TimelineSemanticResidencyPolicy.groupedPlan(visibleAssets: assets)
                            guard plan != viewportRuntime.lastResidencyPlan || target != viewportRuntime.lastResidencyTarget else { return }
                            viewportRuntime.lastResidencyPlan = plan
                            viewportRuntime.lastResidencyTarget = target
                            media.updateTimelineResidency(plan, targetPixels: target)
                        },
                        refresh: {
                            await refreshSource?()
                            await store.refresh()
                        },
                        loadOlder: {
                            if semanticCatalogIsOpeningWindow {
                                store.resumeOpeningHistory()
                            }
                            await store.loadOlderSemanticPage()
                        },
                        focusChanged: { asset in
                            store.updateVisibleAnchor(.init(bucketID: semanticBucketID(for: asset), assetID: asset.id))
                        }
                    )
                } else {
                    Color.clear
                }
            }
            .overlay {
                if semanticCatalog?.assets.isEmpty == true {
                    switch store.semanticHistoryState {
                    case .empty:
                        if store.hasUnloadedSemanticBuckets {
                            Button("Load older items") { Task { await store.loadOlderSemanticPage() } }
                        } else {
                            Text("No displayable assets in these periods.").foregroundStyle(.secondary)
                        }
                    case .failed:
                        Button("Retry loading timeline") { Task { await store.loadOlderSemanticPage() } }
                    case .idle, .loading, .loaded:
                        EmptyView()
                    }
                }
            }
            .overlay(alignment: .top) {
                semanticMemoryLane(topInset: topInset + sceneHeaderClearance)
            }
            .overlay(alignment: .topTrailing) {
                if UIDevice.current.userInterfaceIdiom == .phone, showsSelectionControl {
                    selectionToggle.padding(.trailing, 16).padding(.top, topInset + 8)
                }
            }
            .overlay(alignment: .bottom) {
                if selection.active {
                    TimelineSelectionActions(selection: selection, media: media)
                        .padding(.bottom, bottomClearance + 12)
                }
            }
            .overlay(alignment: .topLeading) {
                if UIDevice.current.userInterfaceIdiom == .phone, showsSidebarControl {
                    sidebarButton.padding(.leading, 16).padding(.top, topInset + 8)
                } else if sidebarNavigation == nil, showsSceneControl {
                    PhotosSceneControl(state: scenes, reload: reloadScenes)
                        .disabled(isSelectingAssets).padding(.leading, 16).padding(.top, topInset + 8)
                }
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: compactChrome)
        }
        .background {
            TimelineWindowSafeAreaReader { inset in
                guard windowTopInset != inset else { return }
                windowTopInset = inset
            }
        }
        .ignoresSafeArea(.container, edges: libraryTimelineClearance == nil ? .all : [])
        .safeAreaInset(edge: .top, spacing: 0) {
            if case let .failed(message) = store.refreshState {
                TimelineRefreshError(message: message) {
                    Task { await store.refresh() }
                }
            } else if case let .failed(message) = store.semanticHistoryState {
                TimelineRefreshError(message: message) { Task { await store.loadOlderSemanticPage() } }
            }
        }
    }

    private var waitsForOpeningTile: Bool {
        semanticCatalogIsOpeningWindow && !openingLoaderReleased
    }

    private var semanticCatalogBuildRevision: UInt64? {
        if semanticRuntime.preparedOpeningCatalog != nil, waitsForOpeningTile {
            return nil
        }
        return store.semanticContentRevision
    }

    private var isTimelineContentLoading: Bool {
        switch store.loadState {
        case .idle, .loading: return true
        case .empty, .failed: return false
        case .loaded: break
        }
        guard navigationPath.isEmpty else { return false }
        guard let semanticCatalog else { return true }
        guard semanticCatalog.assets.isEmpty else {
            return waitsForOpeningTile && semanticRuntime.preparedOpeningCatalog == nil
        }
        switch store.semanticHistoryState {
        case .idle, .loading, .loaded: return true
        case .empty, .failed: return false
        }
    }

    private func semanticMemoryLane(topInset: CGFloat) -> some View {
        ZStack(alignment: .top) {
            TimelineMemoryGradientBackdrop(
                visible: memoryMaterialVisible,
                extended: memoryLaneVisible,
                reduceMotion: reduceMotion
            )
            .frame(height: topInset + TimelineMemoryLaneSafeArea.laneHeight)
            .ignoresSafeArea(.container, edges: .top)

            if memoryLaneVisible {
                TimelineMemoryLane(
                    memories: store.memories, media: media, selectedMemoryID: presentedMemoryID,
                    frozenMemoryID: nil, hiddenMemoryID: nil, loadingMemoryID: loadingMemoryID,
                    preferredAssetIDs: memoryCoverAssetIDs, select: presentMemory,
                    laneFrameChanged: updateMemoryLaneFrame, frameChanged: updateMemoryCardFrame
                )
                .frame(height: 120)
                .padding(.bottom, 12)
                .padding(.top, topInset)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(height: topInset + TimelineMemoryLaneSafeArea.laneHeight, alignment: .top)
        .frame(maxWidth: .infinity, alignment: .top)
        .allowsHitTesting(memoryLaneVisible)
        .accessibilityHidden(!memoryLaneVisible)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: memoryLaneVisible)
    }

    private func libraryMemoryCards(_ memories: [TimelineMemorySummary]) -> some View {
        GeometryReader { geometry in
            let layout = LibraryCardRows(width: geometry.size.width, preferredColumns: nil)
            let rows = layout.identifiedRows(memories)
            LibraryCardScroll(initialRowID: memories.first?.id ?? "", viewportHeight: geometry.size.height, oldestRowID: rows.first?.id,
                              oldestItemID: memories.last?.id, loadOlder: loadOlderMemories)
            {
                LazyVStack(spacing: LibraryCollectionCardMetrics.spacing) {
                    ForEach(rows) { row in
                        HStack(spacing: LibraryCollectionCardMetrics.spacing) {
                            ForEach(Array(row.items.enumerated()), id: \.element.id) { index, memory in
                                TimelineMemoryCard(memory: memory, media: media, width: layout.itemWidth,
                                                   height: layout.itemWidth / LibraryCollectionCardMetrics.aspectRatio,
                                                   initialDelay: TimelineCoverAnimation.cycleDuration * Double(index) / Double(layout.columns),
                                                   preferredAssetID: memoryCoverAssetIDs[memory.id],
                                                   isFrozen: presentedMemoryID == memory.id || loadingMemoryID == memory.id,
                                                   isHidden: hiddenMemoryCardID == memory.id, isLoading: loadingMemoryID == memory.id,
                                                   select: { presentMemory(memory, coverAssetID: $0) },
                                                   frameChanged: { updateMemoryCardFrame($0, for: memory.id) })
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
                .background {
                    Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { updateMemoryLaneFrame($0) }
                }
            }
        }
        .accessibilityIdentifier("library-memories-grid")
    }

    private func semanticScaleChanged(_ scale: TimelineSemanticScale) {
        if libraryRange == .all, !scale.isAssets {
            semanticRuntime.lastVisitedAssetID = nil
        }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            switch scale {
            case .square, .natural:
                do { try presentation.setAssetLayout(scale == .square ? .square : .naturalAspect) }
                catch { Self.logger.error("Failed to persist semantic layout: \(error.localizedDescription, privacy: .public)") }
                libraryRange = .all
            case .day: libraryRange = .day
            case .week: libraryRange = .week
            case .month: libraryRange = .month
            case .year: libraryRange = .year
            }
        }
    }

    private func semanticTransitionScaleChanged(_ targetScale: TimelineSemanticScale) {
        setSemanticMemoryScaleVisible(targetScale.isAssets)
    }

    private func setSemanticMemoryScaleVisible(_ visible: Bool) {
        guard semanticMemoryScaleVisible != visible else { return }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
            semanticMemoryScaleVisible = visible
        }
    }

    private func semanticBucketID(for asset: TimelineAssetSummary) -> TimelineBucketID {
        let day = TimelineCaptureDay(capturedAt: asset.timelineLocalDate)
        return semanticBucketID(for: day.displayDate!)
    }

    private func semanticBucketID(for date: Date) -> TimelineBucketID {
        let day = TimelineCaptureDay(capturedAt: date)
        return store.bucketSummaries.first { summary in
            guard let date = summary.id.displayDate else { return false }
            let other = TimelineCaptureDay(capturedAt: date)
            return day.year == other.year && day.month == other.month
        }?.id ?? TimelineBucketID(rawValue: String(format: "%04d-%02d-01", day.year, day.month))
    }

    private func semanticRoute(_ route: PhotosRangeRoute, coverID: String?) -> PhotosRangeRoute {
        switch route {
        case let .day(bucket, day):
            return .day(semanticBucketID(for: bucket.displayDate ?? day.displayDate!), day)
        case let .month(bucket):
            return .month(semanticBucketID(for: bucket.displayDate!))
        case let .week(bucket, week, scope):
            var owner = semanticBucketID(for: bucket.displayDate!)
            if !store.bucketSummaries.contains(where: { $0.id == owner }),
               let coverID, let catalog = semanticCatalog, let index = catalog.assetIndexes[coverID]
            {
                owner = semanticBucketID(for: catalog.assets[index])
            }
            return .week(owner, week, scope)
        case .year:
            return route
        }
    }

    private var showsMainTimeline: Bool {
        libraryRange == .all && navigationPath.isEmpty
    }

    private var isTimelineActive: Bool {
        isTabContentActivated && showsMainTimeline
    }

    private var isTabContentActivated: Bool {
        isCollectionPageActive && (tabSelectionState.map { $0.selection == tabDestination } ?? true)
    }

    @ViewBuilder
    private func rangeDestination(_ route: PhotosRangeRoute) -> some View {
        let content = PhotosRangeAssetsView(
            route: route,
            store: store,
            media: media,
            tabBarTop: tabBarTop,
            libraryTimelineClearance: libraryTimelineClearance,
            assetLayout: presentation.preferences.assetLayout,
            onPinch: pinchLibraryRange,
            visibilityChanged: updateVisibility,
            viewportChanged: updateViewport,
            transitionNamespace: viewerNamespace,
            sourceMoved: {
                updateReturningAssetSources()
            },
            assetSelected: { asset, assets in
                semanticRuntime.lastVisitedAssetID = asset.id
                presentViewer(AssetViewerRoute(
                    selectedAsset: asset,
                    initialAssets: assets,
                    origin: .scoped(route: route, contentName: contentName)
                ))
            },
            focusChanged: { assetID in
                guard navigationPath.last == route, viewerRoute == nil else { return }
                semanticRuntime.lastVisitedAssetID = assetID
            }
        )
        .navigationTitle(route.navigationTitle)
        .environment(\.scopedAssetTransitionContext, ScopedAssetTransitionContext(runtime: scopedAssetTransitions, scope: route))

        if tabDestination == .library {
            content
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
                .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                .overlay(alignment: .top) {
                    Color.clear
                        .frame(height: 32)
                        .background {
                            LibraryNavigationBackdrop()
                                .ignoresSafeArea(.container, edges: [.top, .horizontal])
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        } else {
            content
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.visible, for: .navigationBar)
        }
    }

    private var previewOverlay: some View {
        GeometryReader { geometry in
            let globalFrame = geometry.frame(in: .global)
            let tabBarBoundary = tabBarTop > 0 ? min(geometry.size.height, tabBarTop - globalFrame.minY) : geometry.size.height - geometry.safeAreaInsets.bottom
            let bottom = libraryTimelineClearance.map { min(tabBarBoundary, geometry.size.height - $0.bottom) } ?? tabBarBoundary
            let top = libraryTimelineClearance?.top ?? geometry.safeAreaInsets.top
            let available = CGSize(width: geometry.size.width, height: max(0, bottom - top))
            ZStack(alignment: .topLeading) {
                if let assetPreview {
                    Color.clear
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .contentShape(.rect)
                        .onTapGesture { dismissPreview() }
                    TimelineAssetPreview(session: assetPreview, media: media,
                                         viewport: CGRect(x: 0, y: top, width: available.width, height: available.height),
                                         globalOrigin: globalFrame.origin,
                                         openViewer: { promotePreview(assetPreview, from: $0) },
                                         dismiss: { dismissPreview() })
                        .accessibilityAction(.escape) { dismissPreview() }
                        .accessibilityHidden(assetPreview.isDismissing)
                        .id(assetPreview.id)
                        .transition(.identity)
                        .zIndex(1)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .allowsHitTesting(hasInteractivePreview)
    }

    private var hasInteractivePreview: Bool {
        assetPreview?.acceptsInput == true
    }

    private func retireDismissedPreview() {
        guard let preview = assetPreview, preview.isDismissing, !preview.isPromoting else { return }
        removePreview(preview)
    }

    private var previewAction: TimelineAssetPreviewAction {
        TimelineAssetPreviewAction { asset, image, assets in
            guard !isSelectingAssets, viewerRoute == nil, !hasInteractivePreview, isTabContentActivated, scenePhase == .active else { return }
            retireDismissedPreview()
            let origin: AssetViewerOrigin = navigationPath.last.map { .scoped(route: $0, contentName: contentName) }
                ?? .timeline(bucketID: semanticBucketID(for: asset), contentName: contentName)
            let route = AssetViewerRoute(selectedAsset: asset, initialAssets: assets, origin: origin)
            if let scope = navigationPath.last {
                assetPreview = TimelineAssetPreviewSession(
                    asset: asset, image: scopedAssetTransitions.transitionImage(for: asset, scope: scope) ?? image,
                    target: scopedAssetTransitions.target(assetID: asset.id, scope: scope), viewerRoute: route
                )
            } else {
                let source = semanticRuntime.openingSource(for: asset)
                assetPreview = TimelineAssetPreviewSession(asset: asset, image: source?.image ?? image,
                                                           target: source?.target ?? previewTarget(for: asset), viewerRoute: route)
            }
        }
    }

    private func previewTarget(for asset: TimelineAssetSummary) -> AssetViewerDismissalTarget? {
        if let scope = navigationPath.last {
            return scopedAssetTransitions.target(assetID: asset.id, scope: scope)
        }
        return semanticRuntime.dismissalTarget(assetID: asset.id, aspectRatio: asset.aspectRatio)
    }

    private func dismissPreview() {
        guard let preview = assetPreview, !preview.isDismissing else { return }
        let target = previewTarget(for: preview.asset)
        withAnimation(reduceMotion ? AssetViewerTransitionMotion.reducedMotion : AssetViewerTransitionMotion.returning,
                      completionCriteria: .removed)
        {
            // These properties all invalidate the rendered preview. Publish
            // them together so a nonanimated dismissal update cannot consume
            // the new progress before the spring transaction reaches the view.
            preview.beginDismissal()
            preview.transitionTarget = target
            preview.transitionProgress = 0
        } completion: {
            finishPreviewLanding(preview)
        }
    }

    private func updateReturningAssetSources(updatePreview: Bool = true) {
        let preview = assetPreview
        let hasReturningPreview = updatePreview && preview?.isDismissing == true && preview?.isPromoting == false
        guard hasReturningPreview || viewerPresentations?.hasReturningEntries(ownerID: viewerPresentationOwnerID) == true else { return }
        // UIKit can report scrolling during a representable layout/update.
        // Defer publication, then measure the latest global source geometry.
        Task { @MainActor [weak preview] in
            viewerPresentations?.updateReturningSources(ownerID: viewerPresentationOwnerID)
            guard hasReturningPreview, let preview, assetPreview?.id == preview.id, preview.isDismissing,
                  !preview.isPromoting, !preview.isClosed else { return }
            guard let target = previewTarget(for: preview.asset) else {
                finishPreviewLanding(preview)
                return
            }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { preview.updateReturnSource(target) }
        }
    }

    private func finishPreviewLanding(_ preview: TimelineAssetPreviewSession) {
        guard assetPreview?.id == preview.id, preview.isDismissing,
              !preview.isPromoting, !preview.sourceIsReleased else { return }
        withAnimation(.easeOut(duration: 0.12), completionCriteria: .removed) {
            // Source visibility and hero opacity must share this transaction
            // for the same reason as the return's state and progress.
            preview.beginSourceHandoff()
            preview.handoffOpacity = 0
        } completion: {
            removePreview(preview)
        }
    }

    private func removePreview(_ preview: TimelineAssetPreviewSession) {
        preview.close()
        guard assetPreview?.id == preview.id else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { assetPreview = nil }
    }

    private func promotePreview(_ preview: TimelineAssetPreviewSession, from target: AssetViewerDismissalTarget) {
        guard assetPreview?.id == preview.id, let route = preview.viewerRoute, preview.beginPromotion() else { return }
        presentViewer(route, sourceOverride: (target, preview.previewImage ?? preview.image))
    }

    private func selectRoute(_ route: PhotosRangeRoute, representativeAssetID: String? = nil) {
        if let representativeAssetID {
            semanticRuntime.lastVisitedAssetID = representativeAssetID
        }
        withAnimation(.smooth(duration: 0.25)) {
            navigationPath.append(route)
        }
    }

    private func navigateBack() {
        if hasInteractivePreview {
            dismissPreview()
            return
        }
        retireDismissedPreview()
        // Swapping an asset grid or grouped catalog back to its parent can
        // publish hundreds of visibility changes. Keep that structural swap
        // atomic instead of implicitly animating every outgoing and incoming
        // child in the same frame.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if !navigationPath.isEmpty {
                navigationPath = Array(navigationPath.dropLast())
            } else {
                semanticRuntime.changeScale(coarser: false)
            }
        }
    }

    private func collectionBack() {
        if libraryRange != .all || !navigationPath.isEmpty {
            navigateBack()
        } else {
            dismissCollection()
        }
    }

    private func returnToRootTimeline() {
        retireDismissedPreview()
        semanticRuntime.prepareRootReturn()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            navigationPath.removeAll()
            libraryRange = .all
        }
    }

    private func pinchLibraryRange(_ gesture: PhotosPinchGesture) {
        if !navigationPath.isEmpty {
            let current = presentation.preferences.assetLayout
            guard let next = TimelineAssetLayoutLadder.layout(
                after: gesture.direction,
                from: current
            ) else { return }
            do {
                try presentation.setAssetLayout(next)
            } catch {
                Self.logger.error(
                    "Failed to persist scoped \(contentName, privacy: .public) asset layout: \(error.localizedDescription, privacy: .public)"
                )
                return
            }
            Self.logger.info(
                "\(contentName, privacy: .public) scoped pinch changed layout to \(next.rawValue, privacy: .public)"
            )
            return
        }

        semanticRuntime.changeScale(coarser: gesture.direction == .coarser)
    }

    nonisolated static func naturalAspectProgress(
        magnification: CGFloat,
        layout: PhotosAssetLayout
    ) -> CGFloat {
        switch layout {
        case .square:
            let distance = max(0, 1 - magnification)
            let visualDistance = 1 - Self.coarserLayoutVisualEndpoint
            return min(1, distance / visualDistance)
        case .naturalAspect:
            let distance = max(0, magnification - 1)
            let visualDistance = Self.finerLayoutVisualEndpoint - 1
            return 1 - min(1, distance / visualDistance)
        }
    }

    private var memoryOverlayRoute: AssetViewerRoute? {
        guard let viewerRoute, case .memory = viewerRoute.origin else { return nil }
        return viewerRoute
    }

    private var fullScreenViewerRoute: Binding<AssetViewerRoute?> {
        Binding(
            get: {
                guard viewerPresentations == nil, let route = viewerRoute else { return nil }
                if case .memory = route.origin {
                    return nil
                }
                return route
            },
            set: { route in
                if let route {
                    viewerRoute = route
                } else if let viewerRoute, case .memory = viewerRoute.origin {
                    return
                } else {
                    closeViewer()
                }
            }
        )
    }

    private func assetViewer(
        route: AssetViewerRoute,
        opensFromSource: Bool,
        presentationID: UUID? = nil,
        returnSource: AssetViewerReturnSource? = nil
    ) -> some View {
        AssetViewerView(
            route: route,
            store: store,
            media: media,
            assetDetails: assetDetails,
            tabBarTop: tabBarTop,
            opensFromSource: opensFromSource,
            sourceImage: viewerSourceImage,
            sourceTarget: viewerSourceTarget,
            returnSource: returnSource,
            memoryContentOpacity: memoryViewerContentOpacity,
            memoryRowFrame: memoryLaneFrame,
            dismissalRequest: memoryViewerDismissalRequest,
            memoryBoundaryChanged: movePresentedMemory,
            namespace: viewerNamespace,
            close: {
                if let presentationID, let viewerPresentations {
                    viewerPresentations.finish(id: presentationID)
                    if viewerPresentationID == presentationID {
                        closeViewer()
                    }
                } else {
                    closeViewer()
                }
            },
            dismissalBegan: {
                guard let presentationID, let viewerPresentations,
                      viewerPresentations.beginReturn(id: presentationID) else { return }
                if viewerPresentationID == presentationID {
                    closeViewer()
                }
            },
            visibilityChanged: { visible in
                if visible, let preview = assetPreview, preview.isPromoting,
                   preview.viewerRoute == route, viewerRoute == route
                {
                    removePreview(preview)
                }
                // The shell derives input ownership from the active entry.
                // A passive entry disappearing must not clear the next viewer.
                if presentationID != nil {
                    return
                }
                if !visible,
                   memoryViewerIsSwitching,
                   case .memory = route.origin
                {
                    return
                }
                if case .memory = route.origin {
                    // The embedded memory panel intentionally leaves the native navbar usable.
                } else {
                    viewerVisibilityChanged(visible)
                }
                if !visible {
                    hiddenReturningThumbnailAssetID = nil
                    hiddenMemoryCardID = nil
                    revealReturningLivePhotoBadge()
                }
            },
            returningLivePhotoBadgeChanged: { assetID in
                if let presentationID, let viewerPresentations {
                    viewerPresentations.setHiddenBadge(assetID, for: presentationID)
                    return
                }
                guard case .memory = route.origin else {
                    setReturningLivePhotoBadge(assetID)
                    return
                }
            },
            returningTimelineThumbnailChanged: { assetID in
                if let presentationID, let viewerPresentations {
                    viewerPresentations.setHiddenSource(assetID, for: presentationID)
                    return
                }
                setReturningViewerSource(assetID, route: route)
            },
            dismissalTarget: { assetID in
                viewerDismissalTargetFrame(
                    for: assetID,
                    aspectRatio: route.selectedAsset.aspectRatio,
                    route: route
                )
            }
        )
    }

    private var presentedMemoryID: String? {
        guard let viewerRoute, case let .memory(context) = viewerRoute.origin else {
            return nil
        }
        return context.id
    }

    private func presentMemory(
        _ memory: TimelineMemorySummary,
        coverAssetID: String
    ) {
        let replacesPresentedMemory = presentedMemoryID != nil
        guard loadingMemoryID == nil,
              !memoryViewerIsSwitching,
              viewerRoute == nil || replacesPresentedMemory,
              presentedMemoryID != memory.id
        else { return }
        memoryPresentationTask?.cancel()
        memoryCoverAssetIDs[memory.id] = coverAssetID

        let cachedAssets = store.cachedMemoryAssets(for: memory)
        if cachedAssets.count == Set(memory.assets.map(\.id)).count,
           let route = memoryRoute(
               for: memory,
               coverAssetID: coverAssetID,
               assets: cachedAssets
           )
        {
            memoryCoverAssetIDs[memory.id] = route.selectedAsset.id
            if replacesPresentedMemory {
                memoryPresentationTask = Task { @MainActor in
                    await replaceMemoryViewer(with: route)
                    memoryPresentationTask = nil
                }
            } else {
                memoryViewerContentOpacity = 1
                memoryViewerOpensFromSource = true
                presentViewer(route)
            }
            return
        }

        loadingMemoryID = memory.id
        memoryPresentationTask = Task { @MainActor in
            let assets = await store.memoryAssets(for: memory)
            guard !Task.isCancelled else { return }
            loadingMemoryID = nil
            memoryPresentationTask = nil
            guard let route = memoryRoute(
                for: memory,
                coverAssetID: coverAssetID,
                assets: assets
            )
            else {
                memoryViewerErrorMessage = "The photos in this memory aren’t available in the current library."
                return
            }
            memoryCoverAssetIDs[memory.id] = route.selectedAsset.id
            if replacesPresentedMemory {
                await replaceMemoryViewer(with: route)
            } else {
                memoryViewerContentOpacity = 1
                memoryViewerOpensFromSource = true
                presentViewer(route)
            }
        }
    }

    private func movePresentedMemory(by offset: Int) -> Bool {
        let memories = libraryMemories ?? store.memories
        guard offset != 0,
              let presentedMemoryID,
              !memoryViewerIsSwitching,
              loadingMemoryID == nil,
              let selectedIndex = memories.firstIndex(where: { $0.id == presentedMemoryID })
        else { return false }
        let targetIndex = selectedIndex + offset.signum()
        guard memories.indices.contains(targetIndex) else { return false }
        let memory = memories[targetIndex]
        guard let coverAssetID = memoryCoverAssetIDs[memory.id] ?? memory.assets.first?.id else { return false }
        presentMemory(memory, coverAssetID: coverAssetID)
        return true
    }

    private func memoryRoute(
        for memory: TimelineMemorySummary,
        coverAssetID: String,
        assets: [TimelineAssetSummary]
    ) -> AssetViewerRoute? {
        guard let selectedAsset = assets.first(where: { $0.id == coverAssetID })
            ?? assets.first
        else { return nil }
        return AssetViewerRoute(
            selectedAsset: selectedAsset,
            initialAssets: assets,
            origin: .memory(AssetViewerMemoryContext(
                id: memory.id,
                memoryAt: memory.memoryAt,
                sourceYear: memory.sourceYear,
                availableOn: memory.availableOn
            ))
        )
    }

    private func replaceMemoryViewer(with route: AssetViewerRoute) async {
        memoryViewerIsSwitching = true
        defer { memoryViewerIsSwitching = false }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            memoryViewerContentOpacity = 0
        }
        if !reduceMotion {
            try? await Task.sleep(for: .milliseconds(170))
            guard !Task.isCancelled else { return }
        }

        memoryViewerOpensFromSource = false
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if case let .memory(context) = route.origin {
                hiddenMemoryCardID = context.id
            }
            viewerRoute = route
        }

        await Task.yield()
        withAnimation(reduceMotion ? nil : .easeIn(duration: 0.18)) {
            memoryViewerContentOpacity = 1
        }
        if !reduceMotion {
            try? await Task.sleep(for: .milliseconds(190))
        }
        guard !Task.isCancelled else { return }
    }

    private func updateMemoryCardFrame(_ frame: CGRect, for memoryID: String) {
        guard frame.width > 0, frame.height > 0 else { return }
        if let current = memoryCardFrames[memoryID],
           abs(current.minX - frame.minX) < 0.5,
           abs(current.minY - frame.minY) < 0.5,
           abs(current.width - frame.width) < 0.5,
           abs(current.height - frame.height) < 0.5
        {
            return
        }
        memoryCardFrames[memoryID] = frame
    }

    private func updateMemoryLaneFrame(_ frame: CGRect) {
        guard frame.width > 0, frame.height > 0 else { return }
        if let current = memoryLaneFrame,
           abs(current.minX - frame.minX) < 0.5,
           abs(current.minY - frame.minY) < 0.5,
           abs(current.width - frame.width) < 0.5,
           abs(current.height - frame.height) < 0.5
        {
            return
        }
        memoryLaneFrame = frame
    }

    private func presentViewer(_ route: AssetViewerRoute,
                               sourceOverride: (target: AssetViewerDismissalTarget, image: UIImage?)? = nil)
    {
        guard !hasInteractivePreview else { return }
        if case .memory = route.origin {
            // Adjacent memories replace the embedded viewer's route.
        } else {
            guard viewerRoute == nil, viewerPresentations?.activeID == nil else { return }
        }
        #if DEBUG
            ViewerOpeningDiagnostics.begin(neighborhoodCount: route.initialAssets.count)
        #endif
        if case .timeline = route.origin {
            semanticRuntime.beginViewerPresentation()
        }
        retireDismissedPreview()
        switch route.origin {
        case let .scoped(scope, _):
            viewerSourceTarget = scopedAssetTransitions.target(assetID: route.selectedAsset.id, scope: scope)
            viewerSourceImage = scopedAssetTransitions.transitionImage(for: route.selectedAsset, scope: scope)
        case .timeline:
            let source = semanticRuntime.openingSource(for: route.selectedAsset)
            viewerSourceTarget = source?.target
            viewerSourceImage = source?.image
        case .memory:
            viewerSourceTarget = nil
            viewerSourceImage = nil
        }
        if let sourceOverride {
            viewerSourceTarget = sourceOverride.target
            viewerSourceImage = sourceOverride.image
        }
        #if DEBUG
            ViewerOpeningDiagnostics.mark(.sourceReady)
        #endif
        if case .memory = route.origin {
            hiddenLivePhotoBadgeAssetID = nil
        } else {
            hiddenLivePhotoBadgeAssetID = TimelineAssetOverlay.isVisible(for: route.selectedAsset, savedToPhotos: media.exports.saved(route.selectedAsset), isDownloading: media.exports.isDownloading(route.selectedAsset))
                ? route.selectedAsset.id : nil
        }
        hiddenReturningThumbnailAssetID = sourceOverride == nil ? nil : route.selectedAsset.id
        viewerChromeReleaseTask?.cancel()
        viewerChromeReleaseTask = nil
        viewerOwnsTimelineChrome = true
        viewportRuntime.chromeTracker.scrollingEnded()
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if case let .memory(context) = route.origin {
                memoryViewerContentOpacity = 1
                memoryViewerOpensFromSource = true
                memoryViewerIsSwitching = false
                hiddenMemoryCardID = context.id
            } else {
                hiddenMemoryCardID = nil
            }
            viewerRoute = route
            if case .memory = route.origin {
                // Memories keep their embedded panel presentation.
            } else if let viewerPresentations {
                hiddenReturningThumbnailAssetID = nil
                hiddenLivePhotoBadgeAssetID = nil
                viewerPresentationID = viewerPresentations.present(ownerID: viewerPresentationOwnerID, assetID: route.selectedAsset.id) { id, source in
                    AnyView(assetViewer(route: route, opensFromSource: true, presentationID: id, returnSource: source))
                }
            }
        }
        #if DEBUG
            ViewerOpeningDiagnostics.mark(.presentationEnqueued)
        #endif
    }

    private func closeViewer() {
        viewerRoute = nil
        viewerPresentationID = nil
        viewerSourceImage = nil
        viewerSourceTarget = nil
        hiddenMemoryCardID = nil
        memoryViewerContentOpacity = 1
        memoryViewerOpensFromSource = true
        memoryViewerIsSwitching = false
        viewerChromeReleaseTask?.cancel()
        viewerChromeReleaseTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, viewerRoute == nil else { return }
            viewportRuntime.chromeTracker.scrollingEnded()
            viewerOwnsTimelineChrome = false
            viewerChromeReleaseTask = nil
        }
    }

    private func setReturningLivePhotoBadge(_ assetID: String?) {
        guard hiddenLivePhotoBadgeAssetID != assetID else { return }
        if let assetID {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                hiddenLivePhotoBadgeAssetID = assetID
            }
        } else {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                hiddenLivePhotoBadgeAssetID = nil
            }
        }
    }

    private func setReturningTimelineThumbnail(_ assetID: String?) {
        guard hiddenReturningThumbnailAssetID != assetID else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            hiddenReturningThumbnailAssetID = assetID
        }
    }

    private func setReturningViewerSource(
        _ assetID: String?,
        route: AssetViewerRoute
    ) {
        guard case let .memory(context) = route.origin else {
            if let assetID {
                scenes.reveal(assetID)
            }
            setReturningTimelineThumbnail(assetID)
            return
        }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if let assetID {
                memoryCoverAssetIDs[context.id] = assetID
                hiddenMemoryCardID = context.id
            } else {
                hiddenMemoryCardID = nil
            }
        }
    }

    private func revealReturningLivePhotoBadge() {
        guard hiddenLivePhotoBadgeAssetID != nil else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, viewerRoute == nil else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                hiddenLivePhotoBadgeAssetID = nil
            }
        }
    }

    private func viewerDismissalTargetFrame(
        for assetID: String,
        aspectRatio: Double,
        route: AssetViewerRoute
    ) -> AssetViewerDismissalTarget? {
        if case let .memory(context) = route.origin,
           let frame = memoryCardFrames[context.id]
        {
            return AssetViewerDismissalTarget(
                imageFrame: frame,
                cornerRadius: DesignMetrics.defaultCornerRadius,
                fillsFrame: true
            )
        }
        if case let .scoped(scope, _) = route.origin {
            return scopedAssetTransitions.target(assetID: assetID, scope: scope)
        }
        guard showsMainTimeline,
              let target = semanticRuntime.dismissalTarget(assetID: assetID, aspectRatio: aspectRatio)
        else {
            return nil
        }
        return target
    }

    private var memoryMaterialVisible: Bool {
        tabDestination == .library && !compactChrome
            && navigationPath.isEmpty
            && store.memoryLaneState == .loaded
            && !store.memories.isEmpty
    }

    private var memoryLaneVisible: Bool {
        memoryMaterialVisible && semanticMemoryScaleVisible
    }

    private func setCompactChrome(_ compact: Bool) {
        guard compactChrome != compact else { return }
        compactChrome = compact
        compactChromeChanged(compact)
    }

    private func updateVisibility(
        assetID: String,
        descriptor: MediaRequestDescriptor?
    ) {
        guard isTimelineActive else { return }
        viewportRuntime.visibleDescriptors[assetID] = descriptor
        scheduleViewportUpdate()
    }

    private func updateViewport(_ asset: TimelineAssetSummary, visible: Bool) {
        guard isTimelineActive else { return }
        if visible {
            viewportRuntime.visibleAssets[asset.id] = asset.timelineLocalDate
        } else {
            viewportRuntime.visibleAssets.removeValue(forKey: asset.id)
        }
        scheduleViewportUpdate()
    }

    private func scheduleViewportUpdate() {
        guard isTimelineActive else { return }
        viewportRuntime.viewportUpdateTask?.cancel()
        viewportRuntime.viewportUpdateTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, isTimelineActive,
                  let target = viewportRuntime.visibleDescriptors.values.compactMap(\.targetPixels).max(by: {
                      $0.width * $0.height < $1.width * $1.height
                  })
            else { return }
            let plan = store.residencyPlan(
                visibleAssetIDs: Set(viewportRuntime.visibleAssets.keys)
            )
            guard plan != viewportRuntime.lastResidencyPlan
                || target != viewportRuntime.lastResidencyTarget
            else { return }
            viewportRuntime.lastResidencyPlan = plan
            viewportRuntime.lastResidencyTarget = target
            media.updateTimelineResidency(plan, targetPixels: target)
        }
    }
}

nonisolated enum TimelineMemoryLaneSafeArea {
    static let laneHeight: CGFloat = 132

    static func topInset(proposed: CGFloat, window: CGFloat) -> CGFloat {
        max(0, max(proposed, window))
    }
}

nonisolated enum TimelineSemanticResidencyPolicy {
    static let groupedAssetLimit = 96

    static func groupedPlan(visibleAssets: [TimelineAssetSummary]) -> TimelineResidencyPlan {
        var seen = Set<String>()
        let bounded = visibleAssets.filter { seen.insert($0.id).inserted }.prefix(groupedAssetLimit)
        return TimelineResidencyPlan(
            newestAssets: [],
            viewportAssets: Array(bounded),
            prefetchAssets: []
        )
    }
}

private struct TimelineMemoryLane: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let cardSpacing: CGFloat = 12
    private static let edgeInset = cardSpacing / 2
    private static let phoneFallbackCardWidth: CGFloat = 190
    private static let padCardWidth: CGFloat = 200

    let memories: [TimelineMemorySummary]
    let media: MediaLibraryController
    let selectedMemoryID: String?
    let frozenMemoryID: String?
    let hiddenMemoryID: String?
    let loadingMemoryID: String?
    let preferredAssetIDs: [String: String]
    let select: (TimelineMemorySummary, String) -> Void
    let laneFrameChanged: (CGRect) -> Void
    let frameChanged: (CGRect, String) -> Void

    private var cardWidth: CGFloat {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            return Self.padCardWidth
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let screen = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen else {
            return Self.phoneFallbackCardWidth
        }
        let portraitWidth = min(screen.bounds.width, screen.bounds.height)
        return (portraitWidth - (Self.edgeInset * 2) - Self.cardSpacing) / 2
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: Self.cardSpacing) {
                    ForEach(Array(memories.enumerated()), id: \.element.id) { entry in
                        TimelineMemoryCard(
                            memory: entry.element,
                            media: media,
                            width: cardWidth,
                            initialDelay: TimelineCoverAnimation.cycleDuration
                                * Double(entry.offset)
                                / Double(max(1, memories.count)),
                            preferredAssetID: preferredAssetIDs[entry.element.id],
                            isFrozen: frozenMemoryID == entry.element.id
                                || loadingMemoryID == entry.element.id,
                            isHidden: hiddenMemoryID == entry.element.id,
                            isLoading: loadingMemoryID == entry.element.id,
                            select: { assetID in select(entry.element, assetID) },
                            frameChanged: { frame in frameChanged(frame, entry.element.id) }
                        )
                        .id(entry.element.id)
                    }
                }
            }
            .contentMargins(.horizontal, Self.edgeInset, for: .scrollContent)
            .scrollIndicators(.hidden)
            .onChange(of: selectedMemoryID) { _, memoryID in
                guard let memoryID else { return }
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.32)) {
                    proxy.scrollTo(memoryID, anchor: .center)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .ignoresSafeArea(.container, edges: .horizontal)
        .accessibilityIdentifier("memory-lane")
        .onAppear {
            #if DEBUG
                LiveDeviceAcceptanceProbe.current?.memoryLaneMounted()
            #endif
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            laneFrameChanged(frame)
        }
    }
}

private struct TimelineMemoryCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase

    let memory: TimelineMemorySummary
    let media: MediaLibraryController
    let width: CGFloat
    var height: CGFloat = 120
    let initialDelay: Double
    let preferredAssetID: String?
    let isFrozen: Bool
    let isHidden: Bool
    let isLoading: Bool
    let select: (String) -> Void
    let frameChanged: (CGRect) -> Void

    @State private var currentIndex = 0
    @State private var incomingAsset: TimelineMemoryAssetSummary?
    @State private var coverScales: [String: Double] = [:]
    @State private var coverOpacities: [String: Double] = [:]
    @State private var coverImages: [String: UIImage] = [:]
    @State private var crossfadeStartedAt: Date?
    @State private var isPresented = false
    @State private var appliedPreferredAssetID: String?

    private var currentAsset: TimelineMemoryAssetSummary? {
        memory.assets.indices.contains(currentIndex) ? memory.assets[currentIndex] : memory.assets.first
    }

    private var renderedAssets: [TimelineMemoryAssetSummary] {
        var pair = currentAsset.map { [$0] } ?? []
        if let incomingAsset, incomingAsset.id != currentAsset?.id {
            pair.append(incomingAsset)
        }
        return pair
    }

    private var slideshowID: String {
        memory.assets.map { "\($0.id):\($0.revision.timeIntervalSinceReferenceDate)" }.joined(separator: "|")
    }

    private var relativeYearTitle: String {
        let currentYear = Calendar.autoupdatingCurrent.component(.year, from: memory.availableOn ?? .now)
        let years = max(1, currentYear - memory.sourceYear)
        return years == 1 ? "1 year ago" : "\(years.formatted()) years ago"
    }

    private var dominantAsset: TimelineMemoryAssetSummary? {
        if let incomingAsset, let crossfadeStartedAt,
           Date.now.timeIntervalSince(crossfadeStartedAt) >= TimelineCoverAnimation.fadeDuration / 2
        {
            return incomingAsset
        }
        return currentAsset
    }

    var body: some View {
        Button {
            guard let assetID = dominantAsset?.id ?? currentAsset?.id else { return }
            select(assetID)
        } label: {
            ZStack(alignment: .bottomLeading) {
                Color(uiColor: .systemBackground)
                ZStack(alignment: .bottomLeading) {
                    ForEach(renderedAssets) { asset in
                        ImmichThumbnail(
                            descriptor: coverDescriptor(for: asset),
                            media: media,
                            contentMode: .fill,
                            placeholderImage: coverImages[asset.id],
                            didLoad: { response in
                                guard renderedAssets.contains(where: { $0.id == asset.id }) else { return }
                                coverImages[asset.id] = response.image
                            }
                        )
                        .frame(width: width, height: height)
                        .opacity(opacity(for: asset))
                        .scaleEffect(scale(for: asset), anchor: .center)
                        .clipped()
                        .allowsHitTesting(false)
                    }
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.65)],
                        startPoint: .center,
                        endPoint: .bottom
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(relativeYearTitle)
                            .font(.headline)
                        Text(memory.memoryAt.formatted(date: .abbreviated, time: .omitted))
                            .font(.caption)
                        Text(TimelineMemoryCardPresentation.itemCountLabel(memory.assets.count))
                            .font(.caption2)
                        if let upcomingDay = memory.upcomingDayLabel(relativeTo: .now) {
                            Text(upcomingDay)
                                .font(.caption2.weight(.semibold))
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(12)
                }
                .opacity(isHidden ? 0 : 1)

                if isLoading {
                    ProgressView()
                        .tint(.primary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.regularMaterial)
                        .accessibilityLabel("Opening memory")
                }
            }
            .frame(width: width, height: height)
            .clipShape(.rect(cornerRadius: DesignMetrics.defaultCornerRadius))
            .contentShape(.rect(cornerRadius: DesignMetrics.defaultCornerRadius))
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(relativeYearTitle), \(memory.memoryAt.formatted(date: .long, time: .omitted)), \(memory.upcomingDayLabel(relativeTo: .now) ?? "Today")")
        .accessibilityHint("Opens this memory")
        .accessibilityIdentifier("memory-\(memory.id)")
        .accessibilityValue(coverAccessibilityValue)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            frameChanged(frame)
        }
        .onAppear { isPresented = true }
        .onDisappear { isPresented = false }
        .task(id: "\(isPresented):\(scenePhase):\(reduceMotion):\(slideshowID):\(initialDelay):\(isFrozen):\(preferredAssetID ?? "none")") {
            guard isPresented, scenePhase == .active else { return }
            installPreferredCoverIfNeeded()
            guard !isFrozen else { return }
            await runSlideshow()
        }
    }

    private var coverAccessibilityValue: String {
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-ui-testing-signed-in") {
                return currentAsset?.id ?? ""
            }
        #endif
        return ""
    }

    private func opacity(for asset: TimelineMemoryAssetSummary) -> Double {
        coverOpacities[asset.id] ?? (asset.id == currentAsset?.id && incomingAsset == nil ? 1 : 0)
    }

    private func scale(for asset: TimelineMemoryAssetSummary) -> Double {
        coverScales[asset.id] ?? 1
    }

    private func coverDescriptor(for asset: TimelineMemoryAssetSummary) -> MediaRequestDescriptor {
        TimelineMemoryCardPresentation.coverDescriptor(for: asset, width: width, height: height, scale: displayScale)
    }

    private func runSlideshow() async {
        guard !memory.assets.isEmpty else { return }
        if !memory.assets.indices.contains(currentIndex) {
            currentIndex = 0
        }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            coverScales = currentAsset.map { [$0.id: 1] } ?? [:]
            coverOpacities = currentAsset.map { [$0.id: 1] } ?? [:]
            coverImages = coverImages.filter { $0.key == currentAsset?.id }
            crossfadeStartedAt = nil
            incomingAsset = nil
        }
        guard !reduceMotion, memory.assets.count > 1 else { return }
        if initialDelay > 0 {
            do {
                try await Task.sleep(for: .seconds(initialDelay))
            } catch { return }
        }

        var shouldStartCurrentZoom = true
        while !Task.isCancelled {
            withTransaction(transaction) {
                incomingAsset = nil
                crossfadeStartedAt = nil
                coverScales = coverScales.filter { $0.key == currentAsset?.id }
                coverOpacities = coverOpacities.filter { $0.key == currentAsset?.id }
                coverImages = coverImages.filter { $0.key == currentAsset?.id }
            }
            guard !reduceMotion else { return }

            let nextIndex = (currentIndex + 1) % memory.assets.count
            let next = memory.assets[nextIndex]
            guard next.id != currentAsset?.id else { return }
            withTransaction(transaction) {
                incomingAsset = next
                coverScales[next.id] = 1
                coverOpacities[next.id] = 0
            }

            if shouldStartCurrentZoom, let currentAsset {
                withAnimation(.linear(duration: TimelineCoverAnimation.zoomDuration)) {
                    coverScales[currentAsset.id] = TimelineCoverAnimation.zoomScale
                }
                shouldStartCurrentZoom = false
            }
            do {
                try await Task.sleep(for: .seconds(TimelineCoverAnimation.initialHold))
            } catch { return }

            // Do not expose the card background while the incoming thumbnail
            // loads. Use the same Nuke request/cache as the mounted thumbnail.
            if coverImages[next.id] == nil {
                guard let pipeline = media.pipeline,
                      let request = media.imageRequest(for: coverDescriptor(for: next))
                else { return }
                do {
                    let response = try await pipeline.imageTask(with: request).response
                    guard !Task.isCancelled else { return }
                    withTransaction(transaction) {
                        coverImages[next.id] = response.image
                    }
                } catch { return }
            }

            // The opaque outgoing image stays underneath the incoming fade;
            // fading both layers out would reveal white/black between them.
            crossfadeStartedAt = .now
            withAnimation(.linear(duration: TimelineCoverAnimation.fadeDuration)) {
                coverOpacities[next.id] = 1
            }
            withAnimation(.linear(duration: TimelineCoverAnimation.zoomDuration)) {
                coverScales[next.id] = TimelineCoverAnimation.zoomScale
            }
            do {
                try await Task.sleep(for: .seconds(TimelineCoverAnimation.fadeDuration))
            } catch { return }
            withTransaction(transaction) {
                currentIndex = nextIndex
                incomingAsset = nil
                crossfadeStartedAt = nil
            }
        }
    }

    private func installPreferredCoverIfNeeded() {
        guard let preferredAssetID,
              preferredAssetID != appliedPreferredAssetID,
              let index = memory.assets.firstIndex(where: { $0.id == preferredAssetID })
        else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            currentIndex = index
            incomingAsset = nil
            crossfadeStartedAt = nil
            coverScales = [preferredAssetID: 1]
            coverOpacities = [preferredAssetID: 1]
            coverImages = coverImages.filter { $0.key == preferredAssetID }
            appliedPreferredAssetID = preferredAssetID
        }
    }
}

nonisolated enum TimelineMemoryCardPresentation {
    static func coverDescriptor(for asset: TimelineMemoryAssetSummary, width: CGFloat, height: CGFloat, scale: CGFloat) -> MediaRequestDescriptor {
        .init(assetID: asset.id, updatedAt: asset.revision, derivative: .thumbnail,
              targetPixels: .init(width: max(1, Int(width * scale)), height: max(1, Int(height * scale))))
    }

    static func itemCountLabel(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(count.formatted()) items"
    }
}

private struct TimelineRefreshError: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(L10n.string(message))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Retry", action: retry)
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.orange.opacity(0.08))
        .accessibilityIdentifier("timeline-refresh-error")
    }
}

#Preview("Loaded") {
    let store = PhotosTimelineStore(reader: PreviewTimelineReader())
    NavigationStack {
        PhotosView(
            store: store,
            presentation: .init(),
            media: .init(),
            assetDetails: PreviewTimelineReader(),
            navigationPath: .constant([]),
            tabBarTop: .constant(0),
            compactChromeChanged: { _ in },
            showAccount: {}
        )
    }
}

#Preview("Large Text") {
    let store = PhotosTimelineStore(reader: PreviewTimelineReader())
    NavigationStack {
        PhotosView(
            store: store,
            presentation: .init(),
            media: .init(),
            assetDetails: PreviewTimelineReader(),
            navigationPath: .constant([]),
            tabBarTop: .constant(0),
            compactChromeChanged: { _ in },
            showAccount: {}
        )
    }
    .environment(\.dynamicTypeSize, .accessibility3)
}
