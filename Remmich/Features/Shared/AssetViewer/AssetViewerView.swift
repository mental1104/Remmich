import Nuke
import OSLog
import SwiftUI
import UIKit

private struct ViewerVideoConnectionContext: Equatable {
    let login: UUID
    let route: UUID
    let scope: MediaAccountScope?
    let endpoint: URL?
}

private struct PlaceLoadRequest: Equatable {
    let assetID: String
    let coordinate: PlaceCoordinate?
    let revision: Int
    let dismissing: Bool
}

struct AssetViewerDismissalTarget {
    let imageFrame: CGRect
    let cornerRadius: CGFloat
    let fillsFrame: Bool
}

/// 原生照片/视频查看器；静态远程照片可显式直读或有限观察编辑版本，其他媒体仍走既有显示生命周期。
struct AssetViewerView: View {
    #if DEBUG
        private let openingDiagnosticsToken = ViewerOpeningDiagnostics.currentToken
    #endif
    private static let memoryLogger = Logger(
        subsystem: "io.github.ender-wang.Remmich",
        category: "MemoryPlayback"
    )

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.assetLocations) private var locations

    let route: AssetViewerRoute
    let media: MediaLibraryController
    let assetDetails: any AssetDetailReading
    let tabBarTop: CGFloat
    let opensFromSource: Bool
    let sourceImage: UIImage?
    let sourceTarget: AssetViewerDismissalTarget?
    let memoryContentOpacity: Double
    let memoryRowFrame: CGRect?
    let dismissalRequest: Int
    let memoryBoundaryChanged: (Int) -> Bool
    let namespace: Namespace.ID
    let close: () -> Void
    let dismissalBegan: () -> Void
    let visibilityChanged: (Bool) -> Void
    let returningLivePhotoBadgeChanged: (String?) -> Void
    let returningTimelineThumbnailChanged: (String?) -> Void
    let dismissalTarget: (String) -> AssetViewerDismissalTarget?
    let returnSource: AssetViewerReturnSource?

    @State private var session: AssetViewerSession
    @State private var mediaViewerID = UUID()
    @State private var zoomedAssetID: String?
    @State private var chromeVisible = true
    @State private var showsManagement = false
    @State private var viewerRefresh = AssetViewerRefreshController()
    @State private var favorite = ViewerFavoriteController()
    @State private var showsInfo = false
    @State private var detailStates: [String: AssetViewerDetailState] = [:]
    @State private var selectedPlace: PlaceLocation?
    @State private var selectedPlaceAssetID: String?
    @State private var selectedPlaceGPS: PlaceCoordinate?
    @State private var selectedPlaceScope: String?
    @State private var interactiveMapFrame: CGRect?
    @State private var cachedDetailMissAssetIDs: Set<String> = []
    @State private var refreshedDetailAssetIDs: Set<String> = []
    @State private var renderedImageMetadataByAssetID: [String: AssetViewerRenderedImageMetadata] = [:]
    @State private var displayedShareImage: (assetID: String, revision: Date, image: UIImage, tier: MediaExportTier)?
    @State private var videoPlaybackSession: VideoPlaybackSession?
    @State private var playbackOwnerSession: UUID
    @State private var videoPreparationAutoplay = true
    @State private var videoFirstFrameReady = false
    @State private var videoControlsVisible = true
    @State private var videoRoutePickerPresented = false
    @State private var resumesVideoAfterCancelledDismissal = false
    @State private var verticalDragRoute: AssetViewerVerticalDragRoute?
    @State private var viewerDragAxis: AssetViewerDragAxis?
    @State private var memoryDragAxis: AssetViewerDragAxis?
    @State private var infoScrollDismissalBlocked = false
    @State private var fullResolutionRequestIDs: [String: Int] = [:]
    @State private var fullResolutionLoadErrors: [String: String] = [:]
    @State private var livePhotoMotionByteCounts: [String: Int] = [:]
    @State private var neighborLoadTask: Task<Void, Never>?
    @State private var infoContentHeightsByAssetID: [String: CGFloat] = [:]
    @State private var infoDragTranslation: CGFloat = 0
    @State private var viewerPreviewTargetPixels: MediaPixelSize?
    @State private var pagerPosition: String?
    @State private var pagerWindowCenterID: String
    @State private var pagerPhase: ScrollPhase = .idle
    @State private var pagerSelectionTask: Task<Void, Never>?
    @State private var openingInputReady = false
    @State private var openingIsActive: Bool
    @State private var openingProgress: CGFloat
    @State private var openingTask: Task<Void, Never>?
    @State private var openingGeneration = 0
    @State private var openingDrag = AssetViewerOpeningDrag()
    @State private var returnsThroughOpening = false
    @State private var openingReturnTarget: AssetViewerDismissalTarget?
    @GestureState private var verticalDragIsActive = false
    @State private var isDismissing = false
    @State private var dismissalDragTranslation = CGSize.zero
    @State private var dismissalDragStartLocation = CGPoint.zero
    @State private var dismissalViewerRect: CGRect?
    @State private var dismissalBackdropOpacity: CGFloat = 1
    @State private var dismissalLandingScale: CGFloat?
    @State private var dismissalLandingTranslation: CGSize?
    @State private var dismissalLandingCornerRadius: CGFloat = 0
    @State private var dismissalCropTargetSize: CGSize?
    @State private var dismissalCropProgress: CGFloat = 0
    @State private var dismissalAssetOpacity: Double = 1
    @State private var nativeDismissalTransitionActive = false
    @State private var nativeDismissalController = AssetViewerNativeDismissalController()
    @State private var isLandingDismissal = false
    @State private var dismissalLandingTask: Task<Void, Never>?
    @State private var dismissalThumbnailRevealTask: Task<Void, Never>?
    @State private var livePhotoPlaybackAssetID: String?
    @State private var livePhotoSoundEnabled = false
    @State private var memoryAutoElapsed: TimeInterval = 0
    @State private var memoryAutoStartedAt: Date?
    @State private var memoryAutoAdvanceTask: Task<Void, Never>?
    @State private var memoryAssetPressActive = false
    @State private var memoryWrapOpacity = 1.0
    @State private var memoryWrapTask: Task<Void, Never>?
    @State private var memoryIsWrapping = false

    private let controlHitSize: CGFloat = 44
    private let controlVisualSize: CGFloat = 44
    private let topChromeHeight: CGFloat = 60
    private let infoGap: CGFloat = 12
    private let pagerWindowRadius = 3

    private var memoryContext: AssetViewerMemoryContext? {
        guard case let .memory(context) = route.origin else { return nil }
        return context
    }

    private var isMemoryViewer: Bool {
        memoryContext != nil
    }

    init(
        route: AssetViewerRoute,
        store: PhotosTimelineStore,
        media: MediaLibraryController,
        assetDetails: any AssetDetailReading,
        tabBarTop: CGFloat = 0,
        opensFromSource: Bool = true,
        sourceImage: UIImage? = nil,
        sourceTarget: AssetViewerDismissalTarget? = nil,
        returnSource: AssetViewerReturnSource? = nil,
        memoryContentOpacity: Double = 1,
        memoryRowFrame: CGRect? = nil,
        dismissalRequest: Int = 0,
        memoryBoundaryChanged: @escaping (Int) -> Bool = { _ in false },
        namespace: Namespace.ID,
        close: @escaping () -> Void,
        dismissalBegan: @escaping () -> Void = {},
        visibilityChanged: @escaping (Bool) -> Void,
        returningLivePhotoBadgeChanged: @escaping (String?) -> Void = { _ in },
        returningTimelineThumbnailChanged: @escaping (String?) -> Void = { _ in },
        dismissalTarget: @escaping (String) -> AssetViewerDismissalTarget? = { _ in nil }
    ) {
        self.route = route
        self.media = media
        _playbackOwnerSession = State(initialValue: media.playbackSessionGeneration)
        self.assetDetails = assetDetails
        self.tabBarTop = tabBarTop
        self.opensFromSource = opensFromSource
        self.sourceImage = sourceImage
        self.sourceTarget = sourceTarget
        self.returnSource = returnSource
        self.memoryContentOpacity = memoryContentOpacity
        self.memoryRowFrame = memoryRowFrame
        self.dismissalRequest = dismissalRequest
        self.memoryBoundaryChanged = memoryBoundaryChanged
        self.namespace = namespace
        self.close = close
        self.dismissalBegan = dismissalBegan
        self.visibilityChanged = visibilityChanged
        self.returningLivePhotoBadgeChanged = returningLivePhotoBadgeChanged
        self.returningTimelineThumbnailChanged = returningTimelineThumbnailChanged
        self.dismissalTarget = dismissalTarget
        _session = State(initialValue: AssetViewerSession(
            route: route,
            bucketIDs: store.bucketSummaries.map(\.id),
            loadBucket: { bucketID in
                await store.rangeCoverAssets(in: bucketID)
            }
        ))
        _pagerPosition = State(initialValue: route.selectedAsset.id)
        _pagerWindowCenterID = State(initialValue: route.selectedAsset.id)
        _videoPlaybackSession = State(initialValue: route.selectedAsset.mediaKind == .video
            ? VideoPlaybackSession(assetID: route.selectedAsset.id, revision: route.selectedAsset.thumbnailRevision)
            : nil)
        _openingIsActive = State(initialValue: opensFromSource)
        _openingProgress = State(initialValue: opensFromSource ? 0 : 1)
    }

    var body: some View {
        viewerLifecycle
    }

    /// 几何/手势主体单独确定opaque返回类型，不让外层弹层与事件修饰链一起进入同次类型推断。
    /// 只拆计算边界，不增加View容器或状态所有者，所有尺寸和State仍在本实例实时读取。
    private var viewerGeometry: some View {
        GeometryReader { safeGeometry in
            GeometryReader { fullGeometry in
                let infoProgress = isMemoryViewer ? 0 : infoPresentationProgress
                let safeFrame = safeGeometry.frame(in: .global)
                let fullFrame = fullGeometry.frame(in: .global)
                let isLandscape = fullGeometry.size.width > fullGeometry.size.height
                let safeInsets = resolvedSafeAreaInsets(
                    safeGeometry: safeGeometry,
                    safeFrame: safeFrame,
                    fullFrame: fullFrame
                )
                let fullRect = CGRect(origin: .zero, size: fullGeometry.size)
                let previewTargetPixels = MediaPixelSize(
                    width: Int(max(1, fullGeometry.size.width * displayScale)),
                    height: Int(max(1, fullGeometry.size.height * displayScale))
                )
                let safeRect = CGRect(
                    x: safeInsets.leading,
                    y: safeInsets.top,
                    width: max(1, fullGeometry.size.width - safeInsets.leading - safeInsets.trailing),
                    height: max(1, fullGeometry.size.height - safeInsets.top - safeInsets.bottom)
                )
                let dismissalScale = AssetViewerDismissalGeometry.scale(
                    translationHeight: dismissalDragTranslation.height,
                    viewportHeight: fullGeometry.size.height
                )
                let activeDismissalScale = dismissalLandingScale ?? dismissalScale
                let activeDismissalTranslation = dismissalLandingTranslation
                    ?? dismissalDragTranslation
                let dismissalAnchor = AssetViewerDismissalGeometry.anchor(
                    startLocation: dismissalDragStartLocation,
                    viewportSize: fullGeometry.size
                )
                let shownInfoBottomInset = controlHitSize + infoGap
                let uiSafeAreaInsets = UIEdgeInsets(
                    top: safeInsets.top,
                    left: safeInsets.leading,
                    bottom: safeInsets.bottom,
                    right: safeInsets.trailing
                )
                let localTabBarTop = tabBarTop > 0
                    ? tabBarTop - fullFrame.minY
                    : 0
                let memorySourceFrame = isMemoryViewer
                    ? dismissalTarget(route.selectedAsset.id).map {
                        $0.imageFrame.offsetBy(dx: -fullFrame.minX, dy: -fullFrame.minY)
                    }
                    : nil
                let localizedMemoryRowFrame = isMemoryViewer
                    ? memoryRowFrame?.offsetBy(dx: -fullFrame.minX, dy: -fullFrame.minY)
                    : nil
                let memoryRowBottom = localizedMemoryRowFrame?.maxY ?? memorySourceFrame?.maxY ?? 0
                let memoryPanelRect = isMemoryViewer
                    ? AssetViewerMemoryGeometry.panelRect(
                        viewportSize: fullGeometry.size,
                        safeAreaInsets: uiSafeAreaInsets,
                        bottomNavigationTop: localTabBarTop,
                        memoryRowBottom: memoryRowBottom,
                        isPad: UIDevice.current.userInterfaceIdiom == .pad
                    )
                    : nil
                let memoryChromeTopInset = memoryPanelRect.map {
                    max(0, $0.minY - safeRect.minY + 8)
                } ?? 8
                let fittedViewerRect = isMemoryViewer
                    ? AssetViewerMemoryGeometry.mediaRect(
                        viewportSize: fullGeometry.size,
                        safeAreaInsets: uiSafeAreaInsets,
                        bottomNavigationTop: localTabBarTop,
                        memoryRowBottom: memoryRowBottom,
                        isPad: UIDevice.current.userInterfaceIdiom == .pad
                    )
                    : (session.isVideoPlayback && isLandscape
                        ? AssetViewerMediaGeometry.landscapeVideoInfoRect(
                            viewportSize: fullGeometry.size,
                            safeAreaInsets: uiSafeAreaInsets,
                            infoProgress: infoProgress,
                            topChromeHeight: topChromeHeight
                        )
                        : AssetViewerMediaGeometry.mediaRect(
                            viewportSize: fullGeometry.size,
                            safeAreaInsets: uiSafeAreaInsets,
                            infoProgress: infoProgress,
                            topChromeHeight: topChromeHeight,
                            shownInfoBottomInset: shownInfoBottomInset
                        ))
                let viewerRect = dismissalViewerRect ?? fittedViewerRect
                let selectedMediaRect = videoPlaybackSession?.isPanorama == true && !showsInfo ? viewerRect : selectedMediaRect(
                    in: viewerRect,
                    infoProgress: infoProgress,
                    isLandscape: isLandscape
                )
                let dismissalImageRect = selectedRenderedImageRect(in: selectedMediaRect)
                // Opening uses the tapped cell's geometry before UIKit presents
                // the cover. Return geometry is still measured at dismissal.
                let openingTarget = openingIsActive
                    ? (openingReturnTarget ?? sourceTarget ?? dismissalTarget(route.selectedAsset.id)) : nil
                let openingTransform = openingTarget.map { target in
                    AssetViewerDismissalGeometry.landingTransform(
                        imageRect: dismissalImageRect,
                        targetRect: target.imageFrame.offsetBy(
                            dx: -fullFrame.minX,
                            dy: -fullFrame.minY
                        ),
                        viewportSize: fullGeometry.size,
                        anchor: .center,
                        fillsTarget: target.fillsFrame
                    )
                }
                let isOpening = openingTransform != nil && (!isDismissing || returnsThroughOpening)
                let openingRemainder = isOpening ? 1 - openingProgress : 0
                let openingClipTarget = isOpening && openingTarget?.fillsFrame == true
                    ? openingTarget?.imageFrame.offsetBy(
                        dx: -fullFrame.minX,
                        dy: -fullFrame.minY
                    ) : nil
                let isolatesDismissalAsset = isOpening
                    || isDismissalInteractionActive || isDismissing
                let dismissalMaskRect = isolatesDismissalAsset
                    ? AssetViewerDismissalGeometry.croppedImageRect(
                        dismissalImageRect,
                        targetSize: isDismissing ? dismissalCropTargetSize : nil,
                        progress: dismissalCropProgress
                    ) : fullRect
                let openingScale = 1 + ((openingTransform?.scale ?? 1) - 1) * openingRemainder
                let openingTranslation = CGSize(
                    width: (openingTransform?.translation.width ?? 0) * openingRemainder,
                    height: (openingTransform?.translation.height ?? 0) * openingRemainder
                )
                let openingCornerRadius = (openingTarget?.cornerRadius ?? 0)
                    / max(openingTransform?.scale ?? 1, 0.04) * openingRemainder
                let openingDragTranslation = reduceMotion ? .zero : openingDrag.translation
                let openingDragScale = AssetViewerDismissalGeometry.scale(
                    translationHeight: openingDragTranslation.height, viewportHeight: fullRect.height
                )
                let isDraggingOrLanding = isDismissalInteractionActive || isLandingDismissal
                let usesNativeDismissal = nativeDismissalTransitionActive && !isOpening
                let viewerMaskRect = usesNativeDismissal ? fullRect : dismissalMaskRect
                let memoryPanelOpeningTransform = memoryPanelRect.map { panelRect in
                    guard isOpening, let memorySourceFrame else {
                        return (scale: CGSize(width: 1, height: 1), translation: CGSize.zero)
                    }
                    return AssetViewerMemoryGeometry.openingTransform(
                        from: memorySourceFrame,
                        to: panelRect,
                        progress: openingProgress
                    )
                }
                ZStack {
                    if !isMemoryViewer {
                        AssetViewerBackdrop(videoRect: session.isVideoPlayback ? selectedMediaRect : nil)
                            .modifier(AssetViewerTransitionOpacity(value: usesNativeDismissal
                                    ? 0
                                    : (isOpening ? openingProgress : dismissalBackdropOpacity)))
                            .modifier(AssetViewerTransitionOpacity(value: isOpening ? dismissalBackdropOpacity : 1))
                    }
                    if isMemoryViewer {
                        if let memoryPanelRect {
                            memoryOutsideDismissalLayer(
                                viewportRect: fullRect,
                                panelRect: memoryPanelRect,
                                memoryRowFrame: localizedMemoryRowFrame ?? memorySourceFrame,
                                bottomNavigationTop: localTabBarTop,
                                viewportOrigin: fullFrame.origin,
                                mediaRect: selectedMediaRect
                            )

                            Color.clear
                                .frame(
                                    width: memoryPanelRect.width,
                                    height: memoryPanelRect.height
                                )
                                .glassEffect(
                                    .regular,
                                    in: .rect(cornerRadius: DesignMetrics.defaultCornerRadius)
                                )
                                .position(
                                    x: memoryPanelRect.midX,
                                    y: memoryPanelRect.midY
                                )
                                .scaleEffect(
                                    x: memoryPanelOpeningTransform?.scale.width ?? 1,
                                    y: memoryPanelOpeningTransform?.scale.height ?? 1
                                )
                                .offset(memoryPanelOpeningTransform?.translation ?? .zero)
                                .opacity(isDismissalInteractionActive || isDismissing ? 0 : 1)
                        }
                    }
                    viewerContent(
                        pageSize: fullGeometry.size,
                        viewportOrigin: fullFrame.origin,
                        safeAreaInsets: safeInsets,
                        viewerRect: viewerRect,
                        requestSize: fullGeometry.size,
                        isLandscape: isLandscape,
                        infoProgress: infoProgress,
                        selectedMediaRect: selectedMediaRect,
                        showsMediaBackground: !isolatesDismissalAsset
                    )
                    .contentShape(AssetViewerInteractionShape(
                        rect: isMemoryViewer ? memoryPanelRect : nil
                    ))
                    .mask {
                        AssetViewerTransitionRoundedMask(
                            cornerRadius: usesNativeDismissal
                                ? 0
                                : (isOpening
                                    ? openingCornerRadius : dismissalLandingCornerRadius)
                        )
                        .frame(
                            width: viewerMaskRect.width,
                            height: viewerMaskRect.height
                        )
                        .position(
                            x: viewerMaskRect.midX,
                            y: viewerMaskRect.midY
                        )
                        .animation(.easeOut(duration: 0.14), value: dismissalCropProgress)
                    }
                    .scaleEffect(
                        !usesNativeDismissal && !isOpening && isDraggingOrLanding && !reduceMotion
                            ? activeDismissalScale : openingScale,
                        anchor: isOpening || usesNativeDismissal ? .center : dismissalAnchor
                    )
                    .offset(
                        !usesNativeDismissal && !isOpening && isDraggingOrLanding && !reduceMotion
                            ? activeDismissalTranslation : openingTranslation
                    )
                    .clipShape(AssetViewerTransitionClipShape(
                        target: openingClipTarget ?? fullRect,
                        progress: openingClipTarget == nil ? 0 : openingRemainder
                    ))
                    .scaleEffect(openingDragScale)
                    .offset(openingDragTranslation)
                    .modifier(AssetViewerReturnSourceOffset(source: returnSource))
                    .opacity(
                        (usesNativeDismissal ? 0 : dismissalAssetOpacity)
                            * (isMemoryViewer ? memoryContentOpacity * memoryWrapOpacity : 1)
                    )

                    if isOpening, !isMemoryViewer, !reduceMotion,
                       let asset = session.selectedAsset,
                       TimelineAssetOverlay.isVisible(for: asset, savedToPhotos: media.exports.saved(asset), isDownloading: media.exports.isDownloading(asset)), let openingTarget
                    {
                        AssetViewerOpeningAssetOverlay(
                            asset: asset,
                            sourceRect: openingTarget.imageFrame.offsetBy(dx: -fullFrame.minX, dy: -fullFrame.minY),
                            destinationRect: dismissalImageRect,
                            progress: openingProgress,
                            savedToPhotos: media.exports.saved(asset),
                            isDownloading: media.exports.isDownloading(asset)
                        )
                        .scaleEffect(openingDragScale)
                        .offset(openingDragTranslation)
                        .modifier(AssetViewerReturnSourceOffset(source: returnSource))
                    }

                    if !isOpening, !isDismissing, let asset = session.selectedAsset {
                        MediaExportProgressBadge(assetID: asset.id, exports: media.exports)
                            .padding(12)
                            .frame(width: dismissalImageRect.width, height: dismissalImageRect.height, alignment: .bottomTrailing)
                            .position(x: dismissalImageRect.midX, y: dismissalImageRect.midY)
                            .zIndex(3)
                    }

                    // Show loading feedback throughout opening. Keep the lightweight overlay
                    // outside the poster's opening crop/scale and the deferred AVKit mount.
                    if let videoPlaybackSession,
                       videoPlaybackSession.assetID == session.selectedAssetID
                    {
                        videoPreparationOverlay(
                            session: videoPlaybackSession,
                            mediaRect: selectedMediaRect,
                            isVisible: !isDismissalInteractionActive && !isDismissing && !usesNativeDismissal
                        )
                        .environment(\.colorScheme, .dark)
                        .opacity(isMemoryViewer ? memoryContentOpacity * memoryWrapOpacity : 1)
                    }

                    AssetViewerTrackedNativeDismissalSurface(
                        controller: nativeDismissalController,
                        source: returnSource
                    )
                    .frame(width: fullRect.width, height: fullRect.height)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .zIndex(2)
                    chrome(
                        infoProgress: infoProgress,
                        viewportSize: fullGeometry.size,
                        viewportOrigin: fullFrame.origin,
                        mediaRect: selectedMediaRect,
                        memoryPanelRect: memoryPanelRect,
                        memoryChromeTopInset: memoryChromeTopInset
                    )
                    .frame(width: safeRect.width, height: safeRect.height)
                    .position(x: safeRect.midX, y: safeRect.midY)
                    .zIndex(1)
                    .modifier(AssetViewerTransitionOpacity(value: (isOpening
                            ? openingProgress * (chromeVisible ? 1 : 0)
                            : (isolatesDismissalAsset ? 0 : (chromeVisible ? 1 : 0)))
                        * (isMemoryViewer ? memoryContentOpacity : 1)))
                    .modifier(AssetViewerTransitionOpacity(value: isOpening ? dismissalBackdropOpacity : 1))
                    .allowsHitTesting((!isolatesDismissalAsset || (isOpening && openingInputReady && !isDismissing && !isDismissalInteractionActive)) && (chromeVisible || showsInfo))
                    .accessibilityHidden((isolatesDismissalAsset && !(isOpening && openingInputReady && !isDismissing && !isDismissalInteractionActive)) || (!chromeVisible && !showsInfo))
                }
                .contentShape(isMemoryViewer
                    ? AssetViewerMemoryInteractionShape(
                        viewportRect: fullRect,
                        panelRect: memoryPanelRect ?? fullRect,
                        memoryRowFrame: localizedMemoryRowFrame ?? memorySourceFrame,
                        bottomNavigationTop: localTabBarTop
                    )
                    : AssetViewerMemoryInteractionShape(
                        viewportRect: fullRect,
                        panelRect: fullRect,
                        memoryRowFrame: nil,
                        bottomNavigationTop: fullRect.maxY
                    ))
                .simultaneousGesture(
                    verticalViewerGesture(
                        viewportSize: fullRect.size,
                        viewportOrigin: fullFrame.origin,
                        viewerRect: viewerRect,
                        mediaRect: selectedMediaRect
                    )
                )
                .nativeEdgeBack(active: !isDismissing, canBegin: !openingIsActive && !isDismissalInteractionActive
                    && zoomedAssetID == nil && !videoRoutePickerPresented, priority: 400)
                { event in
                    viewerEdgeBack(event, viewportSize: fullRect.size, viewportOrigin: fullFrame.origin,
                                   viewerRect: viewerRect, mediaRect: selectedMediaRect)
                }
                .onAppear {
                    #if DEBUG
                        LiveDeviceAcceptanceProbe.current?.detailMounted(.init(
                            id: mediaViewerID,
                            toggle: { mediaTapped() },
                            drag: { translation in
                                verticalDragChanged(translation: translation, startLocation: CGPoint(x: selectedMediaRect.midX, y: selectedMediaRect.midY),
                                                    viewportSize: fullRect.size, viewportOrigin: fullFrame.origin,
                                                    viewerRect: viewerRect, mediaRect: selectedMediaRect)
                                return nativeDismissalController.isActive
                            },
                            cancel: { cancelInterruptedVerticalGesture() },
                            dragEnded: { translation, predicted in
                                verticalDragEnded(translation: translation, predictedEndTranslation: predicted,
                                                  startLocation: CGPoint(x: selectedMediaRect.midX, y: selectedMediaRect.midY),
                                                  viewportSize: fullRect.size, viewportOrigin: fullFrame.origin,
                                                  viewerRect: viewerRect, mediaRect: selectedMediaRect)
                            },
                            interactionSettled: {
                                verticalDragRoute == nil && viewerDragAxis == nil && !openingDrag.isActive
                                    && infoDragTranslation == 0 && !isDismissalInteractionActive
                                    && !nativeDismissalController.isActive
                            },
                            infoSwipe: { translation, predicted in
                                let start = CGPoint(x: selectedMediaRect.midX, y: selectedMediaRect.midY)
                                verticalDragChanged(translation: CGSize(width: 0, height: translation), startLocation: start,
                                                    viewportSize: fullRect.size, viewportOrigin: fullFrame.origin,
                                                    viewerRect: viewerRect, mediaRect: selectedMediaRect)
                                verticalDragEnded(translation: CGSize(width: 0, height: translation),
                                                  predictedEndTranslation: CGSize(width: 0, height: predicted), startLocation: start,
                                                  viewportSize: fullRect.size, viewportOrigin: fullFrame.origin,
                                                  viewerRect: viewerRect, mediaRect: selectedMediaRect)
                                return showsInfo
                            },
                            infoVisible: { showsInfo },
                            infoContentReady: { selectedAssetDetail != nil },
                            close: { completeDragDismissal(viewportSize: fullRect.size, viewportOrigin: fullFrame.origin, mediaRect: selectedMediaRect) }
                        ))
                    #endif
                }
                .onChange(of: openingIsActive) { _, active in
                    #if DEBUG
                        if !active {
                            LiveDeviceAcceptanceProbe.current?.detailOpeningFinished(id: mediaViewerID)
                        }
                    #endif
                }
                .onChange(of: dismissalRequest) {
                    guard isMemoryViewer else { return }
                    completeDragDismissal(
                        viewportSize: fullRect.size,
                        viewportOrigin: fullFrame.origin,
                        mediaRect: selectedMediaRect
                    )
                }
                .task(id: previewTargetPixels) {
                    viewerPreviewTargetPixels = previewTargetPixels
                    updateViewerPrefetch()
                }
            }
            .ignoresSafeArea(.container, edges: .all)
        }
    }

    /// 在同一几何主体上依原顺序附加外观、系统栏与管理sheet，绑定仍指向本实例的State。
    private var viewerPresentation: some View {
        viewerGeometry
            .foregroundStyle(.primary)
            .modifier(AssetViewerStatusBarVisibilityModifier(hidden: shouldHideStatusBar))
            .presentationBackground(.clear)
            .interactiveDismissDisabled(true)
            .toolbar(.hidden, for: .navigationBar)
            .navigationBarBackButtonHidden(true)
            .sheet(isPresented: $showsManagement) {
                if let asset = session.selectedAsset {
                    AssetManagementView(assetID: asset.id, controller: media.management, media: media,
                                        previewRevision: asset.thumbnailRevision, editsChanged: { refreshFromServer(afterEdit: true) })
                    {
                        refreshedDetailAssetIDs.remove(asset.id)
                        Task { await loadAssetDetail(asset.id) }
                        refreshFromServer(afterEdit: false)
                    }
                }
            }
            .alert("Couldn’t update favorite", isPresented: Binding(get: { favorite.error != nil }, set: {
                if !$0 {
                    favorite.error = nil
                }
            })) {
                Button("OK", role: .cancel) { favorite.error = nil }
            } message: { Text(L10n.string(favorite.error ?? "")) }
    }

    /// 原有启动、视频、地点与详情任务保持修饰顺序和task身份；返回类型与主体/观察器分开推断。
    private static func originalVideoBitrate(asset: TimelineAssetSummary, detail: AssetDetail) -> Double? {
        guard let bytes = detail.fileSizeBytes, bytes > 0,
              let milliseconds = asset.durationMilliseconds, milliseconds > 0 else { return nil }
        return Double(bytes) * 8000 / Double(milliseconds)
    }

    private var videoConnectionContext: ViewerVideoConnectionContext {
        .init(login: media.playbackSessionGeneration, route: media.management.generation,
              scope: media.scope, endpoint: media.activeAPIURL)
    }

    private var viewerPlaybackLoading: some View {
        viewerPresentation
            .task {
                await session.start()
                updateViewerPrefetch()
                resetMemoryAutoRotation()
            }
            // 同一资产在端点退休后会创建新会话；对象身份确保重新准备并取消旧任务。
            .task(id: openingBlocksInput ? nil : videoPlaybackSession.map { ObjectIdentifier($0) }) {
                guard !openingBlocksInput, !isDismissing, playbackOwnerSession == media.playbackSessionGeneration,
                      let videoPlaybackSession else { return }
                let expectedContext = videoConnectionContext
                updateVideoNowPlayingTitle()
                seedVideoNowPlayingArtwork()
                // 先读取只读详情确认 INSV 身份；详情失败时禁止猜测为普通鱼眼视频。
                await loadAssetDetail(videoPlaybackSession.assetID)
                guard !Task.isCancelled, self.videoPlaybackSession === videoPlaybackSession,
                      videoConnectionContext == expectedContext, playbackOwnerSession == expectedContext.login,
                      session.selectedAssetID == videoPlaybackSession.assetID,
                      let detail = selectedAssetDetail
                else {
                    if !Task.isCancelled {
                        videoPlaybackSession.sourceMetadataFailed()
                    }
                    return
                }
                guard let selected = session.selectedAsset else { return }
                let kind = await media.panoramaVideoKind(for: selected, filename: detail.originalFileName)
                guard !Task.isCancelled, self.videoPlaybackSession === videoPlaybackSession,
                      videoConnectionContext == expectedContext, playbackOwnerSession == expectedContext.login,
                      session.selectedAssetID == videoPlaybackSession.assetID else { return }
                videoPlaybackSession.configurePanorama(kind, originalBitrate: Self.originalVideoBitrate(asset: selected, detail: detail))
                // INSV/全景重建后保持暂停，必须重新显式播放，不能因地址恢复自动POST生成窗口。
                await videoPlaybackSession.prepare(using: media, autoplay: !videoPlaybackSession.isPanorama && videoPreparationAutoplay)
            }
    }

    /// 将播放准备与其余加载修饰符分开推断，保留原任务的顺序与取消身份。
    private var viewerLoading: some View {
        viewerPlaybackLoading
            .task(id: "\(session.selectedAssetID)|\(session.selectedAsset?.thumbnailRevision.timeIntervalSinceReferenceDate ?? 0)|\(openingIsActive)|\(isDismissing)") {
                guard !openingIsActive, !isDismissing, let asset = session.selectedAsset, asset.mediaKind != .video else { return }
                // 只升级当前停留的单张图片；快速翻页取消，不让相邻预取下载原片。
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard !Task.isCancelled, !isDismissing, session.selectedAssetID == asset.id,
                      fullResolutionRequestIDs[asset.id] == nil else { return }
                requestFullResolution(for: asset.id)
            }
            .onChange(of: media.videoNetworkRevision) { _, _ in
                videoPlaybackSession?.videoNetworkConditionsChanged(using: media)
            }
            .onChange(of: selectedAssetDetail) {
                updateVideoNowPlayingTitle()
            }
            .task(id: "\(session.selectedAssetID)|\(media.management.generation)|\(openingIsActive)") {
                guard !openingIsActive, !isDismissing, let asset = session.selectedAsset else { return }
                await favorite.refresh(asset, manager: media.management, local: media.savedPhotosLibrary)
            }
            .onChange(of: videoConnectionContext) { old, current in
                favorite.reset()
                let previous = videoPlaybackSession
                let ordinaryAutoplay = previous.map { !$0.isPanorama && ($0.isPlaybackIntended || $0.phase == .failed(.connectionRequired)) } ?? true
                previous?.close()
                videoPlaybackSession = nil
                // 相同URL也可能换了路由代际；仅同一登录会话可以重建，绝不拿旧账号详情开新播放。
                guard old.login == current.login, old.scope == current.scope,
                      playbackOwnerSession == current.login, !isDismissing else { return }
                syncVideoPlaybackSession(ordinaryAutoplay: ordinaryAutoplay)
            }
            .task(id: PlaceLoadRequest(assetID: session.selectedAssetID,
                                       coordinate: selectedPlaceCoordinate,
                                       revision: locations?.revision ?? 0,
                                       dismissing: isDismissing))
            {
                if selectedPlaceAssetID != session.selectedAssetID || selectedPlaceGPS != selectedPlaceCoordinate || selectedPlaceScope != locations?.namespace {
                    selectedPlace = nil
                    selectedPlaceAssetID = nil
                }
                guard media.savedPhotosLibrary == nil, !isDismissing, let coordinate = selectedPlaceCoordinate, let locations else { return }
                let assetID = session.selectedAssetID
                let revision = locations.revision
                do {
                    let place = try await locations.resolve(coordinate, assetID: assetID)
                    guard !Task.isCancelled, !isDismissing, session.selectedAssetID == assetID,
                          locations.revision == revision else { return }
                    selectedPlace = place
                    selectedPlaceAssetID = assetID
                    selectedPlaceGPS = coordinate
                    selectedPlaceScope = locations.namespace
                } catch { /* Keep the existing complete locality fallback. */ }
            }
            .onChange(of: viewerPreviewTargetPixels) {
                seedVideoNowPlayingArtwork()
            }
            .onChange(of: videoPlaybackSession?.generation) { _, _ in
                videoFirstFrameReady = false
                chromeVisible = true
            }
            .onChange(of: videoPlaybackSession?.phase) { _, phase in
                guard case .failed = phase else { return }
                withAnimation(chromeAnimation) {
                    chromeVisible = true
                }
            }
            // A distinct nil opening key cancels reads and becomes the real key
            // when opening settles, including reduced-motion/no-source openings.
            .task(id: openingIsActive ? nil : AssetDetailLoadRequest(
                assetID: session.selectedAssetID,
                includesNeighbors: showsInfo
            )) {
                guard !openingIsActive else { return }
                await loadSelectedAssetDetail()
            }
            .task(id: openingIsActive ? nil : AssetDetailCacheWindowRequest(
                assetIDs: pagerWindowAssets.map(\.id)
            )) {
                guard !openingIsActive else { return }
                await preloadCachedAssetDetails(pagerWindowAssets.map(\.id))
            }
    }

    /// 选择/路由/手势的观察器继续包在读取任务之外；不缓存旧State值，不改变回调时机或取消条件。
    private var viewerObservation: some View {
        viewerLoading
            .onChange(of: session.selectedAssetID) { _, newAssetID in
                viewerRefresh.cancel()
                interactiveMapFrame = nil
                infoScrollDismissalBlocked = false
                logMemoryPlayback("selection")
                videoFirstFrameReady = false
                chromeVisible = true
                syncVideoPlaybackSession()
                nativeDismissalController.reset()
                nativeDismissalTransitionActive = false
                zoomedAssetID = nil
                livePhotoPlaybackAssetID = nil
                memoryAssetPressActive = false
                updateViewerPrefetch()
                if pagerPosition != newAssetID {
                    pagerPosition = newAssetID
                }
                if !pagerWindowAssets.contains(where: { $0.id == newAssetID }) {
                    pagerWindowCenterID = newAssetID
                }
                resetMemoryAutoRotation()
            }
            .onChange(of: showsInfo) { _, shown in
                if !shown {
                    infoScrollDismissalBlocked = false
                    interactiveMapFrame = nil
                }
            }
            .onChange(of: locations?.namespace) { _, _ in interactiveMapFrame = nil }
            .onChange(of: media.management.generation) { _, _ in viewerRefresh.cancel() }
            .onChange(of: isDismissing) {
                _, value in if value {
                    viewerRefresh.cancel()
                }
            }
            .onChange(of: route.id) { _, _ in
                replaceMemoryRoute()
            }
            .onChange(of: verticalDragIsActive) { _, active in
                if !active {
                    cancelInterruptedVerticalGesture()
                }
            }
    }

    /// 最外层生命周期和辅助功能观察保持原位置；通过some View边界避免整条泛型链超出编译预算。
    private var viewerLifecycle: some View {
        viewerObservation
            .onAppear {
                #if DEBUG
                    ViewerOpeningDiagnostics.mark(.viewerAppeared, token: openingDiagnosticsToken)
                #endif
                media.beginViewerSession(id: mediaViewerID)
                logMemoryPlayback("appear")
                visibilityChanged(true)
                beginOpeningAnimation()
            }
            .onDisappear {
                viewerDidDisappear()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    viewerRefresh.cancel()
                    cancelInterruptedVerticalGesture()
                }
                guard !isDismissing else { return }
                if phase == .active {
                    if let videoPlaybackSession {
                        Task { @MainActor in
                            await videoPlaybackSession.resumeFromSuspension()
                            resumeVideoAfterCancelledDismissalIfNeeded()
                        }
                    }
                    resumeMemoryAutoRotation()
                } else {
                    // AVKit owns background pause versus automatic Picture in
                    // Picture. Pausing at .inactive would cancel the Home gesture's
                    // PiP handoff before AVKit can start it.
                    if phase == .background {
                        videoPlaybackSession?.sceneDidEnterBackground()
                    }
                    pauseMemoryAutoRotation()
                }
            }
            .onChange(of: reduceMotion) {
                resetMemoryAutoRotation()
            }
            .onChange(of: voiceOverEnabled) {
                resetMemoryAutoRotation()
            }
    }

    /// 宿主实际消失时按原顺序收尾；在长SwiftUI表达式外确定数组类型，不改变状态所有权或视图identity。
    /// 原片列表在调用时从实时session/ID字典读取，先固定再取消其余任务，不能捕获构建body时的旧快照。
    private func viewerDidDisappear() {
        #if DEBUG
            LiveDeviceAcceptanceProbe.current?.detailDisappeared(id: mediaViewerID)
        #endif
        viewerRefresh.cancel()
        interactiveMapFrame = nil
        returnSource?.stop()
        logMemoryPlayback("disappear")
        videoPlaybackSession?.close()
        openingTask?.cancel()
        openingGeneration += 1
        dismissalLandingTask?.cancel()
        dismissalThumbnailRevealTask?.cancel()
        nativeDismissalController.reset()
        var requestedFullSizeAssets: [TimelineAssetSummary] = []
        for asset in session.assets where fullResolutionRequestIDs[asset.id] != nil {
            requestedFullSizeAssets.append(asset)
        }
        neighborLoadTask?.cancel()
        pagerSelectionTask?.cancel()
        memoryAutoAdvanceTask?.cancel()
        memoryWrapTask?.cancel()
        memoryAutoStartedAt = nil
        livePhotoPlaybackAssetID = nil
        livePhotoSoundEnabled = false
        visibilityChanged(false)
        returningTimelineThumbnailChanged(nil)
        media.endViewerSession(id: mediaViewerID, originalAssets: requestedFullSizeAssets)
    }

    private func viewerContent(
        pageSize: CGSize,
        viewportOrigin: CGPoint,
        safeAreaInsets: EdgeInsets,
        viewerRect: CGRect,
        requestSize: CGSize,
        isLandscape: Bool,
        infoProgress: CGFloat,
        selectedMediaRect: CGRect,
        showsMediaBackground: Bool
    ) -> some View {
        ZStack {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(pagerWindowAssets) { asset in
                        viewerPage(
                            asset: asset,
                            pageSize: pageSize,
                            viewerRect: viewerRect,
                            requestSize: requestSize,
                            isLandscape: isLandscape,
                            infoProgress: infoProgress,
                            showsMediaBackground: showsMediaBackground
                        )
                        .frame(width: pageSize.width, height: pageSize.height)
                        .clipped()
                        .id(asset.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $pagerPosition)
            .scrollDisabled(
                (videoPlaybackSession?.isPanorama == true && videoFirstFrameReady && !showsInfo)
                    || !session.allowsHorizontalPaging
                    || zoomedAssetID == session.selectedAssetID
                    || isDismissalInteractionActive || openingBlocksInput
                    || viewerDragAxis == .vertical
            )
            .onChange(of: pagerPosition) { _, assetID in
                logMemoryPlayback("position")
                schedulePagerSelectionSync(assetID)
            }
            .onScrollPhaseChange { _, phase in
                pagerPhase = phase
                logMemoryPlayback("scroll-phase")
                if phase == .idle {
                    if isMemoryViewer,
                       let assetID = pagerPosition,
                       assetID == session.selectedAssetID
                    {
                        recenterPagerWindowIfNeeded(on: assetID)
                    }
                    schedulePagerSelectionSync(pagerPosition)
                    resumeMemoryAutoRotation()
                } else {
                    pagerSelectionTask?.cancel()
                    pauseMemoryAutoRotation()
                }
            }
            .simultaneousGesture(memoryAssetInteractionGesture(mediaRect: selectedMediaRect))

            if let videoPlaybackSession,
               videoPlaybackSession.assetID == session.selectedAssetID,
               !openingIsActive
            {
                ViewerVideoSurface(
                    session: videoPlaybackSession,
                    readyForDisplayChanged: videoReadyForDisplayChanged
                )
                .frame(
                    width: selectedMediaRect.width,
                    height: selectedMediaRect.height
                )
                .position(
                    x: selectedMediaRect.midX,
                    y: selectedMediaRect.midY
                )
                .opacity(
                    videoFirstFrameReady && showsMediaBackground
                        ? 1 : 0
                )
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: 0.18),
                    value: videoFirstFrameReady && showsMediaBackground
                )
                .allowsHitTesting(
                    false
                )
                .accessibilityHidden(!videoFirstFrameReady || !showsMediaBackground)

                if videoFirstFrameReady, showsMediaBackground {
                    ViewerVideoControls(
                        session: videoPlaybackSession,
                        isVisible: $videoControlsVisible,
                        showsCloseButton: !showsInfo,
                        compactLandscape: isLandscape
                            && UIDevice.current.userInterfaceIdiom == .phone,
                        safeAreaInsets: EdgeInsets(
                            top: max(0, safeAreaInsets.top - selectedMediaRect.minY),
                            leading: max(0, safeAreaInsets.leading - selectedMediaRect.minX),
                            bottom: max(
                                0,
                                safeAreaInsets.bottom
                                    - (pageSize.height - selectedMediaRect.maxY)
                            ),
                            trailing: max(
                                0,
                                selectedMediaRect.maxX
                                    - (pageSize.width - safeAreaInsets.trailing)
                            )
                        ),
                        close: {
                            pauseVideoForDismissalIfNeeded()
                            completeDragDismissal(
                                viewportSize: pageSize,
                                viewportOrigin: viewportOrigin,
                                mediaRect: selectedMediaRect
                            )
                        },
                        visibilityChanged: videoControlVisibilityChanged,
                        routePresentationChanged: videoRoutePresentationChanged,
                        showInfo: { setInfoVisible(true) }
                    )
                    .environment(\.colorScheme, .dark)
                    .frame(
                        width: selectedMediaRect.width,
                        height: selectedMediaRect.height
                    )
                    .position(
                        x: selectedMediaRect.midX,
                        y: selectedMediaRect.midY
                    )
                }
            }
        }
    }

    private func viewerPage(
        asset: TimelineAssetSummary,
        pageSize: CGSize,
        viewerRect: CGRect,
        requestSize: CGSize,
        isLandscape: Bool,
        infoProgress: CGFloat,
        showsMediaBackground: Bool
    ) -> some View {
        let animatesFitChanges = AssetViewerMediaGeometry.animatesFitChanges(
            infoDragTranslation: infoDragTranslation
        )
        let mapScope = locations?.namespace
        let targetInfoWidth = viewerRect.width / 2
        let infoWidth = targetInfoWidth * infoProgress
        let maxInfoHeight = max(0, viewerRect.height - 220 - infoGap)
        let selectedInfoContentHeight = infoContentHeight(for: session.selectedAssetID)
        let targetInfoHeight = min(maxInfoHeight, selectedInfoContentHeight)
        let infoHeight = targetInfoHeight * infoProgress
        // Keep the original metadata position, but let its scroll content extend
        // behind the floating bottom controls so the appended map can peek out.
        let mapUnderlap = selectedPlaceCoordinate != nil ? max(0, pageSize.height - viewerRect.maxY) : 0
        let portraitInfoViewportHeight = targetInfoHeight + mapUnderlap
        let portraitInfoVisibleHeight = infoHeight + mapUnderlap * infoProgress
        let gap = infoGap * infoProgress
        let portraitMediaHeight = max(220, viewerRect.height - infoHeight - gap)
        let mediaRect = isLandscape
            ? CGRect(
                x: viewerRect.minX,
                y: viewerRect.minY,
                width: viewerRect.width - infoWidth,
                height: viewerRect.height
            )
            : CGRect(
                x: viewerRect.minX,
                y: viewerRect.minY,
                width: viewerRect.width,
                height: portraitMediaHeight
            )

        return ZStack {
            mediaPage(
                asset: asset,
                requestSize: requestSize,
                mediaRect: mediaRect,
                animatesFitChanges: animatesFitChanges,
                showsBackground: showsMediaBackground,
                usesInsetStage: isMemoryViewer
            )
            .frame(width: pageSize.width, height: pageSize.height)

            // A clipped zero-size panel still lays out its full inner content.
            // Mount only while Info has a nonzero presentation target; saved heights
            // and the surrounding media geometry remain available when closed.
            if isLandscape, infoProgress > 0 {
                ZStack(alignment: .leading) {
                    AssetViewerInfoView(
                        state: detailState(for: asset.id),
                        renderedImageMetadata: renderedImageMetadataForInfo(for: asset),
                        videoPlaybackMetadata: videoPlaybackMetadata(for: asset),
                        fullResolutionState: fullResolutionState(for: asset),
                        anchorsContentToBottom: true,
                        contentHeightChanged: { updateInfoContentHeight($0, for: asset.id) },
                        retry: { retryDetail(for: asset.id) },
                        loadFullResolution: { requestFullResolution(for: asset.id) },
                        storagePresence: AnyView(AssetStoragePresenceView(media: media, asset: asset)),
                        mediaReadOrigin: media.mediaReadOrigin(assetID: asset.id, revision: asset.thumbnailRevision)
                            ?? (media.savedPhotosLibrary != nil ? .devicePhotos : .immichResource),
                        place: asset.id == session.selectedAssetID ? currentPlace : nil,
                        showsMap: showsInfo && !openingIsActive,
                        mapViewportSize: CGSize(width: infoWidth, height: viewerRect.height),
                        mapIsSelected: asset.id == session.selectedAssetID,
                        mapInteractionEnabled: asset.id == session.selectedAssetID && pagerPhase == .idle && infoProgress >= 0.99 && !isDismissing,
                        mapInteractionRegionChanged: { frame in
                            guard asset.id == session.selectedAssetID, mapScope == locations?.namespace else { return }
                            if interactiveMapFrame != frame {
                                interactiveMapFrame = frame
                            }
                        },
                        scrollDismissalBlockedChanged: { blocked in
                            guard asset.id == session.selectedAssetID else { return }
                            infoScrollDismissalBlocked = blocked
                        }
                    )
                    .environment(\.isScrollEnabled, true)
                    .frame(width: targetInfoWidth)
                }
                .frame(width: infoWidth, height: viewerRect.height, alignment: .leading)
                .clipped()
                .position(x: viewerRect.maxX - infoWidth / 2, y: viewerRect.midY)
                .opacity(showsMediaBackground ? 1 : 0)
                .allowsHitTesting(
                    infoProgress > 0.5 && showsMediaBackground
                        && asset.id == session.selectedAssetID
                )
                .accessibilityHidden(
                    infoProgress < 0.5 || asset.id != session.selectedAssetID
                )
            } else if infoProgress > 0 {
                ZStack(alignment: .top) {
                    AssetViewerInfoView(
                        state: detailState(for: asset.id),
                        renderedImageMetadata: renderedImageMetadataForInfo(for: asset),
                        videoPlaybackMetadata: videoPlaybackMetadata(for: asset),
                        fullResolutionState: fullResolutionState(for: asset),
                        anchorsContentToBottom: false,
                        contentHeightChanged: { updateInfoContentHeight($0, for: asset.id) },
                        retry: { retryDetail(for: asset.id) },
                        loadFullResolution: { requestFullResolution(for: asset.id) },
                        storagePresence: AnyView(AssetStoragePresenceView(media: media, asset: asset)),
                        mediaReadOrigin: media.mediaReadOrigin(assetID: asset.id, revision: asset.thumbnailRevision)
                            ?? (media.savedPhotosLibrary != nil ? .devicePhotos : .immichResource),
                        place: asset.id == session.selectedAssetID ? currentPlace : nil,
                        showsMap: showsInfo && !openingIsActive,
                        bottomContentInset: mapUnderlap,
                        mapViewportSize: CGSize(width: viewerRect.width, height: portraitInfoVisibleHeight),
                        mapIsSelected: asset.id == session.selectedAssetID,
                        mapInteractionEnabled: asset.id == session.selectedAssetID && pagerPhase == .idle && infoProgress >= 0.99 && !isDismissing,
                        mapInteractionRegionChanged: { frame in
                            guard asset.id == session.selectedAssetID, mapScope == locations?.namespace else { return }
                            if interactiveMapFrame != frame {
                                interactiveMapFrame = frame
                            }
                        },
                        scrollDismissalBlockedChanged: { blocked in
                            guard asset.id == session.selectedAssetID else { return }
                            infoScrollDismissalBlocked = blocked
                        }
                    )
                    .environment(\.isScrollEnabled, true)
                    .frame(height: portraitInfoViewportHeight)
                }
                .frame(width: viewerRect.width, height: portraitInfoVisibleHeight, alignment: .top)
                .clipped()
                .position(
                    x: viewerRect.midX,
                    y: mediaRect.maxY + gap + portraitInfoVisibleHeight / 2
                )
                .opacity(showsMediaBackground ? 1 : 0)
                .allowsHitTesting(
                    infoProgress > 0.5 && showsMediaBackground
                        && asset.id == session.selectedAssetID
                )
                .accessibilityHidden(
                    infoProgress < 0.5 || asset.id != session.selectedAssetID
                )
            }
        }
        .frame(width: pageSize.width, height: pageSize.height)
        .animation(infoAnimation, value: showsInfo)
        .animation(infoAnimation, value: targetInfoHeight)
        .background {
            if asset.id == session.selectedAssetID {
                layoutAccessibilityMarker(isLandscape: isLandscape, infoVisible: infoProgress > 0.5)
            }
        }
    }

    /// 当前选中页的方向标记单独成为AX叶子，避免容器identifier传播覆盖照片页/实际像素标记。
    /// isLandscape与infoVisible只描述当前布局；返回禁止命中的明确元素，不替代真实照片的可见性证明。
    private func layoutAccessibilityMarker(isLandscape: Bool, infoVisible: Bool) -> some View {
        Color.clear
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Viewer layout")
            .accessibilityIdentifier(isLandscape ? (infoVisible ? "asset-viewer-landscape-split" : "asset-viewer-landscape") : "asset-viewer-portrait")
            .allowsHitTesting(false)
    }

    private func mediaPage(
        asset: TimelineAssetSummary,
        requestSize: CGSize,
        mediaRect: CGRect,
        animatesFitChanges: Bool,
        showsBackground: Bool,
        usesInsetStage: Bool
    ) -> some View {
        ZStack {
            AssetViewerFitPage(
                asset: asset,
                media: media,
                sourceImage: asset.id == route.selectedAsset.id ? sourceImage : nil,
                isSelected: asset.id == session.selectedAssetID,
                mediaRect: mediaRect,
                pageSize: requestSize,
                animatesFitChanges: animatesFitChanges,
                showsBackground: showsBackground,
                usesInsetStage: usesInsetStage,
                showsVideoPoster: asset.id != session.selectedAssetID || !videoFirstFrameReady
                    || isDismissalInteractionActive || isDismissing,
                targetPixels: .init(
                    width: Int(max(1, requestSize.width * displayScale)),
                    height: Int(max(1, requestSize.height * displayScale))
                ),
                fullResolutionRequestID: fullResolutionRequestIDs[asset.id],
                videoPosterLoaded: { image in
                    if asset.id == session.selectedAssetID,
                       displayedShareImage?.assetID != asset.id || displayedShareImage?.revision != asset.thumbnailRevision
                       || displayedShareImage?.image !== image || displayedShareImage?.tier != .preview
                    {
                        displayedShareImage = (asset.id, asset.thumbnailRevision, image, .preview)
                    }
                    guard asset.id == session.selectedAssetID,
                          let playback = videoPlaybackSession, playback.assetID == asset.id else { return }
                    updateVideoNowPlayingTitle()
                    playback.updateNowPlayingArtwork(image)
                },
                renderedImageMetadataChanged: { metadata in
                    if asset.id == session.selectedAssetID,
                       renderedImageMetadataByAssetID[asset.id] != metadata
                    {
                        logMemoryPlayback("image-ready source=\(metadata.source)")
                    }
                    renderedImageMetadataByAssetID[asset.id] = metadata
                    if metadata.source == .original {
                        fullResolutionLoadErrors.removeValue(forKey: asset.id)
                    }
                },
                displayedImageChanged: { image, source in
                    guard asset.id == session.selectedAssetID,
                          displayedShareImage?.assetID != asset.id || displayedShareImage?.revision != asset.thumbnailRevision
                          || displayedShareImage?.image !== image || displayedShareImage?.tier != source.exportTier else { return }
                    displayedShareImage = (asset.id, asset.thumbnailRevision, image, source.exportTier)
                    #if DEBUG
                        LiveDeviceAcceptanceProbe.current?.detailImageDelivered(id: mediaViewerID)
                    #endif
                },
                fullResolutionLoadFailed: { message in
                    if let message {
                        fullResolutionLoadErrors[asset.id] = message
                    } else {
                        fullResolutionLoadErrors.removeValue(forKey: asset.id)
                    }
                },
                zoomChanged: { isZoomed in
                    guard asset.id == session.selectedAssetID else { return }
                    zoomedAssetID = isZoomed ? asset.id : nil
                    if isZoomed {
                        pauseMemoryAutoRotation()
                    } else {
                        resumeMemoryAutoRotation()
                    }
                    guard !isMemoryViewer,
                          isZoomed,
                          chromeVisible,
                          !showsInfo
                    else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        chromeVisible = false
                    }
                },
                livePhotoPressChanged: { isPressing in
                    guard asset.id == session.selectedAssetID,
                          asset.livePhotoVideoID != nil,
                          zoomedAssetID == nil
                    else {
                        if livePhotoPlaybackAssetID == asset.id {
                            livePhotoPlaybackAssetID = nil
                        }
                        return
                    }
                    livePhotoPlaybackAssetID = isPressing ? asset.id : nil
                },
                toggleChrome: mediaTapped
            )

            if asset.id == session.selectedAssetID, !isDismissing,
               let detail = selectedAssetDetail, detail.id == asset.id,
               (detail.originalFileName as NSString).pathExtension.lowercased() == "svg"
            {
                AnimatedSVGAssetView(asset: asset, media: media)
                    .frame(width: mediaRect.width, height: mediaRect.height)
                    .position(x: mediaRect.midX, y: mediaRect.midY)
            }

            if let motionAssetID = asset.livePhotoVideoID,
               asset.id == session.selectedAssetID, !isDismissing
            {
                LivePhotoPlaybackView(
                    assetID: asset.id,
                    assetRevision: asset.thumbnailRevision,
                    motionAssetID: motionAssetID,
                    media: media,
                    isHeld: livePhotoPlaybackAssetID == asset.id,
                    playsWithSound: livePhotoSoundEnabled,
                    playbackEnded: {
                        guard livePhotoPlaybackAssetID == asset.id else { return }
                        livePhotoPlaybackAssetID = nil
                    },
                    soundPlaybackFailed: {
                        livePhotoSoundEnabled = false
                    },
                    motionFileSizeChanged: { byteCount in
                        if let byteCount {
                            livePhotoMotionByteCounts[asset.id] = byteCount
                        } else {
                            livePhotoMotionByteCounts.removeValue(forKey: asset.id)
                        }
                    }
                )
                .frame(width: mediaRect.width, height: mediaRect.height)
                .position(x: mediaRect.midX, y: mediaRect.midY)
                .allowsHitTesting(false)
            }

            #if DEBUG
                if asset.mediaKind != .video,
                   asset.id == session.selectedAssetID,
                   let metadata = renderedImageMetadataByAssetID[asset.id],
                   ProcessInfo.processInfo.arguments.contains("-ui-testing-signed-in")
                {
                    GeometryReader { _ in
                        let renderedFrame = renderedImageFrame(
                            metadata: metadata,
                            boundingRect: mediaRect
                        )
                        Color.clear
                            .frame(width: renderedFrame.width, height: renderedFrame.height)
                            .position(x: renderedFrame.midX, y: renderedFrame.midY)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Rendered image pixels")
                            .accessibilityIdentifier("asset-viewer-rendered-pixels-\(asset.id)")
                            .allowsHitTesting(false)
                    }
                    .allowsHitTesting(false)
                }
            #endif
        }
        .mask {
            if usesInsetStage {
                Rectangle()
                    .frame(width: mediaRect.width, height: mediaRect.height)
                    .position(x: mediaRect.midX, y: mediaRect.midY)
            } else {
                Rectangle()
            }
        }
    }

    private func memoryAssetInteractionGesture(mediaRect: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard isMemoryViewer,
                      selectedRenderedImageRect(in: mediaRect).contains(value.startLocation)
                else { return }
                memoryDragAxis = AssetViewerDragAxis.resolve(value.translation, lockedAxis: memoryDragAxis)
                setMemoryAssetPressActive(true)
            }
            .onEnded { value in
                guard isMemoryViewer else { return }
                setMemoryAssetPressActive(false)
                let axis = memoryDragAxis
                memoryDragAxis = nil
                guard axis == .horizontal, zoomedAssetID == nil,
                      !openingIsActive, !isDismissing else { return }
                moveToAdjacentMemoryIfNeeded(
                    mediaRect: mediaRect,
                    value: value
                )
            }
    }

    private func renderedImageFrame(
        metadata: AssetViewerRenderedImageMetadata,
        boundingRect: CGRect
    ) -> CGRect {
        AssetViewerMediaGeometry.renderedPixelRect(
            pixelSize: CGSize(
                width: CGFloat(metadata.pixelSize.width),
                height: CGFloat(metadata.pixelSize.height)
            ),
            in: boundingRect
        )
    }

    private func selectedMediaRect(
        in viewerRect: CGRect,
        infoProgress: CGFloat,
        isLandscape: Bool
    ) -> CGRect {
        if isLandscape {
            return CGRect(
                x: viewerRect.minX,
                y: viewerRect.minY,
                width: viewerRect.width - viewerRect.width / 2 * infoProgress,
                height: viewerRect.height
            )
        }
        let maxInfoHeight = max(0, viewerRect.height - 220 - infoGap)
        let infoHeight = min(maxInfoHeight, infoContentHeight(for: session.selectedAssetID))
            * infoProgress
        let gap = infoGap * infoProgress
        return CGRect(
            x: viewerRect.minX,
            y: viewerRect.minY,
            width: viewerRect.width,
            height: max(220, viewerRect.height - infoHeight - gap)
        )
    }

    private func selectedRenderedImageRect(in mediaRect: CGRect) -> CGRect {
        guard let asset = session.selectedAsset else { return mediaRect }
        return renderedImageRect(for: asset, in: mediaRect)
    }

    private func renderedImageRect(
        for asset: TimelineAssetSummary,
        in mediaRect: CGRect
    ) -> CGRect {
        let pixelSize = renderedImageMetadataByAssetID[asset.id].map {
            CGSize(width: CGFloat($0.pixelSize.width), height: CGFloat($0.pixelSize.height))
        } ?? CGSize(width: max(0.01, CGFloat(asset.aspectRatio)), height: 1)
        return AssetViewerMediaGeometry.renderedPixelRect(
            pixelSize: pixelSize,
            in: mediaRect
        )
    }

    @ViewBuilder
    private func chrome(
        infoProgress: CGFloat,
        viewportSize: CGSize,
        viewportOrigin: CGPoint,
        mediaRect: CGRect,
        memoryPanelRect: CGRect?,
        memoryChromeTopInset: CGFloat
    ) -> some View {
        if let memoryContext {
            memoryChrome(
                context: memoryContext,
                viewportSize: viewportSize,
                viewportOrigin: viewportOrigin,
                mediaRect: mediaRect,
                panelRect: memoryPanelRect,
                topInset: memoryChromeTopInset
            )
        } else {
            assetChrome(
                infoProgress: infoProgress,
                viewportSize: viewportSize,
                viewportOrigin: viewportOrigin,
                mediaRect: mediaRect
            )
        }
    }

    private func assetChrome(
        infoProgress: CGFloat,
        viewportSize: CGSize,
        viewportOrigin: CGPoint,
        mediaRect: CGRect
    ) -> some View {
        let showsFilmstrip = !session.isVideoPlayback
        let usesLandscapeVideoLayout = session.isVideoPlayback
            && viewportSize.width > viewportSize.height
        let actionColumnWidth = usesLandscapeVideoLayout
            ? mediaRect.width
            : viewportSize.width
        return VStack(spacing: 0) {
            GeometryReader { geometry in
                ZStack {
                    HStack {
                        glassCircleButton(
                            systemImage: "chevron.backward",
                            label: "Back",
                            identifier: "asset-viewer-back",
                            action: {
                                completeDragDismissal(
                                    viewportSize: viewportSize,
                                    viewportOrigin: viewportOrigin,
                                    mediaRect: mediaRect
                                )
                            }
                        )

                        Spacer()

                        ZStack {
                            if selectedAssetSupportsLivePhoto {
                                livePhotoSoundButton
                                    .transition(.opacity)
                            } else if supportsFreshStillRefresh {
                                glassCircleButton(systemImage: "arrow.clockwise", label: "刷新照片",
                                                  identifier: "asset-viewer-refresh",
                                                  action: { refreshFromServer(afterEdit: false) })
                                    .disabled(viewerRefresh.busy)
                            }
                        }
                        .frame(width: controlHitSize, height: controlHitSize)
                        .animation(
                            reduceMotion ? nil : .easeInOut(duration: 0.2),
                            value: selectedAssetSupportsLivePhoto
                        )
                    }

                    let contextWidth = min(240, max(120, geometry.size.width - 200))
                    AssetViewerContextHeader(
                        presentation: selectedAssetContextPresentation,
                        height: controlVisualSize
                    )
                    .equatable()
                    .frame(width: contextWidth)
                    .accessibilityIdentifier("asset-viewer-context")
                }
            }
            .frame(height: controlHitSize)
            .padding(.horizontal, 16)
            .padding(.top, 8)

            Spacer()

            VStack(spacing: 16) {
                if showsFilmstrip {
                    AssetViewerFilmstrip(
                        assets: session.assets,
                        selectedAssetID: session.selectedAssetID,
                        selectedIndex: session.selectedIndex,
                        media: media,
                        select: { assetID in
                            selectPagerAsset(assetID)
                        }
                    )
                    .opacity(1 - infoProgress)
                    .allowsHitTesting(infoProgress < 0.5)
                    .accessibilityHidden(infoProgress >= 0.5)
                }

                if supportsFreshStillRefresh, !showsInfo, viewerRefresh.busy || viewerRefresh.message != nil {
                    refreshStatus
                        .padding(.horizontal, 16)
                }

                bottomActions
                    .padding(.horizontal, 16)
            }
            .frame(width: actionColumnWidth)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func memoryChrome(
        context: AssetViewerMemoryContext,
        viewportSize: CGSize,
        viewportOrigin: CGPoint,
        mediaRect: CGRect,
        panelRect: CGRect?,
        topInset: CGFloat
    ) -> some View {
        VStack(spacing: 8) {
            GeometryReader { geometry in
                let sideReservation: CGFloat = selectedAssetSupportsLivePhoto ? 88 : 52
                let titleWidth = max(72, geometry.size.width - sideReservation * 2)

                ZStack {
                    VStack(spacing: 1) {
                        Text(context.title)
                            .font(.headline)
                            .lineLimit(1)

                        Text(selectedMemoryAssetSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(width: titleWidth)

                    HStack(spacing: 8) {
                        glassCircleButton(
                            systemImage: "xmark",
                            label: "Close memory",
                            identifier: "memory-viewer-close",
                            action: {
                                completeDragDismissal(
                                    viewportSize: viewportSize,
                                    viewportOrigin: viewportOrigin,
                                    mediaRect: mediaRect
                                )
                            }
                        )

                        Spacer(minLength: 0)

                        HStack(spacing: 8) {
                            if selectedAssetSupportsLivePhoto {
                                livePhotoSoundButton
                                    .transition(.opacity)
                            }

                            Text(memoryPositionLabel)
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            .frame(height: controlHitSize)

            AssetViewerMemoryProgress(
                count: session.assets.count,
                selectedIndex: session.selectedIndex ?? 0,
                autoElapsed: memoryAutoElapsed,
                autoStartedAt: memoryAutoStartedAt,
                autoRotationEnabled: memoryAutoRotationEnabled
            )
            .accessibilityAction(named: "Previous Photo") {
                moveMemorySelection(by: -1)
            }
            .accessibilityAction(named: "Next Photo") {
                moveMemorySelection(by: 1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, topInset)
        .frame(width: panelRect?.width ?? mediaRect.width)
        .frame(maxWidth: .infinity)
        .animation(
            reduceMotion ? nil : .easeInOut(duration: 0.16),
            value: session.selectedAssetID
        )
        .accessibilityIdentifier("memory-viewer-chrome")
    }

    private var memoryPositionLabel: String {
        "\((session.selectedIndex ?? 0) + 1) of \(session.assets.count)"
    }

    private var selectedMemoryAssetSubtitle: String {
        guard let presentation = selectedAssetContextPresentation else { return "" }
        let date = TimelineCaptureDateFormatting.string(
            from: presentation.capturedAt,
            dateStyle: .medium,
            timeStyle: .none
        )
        guard let location = presentation.location else { return date }
        return "\(date) · \(location)"
    }

    private func moveMemorySelection(by offset: Int) {
        guard let selectedIndex = session.selectedIndex else { return }
        let targetIndex = selectedIndex + offset
        guard session.assets.indices.contains(targetIndex) else {
            if memoryBoundaryChanged(offset.signum()) {
                pauseMemoryAutoRotation()
            }
            return
        }
        pauseMemoryAutoRotation()
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.36)) {
            pagerPosition = session.assets[targetIndex].id
            selectPagerAsset(session.assets[targetIndex].id, updatesPosition: false)
        }
    }

    private func moveToAdjacentMemoryIfNeeded(
        mediaRect: CGRect,
        value: DragGesture.Value
    ) {
        guard isMemoryViewer,
              selectedRenderedImageRect(in: mediaRect).contains(value.startLocation),
              let selectedIndex = session.selectedIndex,
              let offset = AssetViewerMemoryBoundaryNavigation.offset(
                  selectedIndex: selectedIndex,
                  assetCount: session.assets.count,
                  translation: value.translation,
                  predictedEndTranslation: value.predictedEndTranslation
              )
        else { return }
        if memoryBoundaryChanged(offset) {
            pauseMemoryAutoRotation()
        }
    }

    private var memoryAutoRotationEnabled: Bool {
        isMemoryViewer && AssetViewerMemoryAutoRotation.isEnabled(
            assetCount: session.assets.count,
            reduceMotion: reduceMotion,
            voiceOverEnabled: voiceOverEnabled
        )
    }

    private var memoryAutoRotationCanRun: Bool {
        memoryAutoRotationEnabled
            && scenePhase == .active
            && UIApplication.shared.applicationState == .active
            && !memoryAssetPressActive
            && pagerPhase == .idle
            && pagerPosition == session.selectedAssetID
            && zoomedAssetID == nil
            && !openingIsActive
            && !isDismissing
            && !isDismissalInteractionActive
            && !memoryIsWrapping
    }

    private func resetMemoryAutoRotation() {
        logMemoryPlayback("timer-reset")
        memoryAutoAdvanceTask?.cancel()
        memoryAutoAdvanceTask = nil
        memoryAutoElapsed = 0
        memoryAutoStartedAt = nil
        resumeMemoryAutoRotation()
    }

    private func pauseMemoryAutoRotation() {
        if memoryAutoStartedAt != nil {
            logMemoryPlayback("timer-pause")
        }
        if let startedAt = memoryAutoStartedAt {
            memoryAutoElapsed = AssetViewerMemoryAutoRotation.elapsed(
                base: memoryAutoElapsed,
                startedAt: startedAt,
                now: .now
            )
        }
        memoryAutoStartedAt = nil
        memoryAutoAdvanceTask?.cancel()
        memoryAutoAdvanceTask = nil
    }

    private func resumeMemoryAutoRotation() {
        guard memoryAutoRotationCanRun,
              memoryAutoStartedAt == nil,
              memoryAutoAdvanceTask == nil
        else { return }
        let remaining = AssetViewerMemoryAutoRotation.remaining(after: memoryAutoElapsed)
        guard remaining > 0 else {
            advanceMemoryAutomatically()
            return
        }
        memoryAutoStartedAt = .now
        logMemoryPlayback("timer-start remainingMs=\(Int(remaining * 1000))")
        memoryAutoAdvanceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(
                Int64((remaining * 1000).rounded(.up))
            ))
            guard !Task.isCancelled else { return }
            logMemoryPlayback("timer-fired")
            guard memoryAutoRotationCanRun else { return }
            advanceMemoryAutomatically()
        }
    }

    private func setMemoryAssetPressActive(_ active: Bool) {
        guard memoryAssetPressActive != active else { return }
        memoryAssetPressActive = active
        if active {
            pauseMemoryAutoRotation()
        } else {
            resumeMemoryAutoRotation()
        }
    }

    private func advanceMemoryAutomatically() {
        guard memoryAutoRotationCanRun,
              let selectedIndex = session.selectedIndex
        else { return }
        logMemoryPlayback("advance")
        memoryAutoAdvanceTask = nil
        memoryAutoStartedAt = nil
        memoryAutoElapsed = AssetViewerMemoryAutoRotation.duration
        let nextIndex = selectedIndex + 1
        if session.assets.indices.contains(nextIndex) {
            withAnimation(.smooth(duration: 0.36)) {
                pagerPosition = session.assets[nextIndex].id
                selectPagerAsset(session.assets[nextIndex].id, updatesPosition: false)
            }
        } else {
            beginMemoryWrap()
        }
    }

    private func beginMemoryWrap() {
        guard !memoryIsWrapping, let firstAsset = session.assets.first else { return }
        logMemoryPlayback("wrap-start")
        memoryIsWrapping = true
        memoryWrapTask?.cancel()
        memoryWrapTask = Task { @MainActor in
            withAnimation(.easeOut(duration: 0.16)) {
                memoryWrapOpacity = 0
            }
            try? await Task.sleep(for: .milliseconds(170))
            guard !Task.isCancelled else { return }

            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                pagerWindowCenterID = firstAsset.id
                pagerPosition = firstAsset.id
                _ = session.selectImmediately(firstAsset.id)
            }

            await Task.yield()
            withAnimation(.easeIn(duration: 0.18)) {
                memoryWrapOpacity = 1
            }
            try? await Task.sleep(for: .milliseconds(190))
            guard !Task.isCancelled else { return }
            memoryIsWrapping = false
            logMemoryPlayback("wrap-finish")
            memoryWrapTask = nil
            resetMemoryAutoRotation()
        }
    }

    private var selectedAssetSupportsLivePhoto: Bool {
        session.selectedAsset?.livePhotoVideoID != nil
    }

    private var livePhotoSoundButton: some View {
        Button {
            livePhotoSoundEnabled.toggle()
        } label: {
            ZStack(alignment: .bottomLeading) {
                Image(systemName: "livephoto")
                    .font(.system(size: 22, weight: .semibold))
                    .symbolEffect(
                        .pulse,
                        isActive: livePhotoPlaybackAssetID == session.selectedAssetID && !reduceMotion
                    )
                    .frame(width: controlHitSize, height: controlHitSize)

                Image(systemName: livePhotoSoundEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.system(size: 8, weight: .bold))
                    .frame(width: 16, height: 16)
                    .offset(x: 2, y: -2)
                    .accessibilityHidden(true)
            }
            .frame(width: controlHitSize, height: controlHitSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular, in: Circle())
        .accessibilityLabel("Live Photo")
        .accessibilityValue(livePhotoSoundEnabled ? "Sound on" : "Muted")
        .accessibilityHint("Toggles sound for this viewer session. Press and hold the photo to play once.")
        .accessibilityIdentifier("asset-viewer-live-photo-indicator")
    }

    private var selectedAssetDetail: AssetDetail? {
        guard case let .loaded(detail)? = detailStates[session.selectedAssetID] else {
            return nil
        }
        return detail
    }

    private var selectedAssetContextPresentation: AssetViewerContextPresentation? {
        session.selectedAsset.map {
            AssetViewerContextPresentation(asset: $0, detail: selectedAssetDetail, place: currentPlace,
                                           captureLocalDate: media.savedPhotosLibrary?.item(timelineID: $0.id)?.captureLocalDate)
        }
    }

    private var currentPlace: PlaceLocation? {
        if selectedPlaceAssetID == session.selectedAssetID, selectedPlaceGPS == selectedPlaceCoordinate,
           selectedPlaceScope == locations?.namespace, let selectedPlace
        {
            return selectedPlace
        }
        return selectedAssetDetail?.cachedPlace
    }

    private var selectedPlaceCoordinate: PlaceCoordinate? {
        PlaceCoordinate(latitude: selectedAssetDetail?.latitude, longitude: selectedAssetDetail?.longitude)
    }

    private var bottomActions: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 0) {
                MediaShareButton(media: media, selection: shareSelection) { preparing in
                    ZStack {
                        Color.clear.frame(width: controlHitSize, height: controlHitSize)
                        Group {
                            if preparing {
                                ProgressView().tint(.primary)
                            } else {
                                Image(systemName: AssetViewerExportAction.share.systemImage).offset(y: -2)
                            }
                        }
                        .font(.title2.weight(.semibold))
                        .frame(width: controlVisualSize, height: controlVisualSize)
                        .glassEffect(.regular, in: Circle())
                    }.contentShape(.rect)
                }
                .accessibilityIdentifier("asset-viewer-share")

                Spacer(minLength: 12)

                HStack(spacing: 0) {
                    if let asset = session.selectedAsset {
                        Button {
                            Task { await favorite.toggle(asset, manager: media.management, local: media.savedPhotosLibrary) }
                        } label: {
                            Group {
                                if favorite.busy {
                                    ProgressView()
                                } else {
                                    Image(systemName: favorite.value(for: asset) ? "heart.fill" : "heart")
                                }
                            }
                            .foregroundStyle(favorite.value(for: asset) ? Color.red : Color.primary)
                            .frame(width: controlHitSize, height: controlHitSize)
                        }
                        .disabled(favorite.busy || !favorite.canChange(asset, manager: media.management, local: media.savedPhotosLibrary))
                        .accessibilityLabel(L10n.string(favorite.value(for: asset) ? "Unfavorite" : "Favorite"))
                        .accessibilityValue(favorite.value(for: asset) ? "On" : "Off")
                        .accessibilityIdentifier("asset-viewer-favorite")
                    }
                    Button {
                        setInfoVisible(!showsInfo)
                    } label: {
                        Image(systemName: showsInfo ? "info.circle.fill" : "info.circle")
                            .frame(width: controlHitSize, height: controlHitSize)
                    }
                    .accessibilityLabel(L10n.string(showsInfo ? "Hide Info" : "Show Info"))
                    .accessibilityValue(showsInfo ? "Shown" : "Hidden")
                    .accessibilityIdentifier("asset-viewer-info")

                    if media.management.client != nil {
                        Button { showsManagement = true } label: {
                            Image(systemName: "slider.horizontal.3").frame(width: controlHitSize, height: controlHitSize)
                        }
                        .accessibilityLabel(L10n.string("编辑与管理"))
                        .accessibilityIdentifier("asset-viewer-manage")
                    }
                }
                .font(.title2.weight(.semibold))
                .buttonStyle(.plain)
                .frame(width: controlHitSize * (media.management.client != nil ? 3 : 2), height: controlVisualSize)
                .glassEffect(.regular, in: Capsule())

                Spacer(minLength: 12)

                if media.canDownloadAssets, let asset = session.selectedAsset {
                    MediaDownloadButton(asset: asset, media: media) { saved in
                        Image(systemName: saved ? "checkmark" : AssetViewerExportAction.download.systemImage)
                            .font(.title2.weight(.semibold))
                            .frame(width: controlHitSize, height: controlVisualSize)
                            .glassEffect(.regular, in: Circle())
                    }
                    .accessibilityIdentifier("asset-viewer-download")
                } else {
                    Color.clear.frame(width: controlHitSize, height: controlVisualSize)
                }
            }
        }
    }

    /// 只对远程静态照片提供新刷新流程；Saved Photos、视频和Live Photo沿用原有播放/读取行为。
    private var supportsFreshStillRefresh: Bool {
        media.savedPhotosLibrary == nil && media.management.client != nil
            && session.selectedAsset?.mediaKind == .image && session.selectedAsset?.livePhotoVideoID == nil
    }

    /// 显式刷新与有限观察状态；文案说明派生可能仍在生成，从不把HTTP写入或尺寸变化标为ready。
    private var refreshStatus: some View {
        HStack(spacing: 12) {
            if let message = viewerRefresh.message {
                Text(L10n.string(message)).font(.caption).fixedSize(horizontal: false, vertical: true)
            } else {
                Spacer(minLength: 0)
            }
            Button { refreshFromServer(afterEdit: false) } label: {
                if viewerRefresh.busy {
                    ProgressView()
                } else {
                    Label("刷新照片", systemImage: "arrow.clockwise")
                }
            }
            .disabled(viewerRefresh.busy)
            .accessibilityIdentifier("asset-viewer-refresh")
        }
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityIdentifier("asset-viewer-refresh-status")
    }

    /// afterEdit最多观察四次，其余只读一次；固定选中资源及管理代际，后台/关闭/换选择或账号后禁止发布。
    private func refreshFromServer(afterEdit: Bool) {
        guard supportsFreshStillRefresh, scenePhase == .active, !isDismissing,
              let asset = session.selectedAsset, let client = media.management.client else { return }
        let owner = media.management.generation
        viewerRefresh.refresh(asset: asset, afterEdit: afterEdit,
                              read: { try await client.freshViewerAsset(asset.id, ownerID: asset.ownerID) },
                              isCurrent: {
                                  media.management.generation == owner && session.selectedAssetID == asset.id
                                      && scenePhase == .active && !isDismissing
                              }, publish: { fresh in
                                  guard session.replaceSelectedAsset(fresh) else { return false }
                                  if fresh.thumbnailRevision != asset.thumbnailRevision {
                                      renderedImageMetadataByAssetID.removeValue(forKey: asset.id)
                                      displayedShareImage = nil
                                      if afterEdit {
                                          fullResolutionRequestIDs.removeValue(forKey: asset.id)
                                          fullResolutionLoadErrors.removeValue(forKey: asset.id)
                                      }
                                      updateViewerPrefetch()
                                  }
                                  return true
                              })
    }

    private var shareSelection: MediaShareSelection? {
        guard let asset = session.selectedAsset, let namespace = media.scope?.cacheNamespace else { return nil }
        if asset.mediaKind == .video, videoFirstFrameReady {
            return .init(namespace: namespace, asset: asset, tier: .playback, image: nil, detail: selectedAssetDetail,
                         videoPixelSize: videoPlaybackSession?.metadata?.pixelSize)
        }
        if let current = displayedShareImage, current.assetID == asset.id, current.revision == asset.thumbnailRevision {
            return .init(namespace: namespace, asset: asset, tier: current.tier, image: current.image, detail: selectedAssetDetail)
        }
        if asset.id == route.selectedAsset.id, let sourceImage {
            return .init(namespace: namespace, asset: asset, tier: .thumbnail, image: sourceImage, detail: selectedAssetDetail)
        }
        return nil
    }

    private func glassActionButton(
        systemImage: String,
        label: String,
        identifier: String,
        symbolOffsetY: CGFloat = 0,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        glassCircleButton(
            systemImage: systemImage,
            label: label,
            identifier: identifier,
            symbolOffsetY: symbolOffsetY,
            action: action
        )
        .disabled(!enabled)
        .accessibilityHint(enabled ? "" : "Coming in a later update")
    }

    private func glassCircleButton(
        systemImage: String,
        label: String,
        identifier: String,
        symbolOffsetY: CGFloat = 0,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ZStack {
                Color.clear
                    .frame(width: controlHitSize, height: controlHitSize)

                Image(systemName: systemImage)
                    .font(.title2.weight(.semibold))
                    .offset(y: symbolOffsetY)
                    .frame(width: controlVisualSize, height: controlVisualSize)
                    .glassEffect(.regular, in: Circle())
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    private func viewerEdgeBack(_ event: NativeEdgeBackEvent, viewportSize: CGSize, viewportOrigin: CGPoint,
                                viewerRect: CGRect, mediaRect: CGRect)
    {
        switch event.phase {
        case .began:
            pauseMemoryAutoRotation()
            pauseVideoForDismissalIfNeeded()
            guard !reduceMotion else { return }
            if let asset = session.selectedAsset {
                beginReturningTimelineTransition(for: asset)
            }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                dismissalViewerRect = viewerRect
                dismissalDragStartLocation = CGPoint(x: 0,
                                                     y: mediaRect.midY)
                dismissalDragTranslation = CGSize(width: 0, height: 0.01)
                infoDragTranslation = 0
            }
        case .changed:
            guard !reduceMotion else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                dismissalDragTranslation = CGSize(width: event.progress * viewportSize.width * 0.35,
                                                  height: max(0.01, event.progress * min(320, viewportSize.height * 0.35)))
                dismissalBackdropOpacity = 1 - event.progress
            }
        case .ended:
            if event.completed {
                completeDragDismissal(viewportSize: viewportSize, viewportOrigin: viewportOrigin, mediaRect: mediaRect)
            } else if reduceMotion {
                resumeVideoAfterCancelledDismissalIfNeeded()
                resumeMemoryAutoRotation()
            } else {
                cancelDismissalInteraction()
            }
        }
    }

    private func verticalViewerGesture(
        viewportSize: CGSize,
        viewportOrigin: CGPoint,
        viewerRect: CGRect,
        mediaRect: CGRect
    ) -> some Gesture {
        DragGesture(minimumDistance: 16)
            .updating($verticalDragIsActive) { _, active, _ in active = true }
            .onChanged { value in
                verticalDragChanged(translation: value.translation, startLocation: value.startLocation,
                                    viewportSize: viewportSize, viewportOrigin: viewportOrigin, viewerRect: viewerRect, mediaRect: mediaRect)
            }
            .onEnded { value in
                verticalDragEnded(translation: value.translation, predictedEndTranslation: value.predictedEndTranslation,
                                  startLocation: value.startLocation, viewportSize: viewportSize, viewportOrigin: viewportOrigin,
                                  viewerRect: viewerRect, mediaRect: mediaRect)
            }
    }

    /// 普通触摸与真机检查走同一套路由/结束处理；检查不替代系统触摸投递验收。
    private func verticalDragChanged(translation: CGSize, startLocation: CGPoint, viewportSize: CGSize,
                                     viewportOrigin: CGPoint, viewerRect: CGRect, mediaRect: CGRect)
    {
        guard !(videoPlaybackSession?.isPanorama == true && videoFirstFrameReady && !showsInfo), !isDismissing, interactiveMapFrame?.offsetBy(dx: -viewportOrigin.x, dy: -viewportOrigin.y).contains(startLocation) != true else { return }
        viewerDragAxis = AssetViewerDragAxis.resolve(translation, lockedAxis: viewerDragAxis)
        guard viewerDragAxis == .vertical else { return }
        if openingIsActive, !isMemoryViewer, !showsInfo, translation.height > 0 {
            guard openingDrag.isActive || (translation.height > abs(translation.width) * 1.2) else { return }
            if !openingDrag.isActive, let asset = session.selectedAsset {
                beginReturningTimelineTransition(for: asset)
            }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                openingDrag.update(translation)
                dismissalBackdropOpacity = AssetViewerDismissalGeometry.backgroundOpacity(
                    translationHeight: max(0, translation.height), viewportHeight: viewportSize.height
                )
            }
            return
        }
        guard !openingIsActive || openingInputReady,
              !isDismissing,
              zoomedAssetID == nil,
              viewerDragAxis == .vertical
        else { return }
        if isMemoryViewer {
            pauseMemoryAutoRotation()
        }
        let dragRoute = AssetViewerVerticalDragRouting.resolve(
            lockedRoute: verticalDragRoute,
            translationHeight: translation.height,
            startLocation: startLocation,
            mediaRect: mediaRect,
            showsInfo: showsInfo,
            infoScrollDismissalBlocked: infoScrollDismissalBlocked,
            allowsUpwardDismissal: isMemoryViewer
        )
        if verticalDragRoute == nil {
            verticalDragRoute = dragRoute
        }
        guard dragRoute != .infoScroll else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        let drivesDismissal = dragRoute == .viewerDismissal
            && (translation.height > 0
                || (isMemoryViewer && translation.height < 0))
        if drivesDismissal {
            updateViewerDismissalDrag(translation: translation, startLocation: startLocation,
                                      viewportSize: viewportSize, viewerRect: viewerRect, mediaRect: mediaRect)
            return
        }
        if isMemoryViewer {
            let wasDismissing = isDismissalInteractionActive
            withTransaction(transaction) {
                dismissalDragTranslation = .zero
                dismissalViewerRect = nil
                dismissalBackdropOpacity = 1
                infoDragTranslation = 0
            }
            if wasDismissing {
                returningTimelineThumbnailChanged(nil)
            }
            return
        }
        let wasDismissing = isDismissalInteractionActive
        withTransaction(transaction) {
            dismissalDragTranslation = .zero
            dismissalViewerRect = nil
            dismissalBackdropOpacity = 1
            infoDragTranslation = dragRoute == .infoPanel
                ? (showsInfo
                    ? max(0, translation.height)
                    : min(0, translation.height))
                : 0
        }
        if wasDismissing {
            returningLivePhotoBadgeChanged(nil)
            returningTimelineThumbnailChanged(nil)
        }
    }

    private func verticalDragEnded(translation: CGSize, predictedEndTranslation: CGSize, startLocation: CGPoint,
                                   viewportSize: CGSize, viewportOrigin: CGPoint, viewerRect _: CGRect, mediaRect: CGRect)
    {
        guard !(videoPlaybackSession?.isPanorama == true && videoFirstFrameReady && !showsInfo) else { return }
        let axis = viewerDragAxis ?? AssetViewerDragAxis.resolve(translation)
        defer { viewerDragAxis = nil; verticalDragRoute = nil }
        guard !isDismissing else { return }
        guard interactiveMapFrame?.offsetBy(dx: -viewportOrigin.x, dy: -viewportOrigin.y).contains(startLocation) != true else {
            verticalDragRoute = nil
            return
        }
        if openingDrag.isActive {
            if axis == .vertical, translation.height > 0,
               AssetViewerDismissalGeometry.shouldComplete(translationHeight: translation.height,
                                                           predictedEndTranslationHeight: predictedEndTranslation.height)
            {
                completeOpeningDragDismissal()
            } else {
                cancelOpeningDrag()
            }
            return
        }
        guard !openingIsActive || openingInputReady, !isDismissing, axis == .vertical else {
            verticalDragRoute = nil
            return
        }
        let dragRoute = AssetViewerVerticalDragRouting.resolve(
            lockedRoute: verticalDragRoute,
            translationHeight: translation.height,
            startLocation: startLocation,
            mediaRect: mediaRect,
            showsInfo: showsInfo,
            infoScrollDismissalBlocked: infoScrollDismissalBlocked,
            allowsUpwardDismissal: isMemoryViewer
        )
        verticalDragRoute = nil
        guard dragRoute != .infoScroll else { return }
        guard zoomedAssetID == nil else {
            cancelDismissalInteraction()
            settleInfoGesture(visible: showsInfo)
            return
        }
        let isVertical = axis == .vertical
        let drivesDismissal = isVertical
            && dragRoute == .viewerDismissal
            && (translation.height > 0
                || (isMemoryViewer && translation.height < 0))
        if drivesDismissal {
            infoDragTranslation = 0
            if AssetViewerDismissalGeometry.shouldComplete(
                translationHeight: AssetViewerDismissalGeometry.dismissalDistance(
                    translationHeight: translation.height,
                    allowsUpward: isMemoryViewer
                ),
                predictedEndTranslationHeight: AssetViewerDismissalGeometry.dismissalDistance(
                    translationHeight: predictedEndTranslation.height,
                    allowsUpward: isMemoryViewer
                ),
                allowsLightDismissal: isMemoryViewer
            ) {
                completeDragDismissal(
                    viewportSize: viewportSize,
                    viewportOrigin: viewportOrigin,
                    mediaRect: mediaRect
                )
            } else {
                cancelDismissalInteraction()
            }
            return
        }

        cancelDismissalInteraction()
        if isMemoryViewer {
            resumeMemoryAutoRotation()
            return
        }
        guard isVertical else {
            settleInfoGesture(visible: showsInfo)
            return
        }

        applyInfoSwipe(translation: translation.height, predicted: predictedEndTranslation.height)
    }

    /// 手势被系统/其它识别器中断时不保证收到onEnded。正常结束先释放route，避免重复取消回弹或返回动画。
    private func cancelInterruptedVerticalGesture() {
        viewerDragAxis = nil
        let interruptedRoute = verticalDragRoute
        verticalDragRoute = nil
        guard !isDismissing else { return }
        cancelOpeningDrag()
        guard interruptedRoute != nil else { return }
        cancelDismissalInteraction()
        settleInfoGesture(visible: showsInfo)
    }

    private func memoryOutsideDismissalLayer(
        viewportRect: CGRect,
        panelRect: CGRect,
        memoryRowFrame: CGRect?,
        bottomNavigationTop: CGFloat,
        viewportOrigin: CGPoint,
        mediaRect: CGRect
    ) -> some View {
        let regions = AssetViewerMemoryInteractionGeometry.dismissalRects(
            viewportRect: viewportRect,
            panelRect: panelRect,
            memoryRowFrame: memoryRowFrame,
            bottomNavigationTop: bottomNavigationTop
        )
        return ZStack {
            ForEach(Array(regions.enumerated()), id: \.offset) { _, region in
                Color.clear
                    .contentShape(.rect)
                    .frame(width: region.width, height: region.height)
                    .position(x: region.midX, y: region.midY)
                    .onTapGesture {
                        completeDragDismissal(
                            viewportSize: viewportRect.size,
                            viewportOrigin: viewportOrigin,
                            mediaRect: mediaRect
                        )
                    }
            }
        }
        .accessibilityHidden(true)
    }

    private func beginReturningTimelineTransition(for asset: TimelineAssetSummary) {
        dismissalThumbnailRevealTask?.cancel()
        returningTimelineThumbnailChanged(asset.id)
        if TimelineAssetOverlay.isVisible(for: asset, savedToPhotos: media.exports.saved(asset), isDownloading: media.exports.isDownloading(asset)) {
            returningLivePhotoBadgeChanged(asset.id)
        }
    }

    /// The gesture reuses the exact pixels already owned by this selected viewer.
    /// A Photos preview may deliberately disable Nuke memory reads until source validation;
    /// that is not a reason to redraw the entire SwiftUI pager for every pan update.
    private func dismissalTransitionImage(for asset: TimelineAssetSummary, targetPixels: MediaPixelSize) -> UIImage? {
        if let current = displayedShareImage, current.assetID == asset.id, current.revision == asset.thumbnailRevision {
            return current.image
        }
        if asset.id == route.selectedAsset.id, asset.thumbnailRevision == route.selectedAsset.thumbnailRevision, let sourceImage {
            return sourceImage
        }
        return media.cachedViewerTransitionImage(for: asset, targetPixels: targetPixels)
    }

    /// The real pan handler and opt-in runtime check share the same incremental update.
    private func updateViewerDismissalDrag(translation: CGSize, startLocation: CGPoint,
                                           viewportSize: CGSize, viewerRect: CGRect, mediaRect: CGRect)
    {
        guard !isDismissing, zoomedAssetID == nil else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        guard !reduceMotion else { return }
        pauseVideoForDismissalIfNeeded()
        if nativeDismissalController.isActive {
            updateNativeDismissal(
                translation: translation,
                viewportHeight: viewportSize.height
            )
            return
        }
        if dismissalDragTranslation.height == 0 {
            if let asset = session.selectedAsset,
               asset.mediaKind != .video,
               let transitionImage = dismissalTransitionImage(
                   for: asset,
                   targetPixels: MediaPixelSize(
                       width: Int(max(1, viewportSize.width * displayScale)),
                       height: Int(max(1, viewportSize.height * displayScale))
                   )
               )
            {
                let imageRect = selectedRenderedImageRect(in: mediaRect)
                let anchor = AssetViewerDismissalGeometry.anchor(
                    startLocation: startLocation,
                    viewportSize: viewportSize
                )
                nativeDismissalController.begin(
                    image: transitionImage,
                    imageRect: imageRect,
                    viewportSize: viewportSize,
                    anchor: anchor,
                    backdropColor: isMemoryViewer ? .clear : .systemBackground
                )
                withTransaction(transaction) {
                    nativeDismissalTransitionActive = true
                    dismissalDragStartLocation = startLocation
                    infoDragTranslation = 0
                }
                beginReturningTimelineTransition(for: asset)
                updateNativeDismissal(
                    translation: translation,
                    viewportHeight: viewportSize.height
                )
                return
            }
            if let asset = session.selectedAsset {
                beginReturningTimelineTransition(for: asset)
            }
        }
        withTransaction(transaction) {
            if dismissalViewerRect == nil {
                dismissalViewerRect = viewerRect
            }
            dismissalDragStartLocation = startLocation
            dismissalDragTranslation = CGSize(
                width: translation.width,
                height: isMemoryViewer
                    ? translation.height
                    : max(0, translation.height)
            )
            dismissalBackdropOpacity = AssetViewerDismissalGeometry.backgroundOpacity(
                translationHeight: AssetViewerDismissalGeometry.dismissalDistance(
                    translationHeight: translation.height,
                    allowsUpward: isMemoryViewer
                ),
                viewportHeight: viewportSize.height
            )
            infoDragTranslation = 0
        }
    }

    private func updateNativeDismissal(
        translation: CGSize,
        viewportHeight: CGFloat
    ) {
        let directedTranslation = CGSize(
            width: translation.width,
            height: isMemoryViewer ? translation.height : max(0, translation.height)
        )
        let dismissalDistance = AssetViewerDismissalGeometry.dismissalDistance(
            translationHeight: translation.height,
            allowsUpward: isMemoryViewer
        )
        nativeDismissalController.update(
            translation: directedTranslation,
            scale: AssetViewerDismissalGeometry.scale(
                translationHeight: dismissalDistance,
                viewportHeight: viewportHeight
            ),
            backdropOpacity: AssetViewerDismissalGeometry.backgroundOpacity(
                translationHeight: dismissalDistance,
                viewportHeight: viewportHeight
            )
        )
    }

    private var openingBlocksInput: Bool {
        openingIsActive && !openingInputReady
    }

    private func beginOpeningAnimation() {
        openingTask?.cancel()
        openingGeneration += 1
        openingInputReady = false
        openingDrag = AssetViewerOpeningDrag()
        returnsThroughOpening = false
        openingReturnTarget = nil
        let generation = openingGeneration
        guard sourceTarget != nil || dismissalTarget(route.selectedAsset.id) != nil else {
            #if DEBUG
                ViewerOpeningDiagnostics.mark(.animationStarted, token: openingDiagnosticsToken)
            #endif
            openingProgress = 1
            openingIsActive = false
            resumeMemoryAutoRotation()
            return
        }
        guard !reduceMotion else {
            #if DEBUG
                ViewerOpeningDiagnostics.mark(.animationStarted, token: openingDiagnosticsToken)
            #endif
            openingProgress = 1
            openingIsActive = false
            return
        }
        openingTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, openingGeneration == generation, !isDismissing else { return }
            #if DEBUG
                ViewerOpeningDiagnostics.mark(.animationStarted, token: openingDiagnosticsToken)
            #endif
            if isMemoryViewer {
                withAnimation(.easeOut(duration: 0.28)) {
                    openingProgress = 1
                }
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, openingGeneration == generation, !isDismissing else { return }
                openingIsActive = false
                resumeMemoryAutoRotation()
                return
            }
            // Input follows the perceptual duration; source pixels survive the settling tail.
            var transaction = Transaction(animation: AssetViewerTransitionMotion.opening)
            transaction.addAnimationCompletion(criteria: .logicallyComplete) {
                guard openingGeneration == generation, openingIsActive, !isDismissing else { return }
                openingInputReady = true
                #if DEBUG
                    LiveDeviceAcceptanceProbe.current?.detailInteractiveReady(id: mediaViewerID)
                #endif
            }
            transaction.addAnimationCompletion(criteria: .removed) {
                guard openingGeneration == generation, openingIsActive, !isDismissing else { return }
                var settled = Transaction(animation: nil)
                settled.disablesAnimations = true
                withTransaction(settled) {
                    if openingDrag.openingSettled() {
                        openingIsActive = false
                    }
                }
            }
            withTransaction(transaction) { openingProgress = 1 }
        }
    }

    private func cancelOpeningDrag() {
        guard !isDismissing, openingDrag.isActive, !openingDrag.isCancelling else { return }
        let generation = openingDrag.generation
        withAnimation(AssetViewerTransitionMotion.returning, completionCriteria: .removed) {
            _ = openingDrag.beginCancellation()
            dismissalBackdropOpacity = 1
        } completion: {
            guard !isDismissing else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if openingDrag.finishCancellation(generation: generation) {
                    openingIsActive = false
                }
            }
            if !openingDrag.isActive {
                returningTimelineThumbnailChanged(nil)
                returningLivePhotoBadgeChanged(nil)
            }
        }
    }

    private func completeOpeningDragDismissal() {
        guard !isDismissing, let asset = session.selectedAsset else { return }
        let target = dismissalTarget(asset.id)
        beginReturnSourceTracking(assetID: asset.id, target: target)
        let generation = openingGeneration + 1
        openingTask?.cancel()
        // Retarget the still-mounted opening hero, including its crop. There
        // is no full-size snapshot handoff and no wait for the opening tail.
        withAnimation(AssetViewerTransitionMotion.returning, completionCriteria: .removed) {
            openingGeneration = generation
            isDismissing = true
            returnsThroughOpening = true
            openingReturnTarget = target
            isLandingDismissal = true
            openingDrag.beginReturn()
            openingProgress = target == nil ? 1 : 0
            dismissalBackdropOpacity = 0
            if target == nil {
                dismissalAssetOpacity = 0
            }
        } completion: {
            guard openingGeneration == generation, isDismissing else { return }
            finishTimelineLanding(fillsFrame: target?.fillsFrame == true, usesNativeSurface: false)
        }
        releaseViewerInputForReturn()
    }

    private func replaceMemoryRoute() {
        guard isMemoryViewer else { return }
        openingTask?.cancel()
        openingGeneration += 1
        let originalAssets = session.assets.filter {
            fullResolutionRequestIDs[$0.id] != nil
        }
        neighborLoadTask?.cancel()
        pagerSelectionTask?.cancel()
        memoryAutoAdvanceTask?.cancel()
        memoryWrapTask?.cancel()
        nativeDismissalController.reset()

        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            session.replaceMemoryRoute(route)
            pagerPosition = route.selectedAsset.id
            pagerWindowCenterID = route.selectedAsset.id
            pagerPhase = .idle
            zoomedAssetID = nil
            livePhotoPlaybackAssetID = nil
            memoryAssetPressActive = false
            memoryWrapOpacity = 1
            memoryIsWrapping = false
            openingIsActive = false
            openingProgress = 1
            isDismissing = false
            dismissalDragTranslation = .zero
            dismissalDragStartLocation = .zero
            dismissalViewerRect = nil
            dismissalBackdropOpacity = 1
            dismissalLandingScale = nil
            dismissalLandingTranslation = nil
            dismissalLandingCornerRadius = 0
            dismissalCropTargetSize = nil
            dismissalCropProgress = 0
            dismissalAssetOpacity = 1
            nativeDismissalTransitionActive = false
            isLandingDismissal = false
            fullResolutionRequestIDs.removeAll()
            fullResolutionLoadErrors.removeAll()
            livePhotoMotionByteCounts.removeAll()
        }
        updateViewerPrefetch()
        syncVideoPlaybackSession()
        resetMemoryAutoRotation()
        guard !originalAssets.isEmpty else { return }
        Task { @MainActor in
            media.removeViewerOriginalCache(for: originalAssets)
            await media.removeViewerLivePhotoMotionCache()
        }
    }

    private func completeDragDismissal(
        viewportSize: CGSize,
        viewportOrigin: CGPoint,
        mediaRect: CGRect
    ) {
        guard !isDismissing else { return }
        defer { releaseViewerInputForReturn() }
        pauseMemoryAutoRotation()
        memoryWrapTask?.cancel()
        memoryWrapTask = nil
        memoryIsWrapping = false
        memoryWrapOpacity = 1
        isDismissing = true
        guard let asset = session.selectedAsset else {
            closeWithoutAnimation()
            return
        }
        beginReturningTimelineTransition(for: asset)
        guard !reduceMotion else {
            closeWithoutAnimation()
            return
        }
        let destination = dismissalTarget(asset.id)
        if !isMemoryViewer {
            beginReturnSourceTracking(assetID: asset.id, target: destination)
        }
        let target = destination?.imageFrame.offsetBy(
            dx: -viewportOrigin.x,
            dy: -viewportOrigin.y
        ) ?? CGRect(
            x: viewportSize.width / 2 - 40,
            y: viewportSize.height - 120,
            width: 80,
            height: 80
        )
        let imageRect = selectedRenderedImageRect(in: mediaRect)
        let anchor = AssetViewerDismissalGeometry.anchor(
            startLocation: dismissalDragStartLocation,
            viewportSize: viewportSize
        )
        if !nativeDismissalController.isActive,
           asset.mediaKind != .video,
           let transitionImage = dismissalTransitionImage(
               for: asset,
               targetPixels: MediaPixelSize(
                   width: Int(max(1, viewportSize.width * displayScale)),
                   height: Int(max(1, viewportSize.height * displayScale))
               )
           )
        {
            nativeDismissalController.begin(
                image: transitionImage,
                imageRect: imageRect,
                viewportSize: viewportSize,
                anchor: anchor,
                backdropColor: isMemoryViewer ? .clear : .systemBackground
            )
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                nativeDismissalTransitionActive = true
            }
        }
        let landing = AssetViewerDismissalGeometry.landingTransform(
            imageRect: imageRect,
            targetRect: target,
            viewportSize: viewportSize,
            anchor: anchor,
            fillsTarget: destination?.fillsFrame == true
        )
        let generation = openingGeneration
        if nativeDismissalController.isActive {
            let cropSize = destination?.fillsFrame == true
                ? AssetViewerDismissalGeometry.sourceCropSize(
                    imageRect: imageRect,
                    targetRect: target,
                    landingScale: landing.scale
                )
                : imageRect.size
            let cropRect = CGRect(
                x: imageRect.midX - cropSize.width / 2,
                y: imageRect.midY - cropSize.height / 2,
                width: cropSize.width,
                height: cropSize.height
            )
            nativeDismissalController.complete(
                translation: landing.translation,
                scale: landing.scale,
                maskRect: cropRect,
                cornerRadius: (destination?.cornerRadius ?? 0)
                    / max(landing.scale, 0.04),
                duration: isMemoryViewer ? 0.28 : AssetViewerTransitionMotion.returnDuration,
                bounce: isMemoryViewer ? nil : CGFloat(AssetViewerTransitionMotion.returnBounce)
            ) {
                guard !isMemoryViewer, openingGeneration == generation, isDismissing else { return }
                finishTimelineLanding(fillsFrame: destination?.fillsFrame == true, usesNativeSurface: true)
            }
            withAnimation(.easeInOut(duration: 0.45)) {
                isLandingDismissal = true
            }
            guard isMemoryViewer else { return }
            dismissalLandingTask = Task { @MainActor in
                if destination?.fillsFrame == true {
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    returningTimelineThumbnailChanged(nil)
                    nativeDismissalController.fadeImageOut(duration: 0.12)
                    try? await Task.sleep(for: .milliseconds(200))
                } else {
                    try? await Task.sleep(for: .milliseconds(500))
                }
                guard !Task.isCancelled else { return }
                closeWithoutAnimation()
            }
            return
        }
        if destination?.fillsFrame == true {
            dismissalCropTargetSize = AssetViewerDismissalGeometry.sourceCropSize(
                imageRect: imageRect,
                targetRect: target,
                landingScale: landing.scale
            )
        }
        let landingAnimation: Animation = isMemoryViewer
            ? .easeOut(duration: 0.28)
            : AssetViewerTransitionMotion.returning
        withAnimation(landingAnimation, completionCriteria: .removed) {
            if !isMemoryViewer {
                isLandingDismissal = true
            }
            dismissalLandingScale = landing.scale
            dismissalLandingTranslation = landing.translation
            dismissalBackdropOpacity = 0
            dismissalLandingCornerRadius = (destination?.cornerRadius ?? 0)
                / max(landing.scale, 0.04)
        } completion: {
            guard !isMemoryViewer, openingGeneration == generation, isDismissing else { return }
            finishTimelineLanding(fillsFrame: destination?.fillsFrame == true, usesNativeSurface: false)
        }
        if destination?.fillsFrame == true {
            dismissalCropProgress = 1
        }
        guard isMemoryViewer else { return }
        withAnimation(.easeInOut(duration: 0.45)) {
            isLandingDismissal = true
        }
        dismissalLandingTask = Task { @MainActor in
            if destination?.fillsFrame == true {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                returningTimelineThumbnailChanged(nil)
                withAnimation(.easeInOut(duration: 0.12)) {
                    dismissalAssetOpacity = 0
                }
                try? await Task.sleep(for: .milliseconds(200))
            } else {
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard !Task.isCancelled else { return }
            closeWithoutAnimation()
        }
    }

    private func beginReturnSourceTracking(assetID: String, target: AssetViewerDismissalTarget?) {
        let resolve = dismissalTarget
        returnSource?.begin(target: target, current: { resolve(assetID) })
    }

    private func finishTimelineLanding(fillsFrame: Bool, usesNativeSurface: Bool) {
        guard fillsFrame else {
            closeWithoutAnimation()
            return
        }
        if usesNativeSurface {
            returningTimelineThumbnailChanged(nil)
            nativeDismissalController.fadeImageOut(duration: 0.12) {
                closeWithoutAnimation()
            }
        } else {
            withAnimation(.easeInOut(duration: 0.12), completionCriteria: .removed) {
                returningTimelineThumbnailChanged(nil)
                dismissalAssetOpacity = 0
            } completion: {
                closeWithoutAnimation()
            }
        }
    }

    private func releaseViewerInputForReturn() {
        // Release playback before another viewer can acquire the audio session.
        // The mounted hero continues its return independently of input/media.
        videoPlaybackSession?.close()
        livePhotoPlaybackAssetID = nil
        livePhotoSoundEnabled = false
        neighborLoadTask?.cancel()
        pagerSelectionTask?.cancel()
        media.cancelViewerPrefetching()
        dismissalBegan()
    }

    private func closeWithoutAnimation() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { close() }
    }

    private func cancelDismissalInteraction() {
        guard isDismissalInteractionActive else { return }
        if nativeDismissalController.isActive {
            returningLivePhotoBadgeChanged(nil)
            dismissalThumbnailRevealTask?.cancel()
            nativeDismissalController.cancel(duration: 0.32) {
                guard !isDismissing else { return }
                returningTimelineThumbnailChanged(nil)
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    nativeDismissalTransitionActive = false
                    dismissalDragStartLocation = .zero
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(16))
                    guard !nativeDismissalController.isActive,
                          !nativeDismissalTransitionActive,
                          !isDismissing
                    else { return }
                    nativeDismissalController.reset()
                    resumeVideoAfterCancelledDismissalIfNeeded()
                    resumeMemoryAutoRotation()
                }
            }
            return
        }
        withAnimation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.1)) {
            dismissalDragTranslation = .zero
            dismissalDragStartLocation = .zero
            dismissalBackdropOpacity = 1
        }
        dismissalViewerRect = nil
        resumeVideoAfterCancelledDismissalIfNeeded()
        returningLivePhotoBadgeChanged(nil)
        dismissalThumbnailRevealTask?.cancel()
        dismissalThumbnailRevealTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled, !isDismissing else { return }
            returningTimelineThumbnailChanged(nil)
            dismissalThumbnailRevealTask = nil
            resumeMemoryAutoRotation()
        }
    }

    private var infoPresentationProgress: CGFloat {
        guard !reduceMotion else { return showsInfo ? 1 : 0 }
        let revealDistance: CGFloat = 160
        let progress = showsInfo
            ? 1 - max(0, infoDragTranslation) / revealDistance
            : max(0, -infoDragTranslation) / revealDistance
        return min(1, max(0, progress))
    }

    private var isDismissalInteractionActive: Bool {
        openingDrag.isActive || nativeDismissalTransitionActive || dismissalDragTranslation.height > 0
    }

    private var shouldHideStatusBar: Bool {
        guard !videoRoutePickerPresented, !isLandingDismissal else { return false }
        if session.isVideoPlayback, videoFirstFrameReady, !showsInfo,
           !isDismissalInteractionActive, !isDismissing
        {
            return !videoControlsVisible
        }
        return isDismissalInteractionActive || isDismissing || (!chromeVisible && !showsInfo)
    }

    private func resolvedSafeAreaInsets(
        safeGeometry: GeometryProxy,
        safeFrame: CGRect,
        fullFrame: CGRect
    ) -> EdgeInsets {
        EdgeInsets(
            top: max(safeGeometry.safeAreaInsets.top, safeFrame.minY - fullFrame.minY, 0),
            leading: max(safeGeometry.safeAreaInsets.leading, safeFrame.minX - fullFrame.minX, 0),
            bottom: max(safeGeometry.safeAreaInsets.bottom, fullFrame.maxY - safeFrame.maxY, 0),
            trailing: max(safeGeometry.safeAreaInsets.trailing, fullFrame.maxX - safeFrame.maxX, 0)
        )
    }

    private func updateViewerPrefetch() {
        guard !isDismissing else { return }
        guard let selectedIndex = session.selectedIndex,
              let viewerPreviewTargetPixels
        else {
            media.cancelViewerPrefetching()
            return
        }
        let descriptors = [-1, 1, -2, 2]
            .compactMap { offset -> TimelineAssetSummary? in
                let index = selectedIndex + offset
                guard session.assets.indices.contains(index) else { return nil }
                return session.assets[index]
            }
            .map {
                MediaLibraryController.viewerPreviewDescriptor(
                    for: $0,
                    targetPixels: viewerPreviewTargetPixels
                )
            }
        media.updateViewerPrefetch(descriptors)
    }

    private func scheduleNeighborLoading(for assetID: String) {
        neighborLoadTask?.cancel()
        neighborLoadTask = Task {
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, session.selectedAssetID == assetID else { return }
            await session.loadNeighborsIfNeeded()
        }
    }

    private func schedulePagerSelectionSync(_ assetID: String?) {
        pagerSelectionTask?.cancel()
        guard let assetID, assetID != session.selectedAssetID else { return }
        pagerSelectionTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled,
                  pagerPhase == .idle, pagerPosition == assetID
            else { return }
            await preloadCachedAssetDetails([assetID])
            guard !Task.isCancelled,
                  pagerPhase == .idle,
                  pagerPosition == assetID,
                  session.selectImmediately(assetID)
            else { return }
            recenterPagerWindowIfNeeded(on: assetID)
            scheduleNeighborLoading(for: assetID)
        }
    }

    private func selectPagerAsset(
        _ assetID: String,
        updatesPosition: Bool = true
    ) {
        if updatesPosition {
            pagerPosition = assetID
        }
        guard session.selectImmediately(assetID) else { return }
        // Memory advances animate within the existing page window. Mutating
        // that window with animations disabled here cancels the same scroll
        // transaction; recenter after its idle callback instead. Immediate
        // jumps outside the window and Reduce Motion still need a new window.
        if !isMemoryViewer || reduceMotion || !pagerWindowAssets.contains(where: { $0.id == assetID }) {
            recenterPagerWindowIfNeeded(on: assetID)
        }
        scheduleNeighborLoading(for: assetID)
    }

    private var pagerWindowAssets: ArraySlice<TimelineAssetSummary> {
        let centerIndex = session.assets.firstIndex(where: { $0.id == pagerWindowCenterID })
            ?? session.selectedIndex
            ?? session.assets.startIndex
        let lower = max(session.assets.startIndex, centerIndex - pagerWindowRadius)
        let upper = min(session.assets.endIndex, centerIndex + pagerWindowRadius + 1)
        return session.assets[lower ..< upper]
    }

    private func recenterPagerWindowIfNeeded(on assetID: String) {
        let window = pagerWindowAssets
        guard pagerWindowCenterID != assetID,
              let selectedIndex = session.assets.firstIndex(where: { $0.id == assetID }),
              let lower = window.indices.first,
              let upper = window.indices.last,
              selectedIndex - lower <= 1 || upper - selectedIndex <= 1
        else { return }

        logMemoryPlayback("window-recenter-start")

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            pagerWindowCenterID = assetID
            pagerPosition = assetID
        }
        logMemoryPlayback("window-recenter-finish")
    }

    private func logMemoryPlayback(_ event: String) {
        #if DEBUG
            guard isMemoryViewer else { return }
            let window = pagerWindowAssets
            let positionIndex = session.assets.firstIndex { $0.id == pagerPosition } ?? -1
            let centerIndex = session.assets.firstIndex { $0.id == pagerWindowCenterID } ?? -1
            let runningMs = memoryAutoStartedAt.map { Int(Date.now.timeIntervalSince($0) * 1000) } ?? 0
            Self.memoryLogger.debug(
                "Memory playback event=\(event, privacy: .public) timestampMs=\(Int64(Date.now.timeIntervalSince1970 * 1000)) count=\(session.assets.count) index=\(session.selectedIndex ?? -1) positionIndex=\(positionIndex) centerIndex=\(centerIndex) phase=\(String(describing: pagerPhase), privacy: .public) window=\(window.startIndex)..<\(window.endIndex) canRun=\(memoryAutoRotationCanRun) elapsedMs=\(Int(memoryAutoElapsed * 1000)) runningMs=\(runningMs) opening=\(openingIsActive) wrapping=\(memoryIsWrapping) pressed=\(memoryAssetPressActive) zoomed=\(zoomedAssetID != nil) scene=\(String(describing: scenePhase), privacy: .public)"
            )
        #endif
    }

    private func updateInfoContentHeight(_ height: CGFloat, for assetID: String) {
        let measuredHeight = ceil(height)
        guard measuredHeight > 0,
              abs(measuredHeight - (infoContentHeightsByAssetID[assetID] ?? 0)) >= 1
        else { return }
        infoContentHeightsByAssetID[assetID] = measuredHeight
    }

    private func infoContentHeight(for assetID: String) -> CGFloat {
        infoContentHeightsByAssetID[assetID] ?? 220
    }

    private func toggleChrome() {
        guard !showsInfo else { return }
        withAnimation(chromeAnimation) {
            chromeVisible.toggle()
        }
    }

    private func fullResolutionState(
        for asset: TimelineAssetSummary
    ) -> AssetViewerFullResolutionState? {
        guard asset.mediaKind != .video else { return nil }
        if renderedImageMetadataByAssetID[asset.id]?.source == .original {
            return .loaded
        }
        if let error = fullResolutionLoadErrors[asset.id] {
            return .failed(error)
        }
        if fullResolutionRequestIDs[asset.id] != nil {
            return .loading
        }
        return .available
    }

    private func renderedImageMetadataForInfo(
        for asset: TimelineAssetSummary
    ) -> AssetViewerRenderedImageMetadata? {
        guard let metadata = renderedImageMetadataByAssetID[asset.id] else { return nil }
        guard metadata.source == .original,
              asset.livePhotoVideoID != nil
        else { return metadata }
        return metadata.includingMotion(byteCount: livePhotoMotionByteCounts[asset.id])
    }

    private func videoPlaybackMetadata(
        for asset: TimelineAssetSummary
    ) -> AssetViewerVideoPlaybackMetadata? {
        guard asset.id == videoPlaybackSession?.assetID,
              let metadata = videoPlaybackSession?.metadata
        else { return nil }
        let dynamicRange: AssetViewerVideoDynamicRange = switch metadata.dynamicRange {
        case .sdr: .sdr
        case .hdr: .hdr
        case .dolbyVision: .dolbyVision
        }
        return AssetViewerVideoPlaybackMetadata(
            fileSizeBytes: metadata.fileSizeBytes,
            pixelSize: metadata.pixelSize,
            frameRate: metadata.frameRate,
            videoCodec: metadata.videoCodec,
            videoBitrate: metadata.videoBitrate,
            audioCodec: metadata.audioCodec,
            dynamicRange: dynamicRange
        )
    }

    private func updateVideoNowPlayingTitle() {
        guard let playback = videoPlaybackSession,
              playback.assetID == session.selectedAssetID else { return }
        let detail = selectedAssetDetail.flatMap { $0.id == playback.assetID ? $0 : nil }
        playback.updateNowPlayingTitle(filename: detail?.originalFileName, caption: detail?.description)
    }

    private func seedVideoNowPlayingArtwork() {
        guard let asset = session.selectedAsset,
              let playback = videoPlaybackSession, playback.assetID == asset.id else { return }
        let cached = viewerPreviewTargetPixels.flatMap { media.cachedViewerTransitionImage(for: asset, targetPixels: $0) }
        let captured = asset.id == route.selectedAsset.id ? sourceImage : nil
        if let image = cached ?? captured {
            playback.updateNowPlayingArtwork(image, onlyIfMissing: true)
        }
    }

    private func syncVideoPlaybackSession(ordinaryAutoplay: Bool = true) {
        guard playbackOwnerSession == media.playbackSessionGeneration else {
            videoPlaybackSession?.close(); videoPlaybackSession = nil; return
        }
        guard let selectedAsset = session.selectedAsset,
              selectedAsset.mediaKind == .video
        else {
            videoPlaybackSession?.close()
            videoPlaybackSession = nil
            videoFirstFrameReady = false
            videoControlsVisible = true
            videoRoutePickerPresented = false
            resumesVideoAfterCancelledDismissal = false
            return
        }
        guard videoPlaybackSession?.assetID != selectedAsset.id else { return }
        videoPlaybackSession?.close()
        videoFirstFrameReady = false
        videoControlsVisible = true
        videoRoutePickerPresented = false
        resumesVideoAfterCancelledDismissal = false
        videoPreparationAutoplay = ordinaryAutoplay
        videoPlaybackSession = VideoPlaybackSession(assetID: selectedAsset.id, revision: selectedAsset.thumbnailRevision)
    }

    private func pauseVideoForDismissalIfNeeded() {
        guard !resumesVideoAfterCancelledDismissal,
              let videoPlaybackSession,
              videoPlaybackSession.isPlaybackIntended
        else { return }
        resumesVideoAfterCancelledDismissal = true
        videoPlaybackSession.pause()
    }

    private func resumeVideoAfterCancelledDismissalIfNeeded() {
        guard resumesVideoAfterCancelledDismissal,
              let videoPlaybackSession
        else { return }
        Task { @MainActor in
            guard resumesVideoAfterCancelledDismissal, scenePhase == .active,
                  UIApplication.shared.applicationState == .active else { return }
            resumesVideoAfterCancelledDismissal = false
            await videoPlaybackSession.play()
        }
    }

    private func requestFullResolution(for assetID: String) {
        fullResolutionLoadErrors.removeValue(forKey: assetID)
        fullResolutionRequestIDs[assetID, default: 0] += 1
    }

    private func mediaTapped() {
        guard !isMemoryViewer else { return }
        if showsInfo {
            setInfoVisible(false)
        } else {
            toggleChrome()
        }
    }

    private func videoReadyForDisplayChanged(_ isReady: Bool) {
        let resolved = ViewerVideoReadiness.resolved(
            current: videoFirstFrameReady,
            reported: isReady
        )
        guard resolved != videoFirstFrameReady else { return }
        withAnimation(chromeAnimation) {
            videoFirstFrameReady = resolved
            videoControlsVisible = resolved
            chromeVisible = showsInfo || !resolved
        }
    }

    private func videoControlVisibilityChanged(_: Bool) {
        guard !showsInfo, chromeVisible else { return }
        withAnimation(chromeAnimation) {
            chromeVisible = false
        }
    }

    private func videoRoutePresentationChanged(_ presented: Bool) {
        guard presented != videoRoutePickerPresented else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: presented ? 0.12 : 0.24)) {
            videoRoutePickerPresented = presented
        }
    }

    @ViewBuilder
    private func videoPreparationOverlay(
        session: VideoPlaybackSession,
        mediaRect: CGRect,
        isVisible: Bool
    ) -> some View {
        if isVisible {
            let hasFailed = if case .failed = session.phase {
                true
            } else {
                false
            }
            if case let .failed(failure) = session.phase {
                VStack(spacing: 10) {
                    Text(L10n.string(session.panoramaMessage ?? videoPlaybackFailureMessage(failure)))
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                    if failure.allowsRetry {
                        Button("Retry") {
                            Task { @MainActor in
                                guard !isDismissing, playbackOwnerSession == media.playbackSessionGeneration,
                                      videoPlaybackSession === session, !session.isClosed else { return }
                                let expectedContext = videoConnectionContext
                                await loadAssetDetail(session.assetID)
                                guard !Task.isCancelled, videoPlaybackSession === session, !session.isClosed,
                                      videoConnectionContext == expectedContext, playbackOwnerSession == expectedContext.login,
                                      self.session.selectedAssetID == session.assetID,
                                      let detail = selectedAssetDetail, detail.id == session.assetID,
                                      let selected = self.session.selectedAsset else { return }
                                let kind = await media.panoramaVideoKind(for: selected, filename: detail.originalFileName)
                                guard !Task.isCancelled, videoPlaybackSession === session, !session.isClosed,
                                      videoConnectionContext == expectedContext, playbackOwnerSession == expectedContext.login,
                                      self.session.selectedAssetID == session.assetID else { return }
                                session.configurePanorama(kind, originalBitrate: Self.originalVideoBitrate(asset: selected, detail: detail))
                                await session.retry(using: media)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("asset-viewer-video-retry")
                    }
                }
                .padding(18)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .frame(maxWidth: min(320, mediaRect.width - 48))
                .position(x: mediaRect.midX, y: mediaRect.midY)
            }
            if session.isPanorama, session.phase == .paused {
                Button {
                    Task { await session.play() }
                } label: {
                    Label("播放全景视频", systemImage: "play.fill")
                        .padding(18)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("asset-viewer-panorama-play")
                .position(x: mediaRect.midX, y: mediaRect.midY)
            }
            if session.isPanorama, session.phase == .preparing {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(session.panoramaMessage ?? "正在准备全景视频…")
                        .font(.footnote)
                    Button("暂停") { session.pause() }
                        .buttonStyle(.bordered)
                }
                .padding(18)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .position(x: mediaRect.midX, y: mediaRect.midY)
            }
            RemmichLoadingOverlay(
                isLoading: !session.isPanorama && session.phase != .paused && ViewerVideoReadiness.showsLoading(isReadyForDisplay: videoFirstFrameReady,
                                                                                                                hasFailed: hasFailed),
                label: "Preparing video"
            )
            .position(x: mediaRect.midX, y: mediaRect.midY)
        }
    }

    private func videoPlaybackFailureMessage(_ failure: VideoPlaybackFailure) -> String {
        switch failure {
        case .authentication:
            "The connection is no longer authorized."
        case .unavailable:
            "This video is no longer available."
        case .network:
            "The video stream was interrupted."
        case .unsupportedMedia:
            "This video format cannot be played on this device."
        case .playbackServiceReset:
            "Video playback was interrupted by the system."
        case .invalidRange:
            "The server returned an invalid video range."
        case .audioSession:
            "Audio playback could not be started."
        case .firstFrameTimedOut:
            "The first video frame did not become ready."
        case .photoSourcePending:
            "The video's Photos source is not confirmed yet. Please retry."
        case .connectionRequired:
            "Waiting for a reachable Immich endpoint."
        case .unknown:
            "This video is currently unavailable."
        }
    }

    private func setInfoVisible(_ visible: Bool) {
        guard visible != showsInfo else { return }
        withAnimation(infoAnimation) {
            chromeVisible = visible || !videoFirstFrameReady
            infoDragTranslation = 0
            showsInfo = visible
        }
    }

    private func settleInfoGesture(visible: Bool) {
        withAnimation(infoAnimation) {
            chromeVisible = visible || !videoFirstFrameReady
            infoDragTranslation = 0
            showsInfo = visible
        }
    }

    private func applyInfoSwipe(translation: CGFloat, predicted: CGFloat) {
        settleInfoGesture(visible: AssetViewerInfoGesture.targetVisibility(shown: showsInfo, translation: translation, predicted: predicted))
    }

    private var infoAnimation: Animation? {
        reduceMotion ? nil : .spring(duration: 0.38, bounce: 0.08)
    }

    private var chromeAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.28)
    }

    private func loadSelectedAssetDetail() async {
        let assetID = session.selectedAssetID
        await loadAssetDetail(assetID)
        guard !Task.isCancelled, session.selectedAssetID == assetID, showsInfo,
              let selectedIndex = session.selectedIndex
        else { return }

        let neighborIndices = [selectedIndex - 1, selectedIndex + 1]
            .filter(session.assets.indices.contains)
        for index in neighborIndices {
            await loadAssetDetail(session.assets[index].id)
            guard !Task.isCancelled, session.selectedAssetID == assetID, showsInfo else { return }
        }
    }

    private func preloadCachedAssetDetails(_ assetIDs: [String]) async {
        for assetID in assetIDs {
            guard !Task.isCancelled else { return }
            guard detailStates[assetID] == nil,
                  !cachedDetailMissAssetIDs.contains(assetID)
            else { continue }

            let cachedDetail = await assetDetails.cachedAssetDetail(id: assetID)
            guard !Task.isCancelled else { return }
            guard detailStates[assetID] == nil else { continue }
            if let cachedDetail {
                detailStates[assetID] = .loaded(cachedDetail)
            } else {
                cachedDetailMissAssetIDs.insert(assetID)
            }
        }
    }

    private func loadAssetDetail(_ assetID: String) async {
        guard !refreshedDetailAssetIDs.contains(assetID) else { return }
        let cachedDetail: AssetDetail?
        if case let .loaded(detail)? = detailStates[assetID] {
            cachedDetail = detail
        } else if cachedDetailMissAssetIDs.contains(assetID) {
            cachedDetail = nil
        } else {
            cachedDetail = await assetDetails.cachedAssetDetail(id: assetID)
            guard !Task.isCancelled else { return }
            if cachedDetail == nil {
                cachedDetailMissAssetIDs.insert(assetID)
            }
        }
        if let cachedDetail {
            if detailStates[assetID] != .loaded(cachedDetail) {
                detailStates[assetID] = .loaded(cachedDetail)
            }
        } else if detailStates[assetID] == nil {
            detailStates[assetID] = .loading
        }
        do {
            let detail = try await assetDetails.assetDetail(id: assetID)
            guard !Task.isCancelled else { return }
            if detailStates[assetID] != .loaded(detail) {
                detailStates[assetID] = .loaded(detail)
            }
            refreshedDetailAssetIDs.insert(assetID)
        } catch is CancellationError {
            if cachedDetail == nil, case .loading? = detailStates[assetID] {
                detailStates[assetID] = .idle
            }
            return
        } catch {
            guard !Task.isCancelled else {
                if cachedDetail == nil, case .loading? = detailStates[assetID] {
                    detailStates[assetID] = .idle
                }
                return
            }
            if cachedDetail == nil {
                detailStates[assetID] = .failed(error.localizedDescription)
            }
        }
    }

    private func detailState(for assetID: String) -> AssetViewerDetailState {
        detailStates[assetID] ?? .idle
    }

    private func retryDetail(for assetID: String) {
        guard assetID == session.selectedAssetID else { return }
        refreshedDetailAssetIDs.remove(assetID)
        detailStates[assetID] = .idle
        Task { await loadAssetDetail(assetID) }
    }
}

nonisolated enum AssetViewerMediaGeometry {
    static func animatesFitChanges(infoDragTranslation: CGFloat) -> Bool {
        infoDragTranslation == 0
    }

    static func mediaRect(
        viewportSize: CGSize,
        safeAreaInsets: UIEdgeInsets,
        infoProgress: CGFloat,
        topChromeHeight: CGFloat,
        shownInfoBottomInset: CGFloat
    ) -> CGRect {
        let progress = min(1, max(0, infoProgress))
        let leadingInset = safeAreaInsets.left * progress
        let trailingInset = safeAreaInsets.right * progress
        let topInset = (safeAreaInsets.top + topChromeHeight) * progress
        let bottomInset = (safeAreaInsets.bottom + shownInfoBottomInset) * progress
        return CGRect(
            x: leadingInset,
            y: topInset,
            width: max(1, viewportSize.width - leadingInset - trailingInset),
            height: max(1, viewportSize.height - topInset - bottomInset)
        )
    }

    static func landscapeVideoInfoRect(
        viewportSize: CGSize,
        safeAreaInsets: UIEdgeInsets,
        infoProgress: CGFloat,
        topChromeHeight: CGFloat
    ) -> CGRect {
        let progress = min(1, max(0, infoProgress))
        let leadingInset = safeAreaInsets.left * progress
        let trailingInset = safeAreaInsets.right * progress
        let topInset = (safeAreaInsets.top + topChromeHeight) * progress
        let bottomInset = safeAreaInsets.bottom * progress
        return CGRect(
            x: leadingInset,
            y: topInset,
            width: max(1, viewportSize.width - leadingInset - trailingInset),
            height: max(1, viewportSize.height - topInset - bottomInset)
        )
    }

    static func renderedPixelRect(pixelSize: CGSize, in boundingRect: CGRect) -> CGRect {
        guard pixelSize.width.isFinite,
              pixelSize.height.isFinite,
              pixelSize.width > 0,
              pixelSize.height > 0,
              boundingRect.width > 0,
              boundingRect.height > 0
        else { return .zero }
        let scale = min(
            boundingRect.width / pixelSize.width,
            boundingRect.height / pixelSize.height
        )
        let fittedSize = CGSize(
            width: pixelSize.width * scale,
            height: pixelSize.height * scale
        )
        return CGRect(
            x: boundingRect.midX - fittedSize.width / 2,
            y: boundingRect.midY - fittedSize.height / 2,
            width: fittedSize.width,
            height: fittedSize.height
        )
    }
}

nonisolated enum AssetViewerMemoryGeometry {
    static func openingTransform(
        from source: CGRect,
        to destination: CGRect,
        progress: CGFloat
    ) -> (scale: CGSize, translation: CGSize) {
        guard destination.width > 0, destination.height > 0 else {
            return (CGSize(width: 1, height: 1), .zero)
        }
        let progress = min(max(progress, 0), 1)
        let remainder = 1 - progress
        return (
            CGSize(
                width: 1 + (source.width / destination.width - 1) * remainder,
                height: 1 + (source.height / destination.height - 1) * remainder
            ),
            CGSize(
                width: (source.midX - destination.midX) * remainder,
                height: (source.midY - destination.midY) * remainder
            )
        )
    }

    static func panelRect(
        viewportSize: CGSize,
        safeAreaInsets: UIEdgeInsets,
        bottomNavigationTop: CGFloat,
        memoryRowBottom: CGFloat,
        isPad: Bool
    ) -> CGRect {
        let horizontalMargin: CGFloat = isPad ? 32 : 16
        let availableWidth = max(
            1,
            viewportSize.width
                - safeAreaInsets.left
                - safeAreaInsets.right
                - horizontalMargin * 2
        )
        let width = isPad ? min(976, availableWidth) : availableWidth
        let fallbackNavigationHeight: CGFloat = isPad
            ? 72
            : (viewportSize.width > viewportSize.height ? 64 : 84)
        let resolvedNavigationTop = bottomNavigationTop > safeAreaInsets.top
            ? min(bottomNavigationTop, viewportSize.height - safeAreaInsets.bottom)
            : viewportSize.height - fallbackNavigationHeight
        let contentTop = safeAreaInsets.top
        let contentBottom = max(contentTop + 1, resolvedNavigationTop)
        let contentHeight = contentBottom - contentTop
        let minimumPanelHeight = min(contentHeight, 324)
        let resolvedMemoryRowBottom = memoryRowBottom > contentTop
            ? min(memoryRowBottom, contentBottom)
            : contentTop
        let outerVerticalPadding: CGFloat = isPad ? 20 : 16
        let desiredTop = resolvedMemoryRowBottom + outerVerticalPadding
        let desiredBottom = contentBottom - outerVerticalPadding
        let desiredHeight = desiredBottom - desiredTop
        let height = desiredHeight >= minimumPanelHeight
            ? desiredHeight
            : minimumPanelHeight
        let y = desiredHeight >= minimumPanelHeight
            ? desiredTop
            : contentTop + (contentHeight - height) / 2
        return CGRect(
            x: (viewportSize.width - width) / 2,
            y: y,
            width: width,
            height: height
        )
    }

    static func mediaRect(
        viewportSize: CGSize,
        safeAreaInsets: UIEdgeInsets,
        bottomNavigationTop: CGFloat,
        memoryRowBottom: CGFloat,
        isPad: Bool
    ) -> CGRect {
        let panel = panelRect(
            viewportSize: viewportSize,
            safeAreaInsets: safeAreaInsets,
            bottomNavigationTop: bottomNavigationTop,
            memoryRowBottom: memoryRowBottom,
            isPad: isPad
        )
        let mediaInset: CGFloat = isPad ? 32 : 24
        let headerHeight: CGFloat = 80
        return CGRect(
            x: panel.minX + mediaInset,
            y: panel.minY + headerHeight,
            width: max(1, panel.width - mediaInset * 2),
            height: max(220, panel.height - headerHeight - mediaInset)
        )
    }
}

nonisolated enum AssetViewerDismissalGeometry {
    private static let maximumScaleReduction: CGFloat = 0.18

    static func dismissalDistance(
        translationHeight: CGFloat,
        allowsUpward: Bool
    ) -> CGFloat {
        allowsUpward ? abs(translationHeight) : max(0, translationHeight)
    }

    static func backgroundOpacity(
        translationHeight: CGFloat,
        viewportHeight: CGFloat
    ) -> CGFloat {
        let revealDistance = max(160, min(320, viewportHeight * 0.35))
        return 1 - min(1, max(0, (translationHeight - 16) / revealDistance))
    }

    static func progress(translationHeight: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        let travel = max(160, min(320, viewportHeight * 0.35))
        return min(1, max(0, translationHeight) / travel)
    }

    static func scale(translationHeight: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        1 - maximumScaleReduction * progress(
            translationHeight: translationHeight,
            viewportHeight: viewportHeight
        )
    }

    static func anchor(startLocation: CGPoint, viewportSize: CGSize) -> UnitPoint {
        guard viewportSize.width > 0,
              viewportSize.height > 0,
              startLocation != .zero
        else { return .center }
        return UnitPoint(
            x: min(1, max(0, startLocation.x / viewportSize.width)),
            y: min(1, max(0, startLocation.y / viewportSize.height))
        )
    }

    static func landingTransform(
        imageRect: CGRect,
        targetRect: CGRect,
        viewportSize: CGSize,
        anchor: UnitPoint,
        fillsTarget: Bool = false,
        allowsUpscaling: Bool = false
    ) -> (scale: CGFloat, translation: CGSize) {
        guard imageRect.width > 0, imageRect.height > 0,
              targetRect.width > 0, targetRect.height > 0
        else { return (1, .zero) }
        let widthScale = targetRect.width / imageRect.width
        let heightScale = targetRect.height / imageRect.height
        let requestedScale = max(0.04, fillsTarget
            ? max(widthScale, heightScale)
            : min(widthScale, heightScale))
        let scale = allowsUpscaling ? requestedScale : min(1, requestedScale)
        let pivot = CGPoint(
            x: anchor.x * viewportSize.width,
            y: anchor.y * viewportSize.height
        )
        return (
            scale,
            CGSize(
                width: targetRect.midX - pivot.x - scale * (imageRect.midX - pivot.x),
                height: targetRect.midY - pivot.y - scale * (imageRect.midY - pivot.y)
            )
        )
    }

    static func sourceCropSize(
        imageRect: CGRect,
        targetRect: CGRect,
        landingScale: CGFloat
    ) -> CGSize {
        guard landingScale.isFinite, landingScale > 0,
              imageRect.width > 0, imageRect.height > 0,
              targetRect.width > 0, targetRect.height > 0
        else { return imageRect.size }
        return CGSize(
            width: min(imageRect.width, targetRect.width / landingScale),
            height: min(imageRect.height, targetRect.height / landingScale)
        )
    }

    static func croppedImageRect(
        _ imageRect: CGRect,
        targetSize: CGSize?,
        progress: CGFloat
    ) -> CGRect {
        guard let targetSize else { return imageRect }
        let amount = min(1, max(0, progress))
        let width = imageRect.width + (targetSize.width - imageRect.width) * amount
        let height = imageRect.height + (targetSize.height - imageRect.height) * amount
        return CGRect(
            x: imageRect.midX - width / 2,
            y: imageRect.midY - height / 2,
            width: width,
            height: height
        )
    }

    static func shouldComplete(
        translationHeight: CGFloat,
        predictedEndTranslationHeight: CGFloat,
        allowsLightDismissal: Bool = false
    ) -> Bool {
        // 给轻拉后松手保留可取消区；只有足够距离或明确向下甩动才退出。
        guard translationHeight.isFinite, predictedEndTranslationHeight.isFinite else { return false }
        if allowsLightDismissal {
            return translationHeight >= 18 || predictedEndTranslationHeight >= 60
        }
        return translationHeight >= 80 || (translationHeight >= 44 && predictedEndTranslationHeight >= 180)
    }
}

nonisolated enum AssetViewerDragAxis {
    case horizontal
    case vertical

    static func resolve(_ translation: CGSize, lockedAxis: Self? = nil) -> Self? {
        if let lockedAxis {
            return lockedAxis
        }
        let x = abs(translation.width)
        let y = abs(translation.height)
        // The memory press recognizer starts at touch-down; ignore tiny jitter.
        guard max(x, y) >= 16 else { return nil }
        if y > x * 1.2 {
            return .vertical
        }
        if x > y * 1.2 {
            return .horizontal
        }
        return nil
    }
}

nonisolated enum AssetViewerVerticalDragRouting {
    static func resolve(
        lockedRoute: AssetViewerVerticalDragRoute?,
        translationHeight: CGFloat,
        startLocation: CGPoint,
        mediaRect: CGRect,
        showsInfo: Bool,
        infoScrollDismissalBlocked: Bool = false,
        allowsUpwardDismissal: Bool = false
    ) -> AssetViewerVerticalDragRoute {
        if let lockedRoute {
            return lockedRoute
        }
        if showsInfo, !mediaRect.contains(startLocation), infoScrollDismissalBlocked {
            return .infoScroll
        }
        if showsInfo {
            return .infoPanel
        }
        guard translationHeight > 0
            || (allowsUpwardDismissal && translationHeight < 0)
        else { return .infoPanel }
        return !showsInfo || mediaRect.contains(startLocation)
            ? .viewerDismissal
            : .infoPanel
    }
}

nonisolated enum AssetViewerVerticalDragRoute: Equatable {
    case viewerDismissal
    case infoPanel
    case infoScroll
}

nonisolated enum AssetViewerInfoGesture {
    static func targetVisibility(shown: Bool, translation: CGFloat, predicted: CGFloat) -> Bool {
        guard translation.isFinite, predicted.isFinite else { return shown }
        if translation <= -36 || (translation <= -16 && predicted <= -90) {
            return true
        }
        if translation >= 36 || (translation >= 16 && predicted >= 90) {
            return false
        }
        return shown
    }
}

nonisolated enum AssetViewerMemoryInteractionGeometry {
    static func dismissalRects(
        viewportRect: CGRect,
        panelRect: CGRect,
        memoryRowFrame: CGRect?,
        bottomNavigationTop: CGFloat
    ) -> [CGRect] {
        let navigationTop = bottomNavigationTop > viewportRect.minY
            ? min(bottomNavigationTop, viewportRect.maxY)
            : viewportRect.maxY
        let clippedPanel = panelRect.intersection(viewportRect)
        guard !clippedPanel.isNull else { return [viewportRect] }

        var rects: [CGRect] = []
        let rowTop = memoryRowFrame.map { max(viewportRect.minY, $0.minY) }
        let rowBottom = memoryRowFrame.map { min(clippedPanel.minY, $0.maxY) }
        let upperEnd = rowTop ?? clippedPanel.minY
        appendRect(
            CGRect(
                x: viewportRect.minX,
                y: viewportRect.minY,
                width: viewportRect.width,
                height: upperEnd - viewportRect.minY
            ),
            to: &rects
        )
        if let rowBottom {
            appendRect(
                CGRect(
                    x: viewportRect.minX,
                    y: rowBottom,
                    width: viewportRect.width,
                    height: clippedPanel.minY - rowBottom
                ),
                to: &rects
            )
        }
        appendRect(
            CGRect(
                x: viewportRect.minX,
                y: clippedPanel.minY,
                width: clippedPanel.minX - viewportRect.minX,
                height: clippedPanel.height
            ),
            to: &rects
        )
        appendRect(
            CGRect(
                x: clippedPanel.maxX,
                y: clippedPanel.minY,
                width: viewportRect.maxX - clippedPanel.maxX,
                height: clippedPanel.height
            ),
            to: &rects
        )
        appendRect(
            CGRect(
                x: viewportRect.minX,
                y: clippedPanel.maxY,
                width: viewportRect.width,
                height: navigationTop - clippedPanel.maxY
            ),
            to: &rects
        )
        return rects
    }

    private static func appendRect(_ rect: CGRect, to rects: inout [CGRect]) {
        guard rect.width > 0.5, rect.height > 0.5 else { return }
        rects.append(rect)
    }
}

nonisolated struct AssetViewerInteractionShape: Shape {
    let rect: CGRect?

    func path(in bounds: CGRect) -> Path {
        Path(rect ?? bounds)
    }
}

nonisolated struct AssetViewerMemoryInteractionShape: Shape {
    let viewportRect: CGRect
    let panelRect: CGRect
    let memoryRowFrame: CGRect?
    let bottomNavigationTop: CGFloat

    func path(in _: CGRect) -> Path {
        var path = Path(panelRect)
        for rect in AssetViewerMemoryInteractionGeometry.dismissalRects(
            viewportRect: viewportRect,
            panelRect: panelRect,
            memoryRowFrame: memoryRowFrame,
            bottomNavigationTop: bottomNavigationTop
        ) {
            path.addRect(rect)
        }
        return path
    }
}

private nonisolated struct AssetViewerTransitionRoundedMask: Shape {
    var cornerRadius: CGFloat

    var animatableData: CGFloat {
        get { cornerRadius }
        set { cornerRadius = newValue }
    }

    func path(in bounds: CGRect) -> Path {
        RoundedRectangle(
            cornerRadius: min(max(0, cornerRadius), min(bounds.width, bounds.height) / 2),
            style: .continuous
        ).path(in: bounds)
    }
}

nonisolated struct AssetViewerTransitionClipShape: Shape {
    var target: CGRect
    var progress: CGFloat

    var animatableData: AnimatableValues<CGFloat, CGFloat, CGFloat, CGFloat, CGFloat> {
        get { AnimatableValues(progress, target.minX, target.minY, target.width, target.height) }
        set {
            progress = newValue.value.0
            target = CGRect(x: newValue.value.1, y: newValue.value.2,
                            width: newValue.value.3, height: newValue.value.4)
        }
    }

    func path(in bounds: CGRect) -> Path {
        let amount = min(1, max(0, progress))
        return Path(CGRect(
            x: bounds.minX + (target.minX - bounds.minX) * amount,
            y: bounds.minY + (target.minY - bounds.minY) * amount,
            width: bounds.width + (target.width - bounds.width) * amount,
            height: bounds.height + (target.height - bounds.height) * amount
        ))
    }
}

private struct AssetViewerTrackedNativeDismissalSurface: View {
    let controller: AssetViewerNativeDismissalController
    let source: AssetViewerReturnSource?

    var body: some View {
        AssetViewerNativeDismissalSurface(controller: controller, sourceOffset: source?.offset ?? .zero)
    }
}

private struct AssetViewerNativeDismissalSurface: UIViewRepresentable {
    let controller: AssetViewerNativeDismissalController
    let sourceOffset: CGSize

    func makeCoordinator() -> AssetViewerNativeDismissalController {
        controller
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isUserInteractionEnabled = false
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.attach(to: uiView)
        context.coordinator.updateSourceOffset(sourceOffset)
    }

    static func dismantleUIView(
        _ uiView: UIView,
        coordinator: AssetViewerNativeDismissalController
    ) {
        coordinator.detach(from: uiView)
    }
}

@MainActor
private final class AssetViewerNativeDismissalController: NSObject {
    private weak var hostView: UIView?
    private let backdropView = UIView()
    private let contentView = UIView()
    private let imageView = UIImageView()
    private let maskLayer = CAShapeLayer()
    private var animator: UIViewPropertyAnimator?
    private var contentOrigin: CGPoint = .zero

    private(set) var isActive = false

    func attach(to hostView: UIView) {
        if self.hostView !== hostView {
            detachFromCurrentHost()
            self.hostView = hostView
            hostView.isHidden = true

            backdropView.backgroundColor = .systemBackground
            backdropView.isUserInteractionEnabled = false
            contentView.backgroundColor = .clear
            contentView.isUserInteractionEnabled = false
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.isUserInteractionEnabled = false
            contentView.layer.mask = maskLayer
            contentView.addSubview(imageView)
            hostView.addSubview(backdropView)
            hostView.addSubview(contentView)
        }
        guard !isActive else { return }
        backdropView.frame = hostView.bounds
        contentView.frame = hostView.bounds
        maskLayer.frame = contentView.bounds
    }

    func detach(from hostView: UIView) {
        guard self.hostView === hostView else { return }
        reset()
        detachFromCurrentHost()
    }

    func begin(
        image: UIImage,
        imageRect: CGRect,
        viewportSize: CGSize,
        anchor: UnitPoint,
        backdropColor: UIColor
    ) {
        guard let hostView else { return }
        stopAnimations()
        let viewportBounds = CGRect(origin: .zero, size: viewportSize)
        hostView.isHidden = false
        backdropView.frame = viewportBounds
        backdropView.backgroundColor = backdropColor
        backdropView.alpha = 1
        contentView.transform = .identity
        contentView.bounds = viewportBounds
        contentView.layer.anchorPoint = CGPoint(x: anchor.x, y: anchor.y)
        contentOrigin = CGPoint(
            x: viewportSize.width * anchor.x,
            y: viewportSize.height * anchor.y
        )
        contentView.layer.position = contentOrigin
        imageView.image = image
        imageView.frame = imageRect
        imageView.alpha = 1
        maskLayer.frame = viewportBounds
        setMaskPath(rect: imageRect, cornerRadius: 0)
        isActive = true
    }

    func updateSourceOffset(_ offset: CGSize) {
        guard isActive else { return }
        // The return animator owns transform; scrolling owns only position.
        // Moving its anchor preserves the running spring and the crop mask.
        UIView.performWithoutAnimation {
            contentView.layer.position = CGPoint(x: contentOrigin.x + offset.width, y: contentOrigin.y + offset.height)
        }
    }

    func update(
        translation: CGSize,
        scale: CGFloat,
        backdropOpacity: CGFloat
    ) {
        guard isActive else { return }
        UIView.performWithoutAnimation {
            contentView.transform = CGAffineTransform(
                a: scale,
                b: 0,
                c: 0,
                d: scale,
                tx: translation.width,
                ty: translation.height
            )
            backdropView.alpha = backdropOpacity
        }
    }

    func complete(
        translation: CGSize,
        scale: CGFloat,
        maskRect: CGRect,
        cornerRadius: CGFloat,
        duration: TimeInterval,
        bounce: CGFloat? = nil,
        completion: @escaping @MainActor () -> Void
    ) {
        guard isActive else { return }
        stopAnimator()
        animateMask(
            to: maskRect,
            cornerRadius: cornerRadius,
            duration: min(0.14, duration)
        )
        let animator = if let bounce {
            UIViewPropertyAnimator(
                duration: duration,
                timingParameters: UISpringTimingParameters(duration: duration, bounce: bounce)
            )
        } else {
            UIViewPropertyAnimator(duration: duration, curve: .easeOut)
        }
        animator.addAnimations {
            self.contentView.transform = CGAffineTransform(
                a: scale,
                b: 0,
                c: 0,
                d: scale,
                tx: translation.width,
                ty: translation.height
            )
            self.backdropView.alpha = 0
        }
        animator.addCompletion { position in
            guard position == .end else { return }
            completion()
        }
        self.animator = animator
        animator.startAnimation()
    }

    func cancel(
        duration: TimeInterval,
        completion: @escaping @MainActor () -> Void
    ) {
        guard isActive else {
            completion()
            return
        }
        stopAnimator()
        let animator = UIViewPropertyAnimator(
            duration: duration,
            dampingRatio: 0.9
        ) {
            self.contentView.transform = .identity
            self.backdropView.alpha = 1
        }
        self.animator = animator
        animator.addCompletion { [weak self] _ in
            guard let self else { return }
            self.animator = nil
            isActive = false
            completion()
        }
        animator.startAnimation()
    }

    func fadeImageOut(duration: TimeInterval, completion: @escaping () -> Void = {}) {
        guard isActive else { completion(); return }
        UIView.animate(
            withDuration: duration,
            delay: 0,
            options: [.beginFromCurrentState, .curveEaseInOut]
        ) {
            self.imageView.alpha = 0
        } completion: { _ in
            completion()
        }
    }

    func reset() {
        stopAnimations()
        isActive = false
        imageView.image = nil
        imageView.alpha = 1
        contentView.transform = .identity
        contentView.layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        if let hostView {
            contentView.frame = hostView.bounds
            backdropView.frame = hostView.bounds
        }
        backdropView.alpha = 1
        hostView?.isHidden = true
    }

    private func animateMask(
        to rect: CGRect,
        cornerRadius: CGFloat,
        duration: TimeInterval
    ) {
        let finalPath = maskPath(rect: rect, cornerRadius: cornerRadius)
        let animation = CABasicAnimation(keyPath: "path")
        animation.fromValue = maskLayer.presentation()?.path ?? maskLayer.path
        animation.toValue = finalPath
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskLayer.path = finalPath
        CATransaction.commit()
        maskLayer.add(animation, forKey: "dismissal-crop")
    }

    private func setMaskPath(rect: CGRect, cornerRadius: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskLayer.path = maskPath(rect: rect, cornerRadius: cornerRadius)
        CATransaction.commit()
    }

    private func maskPath(rect: CGRect, cornerRadius: CGFloat) -> CGPath {
        UIBezierPath(
            roundedRect: rect,
            cornerRadius: max(0.001, cornerRadius)
        ).cgPath
    }

    private func stopAnimations() {
        stopAnimator()
        maskLayer.removeAllAnimations()
        imageView.layer.removeAllAnimations()
    }

    private func stopAnimator() {
        animator?.stopAnimation(true)
        animator = nil
    }

    private func detachFromCurrentHost() {
        backdropView.removeFromSuperview()
        contentView.removeFromSuperview()
        hostView = nil
    }
}

private struct AssetDetailLoadRequest: Hashable {
    let assetID: String
    let includesNeighbors: Bool
}

private struct AssetDetailCacheWindowRequest: Hashable {
    let assetIDs: [String]
}

nonisolated enum AssetViewerMemoryAutoRotation {
    static let duration: TimeInterval = 3

    static func isEnabled(
        assetCount: Int,
        reduceMotion: Bool,
        voiceOverEnabled: Bool
    ) -> Bool {
        assetCount > 1 && !reduceMotion && !voiceOverEnabled
    }

    static func elapsed(
        base: TimeInterval,
        startedAt: Date?,
        now: Date
    ) -> TimeInterval {
        let running = startedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0
        return min(duration, max(0, base + running))
    }

    static func remaining(after elapsed: TimeInterval) -> TimeInterval {
        max(0, duration - min(duration, max(0, elapsed)))
    }

    static func progress(
        base: TimeInterval,
        startedAt: Date?,
        now: Date
    ) -> Double {
        elapsed(base: base, startedAt: startedAt, now: now) / duration
    }
}

nonisolated enum AssetViewerMemoryBoundaryNavigation {
    private static let minimumTranslation: CGFloat = 48

    static func offset(
        selectedIndex: Int,
        assetCount: Int,
        translation: CGSize,
        predictedEndTranslation: CGSize
    ) -> Int? {
        guard assetCount > 0,
              selectedIndex >= 0,
              selectedIndex < assetCount,
              abs(translation.width) > abs(translation.height) * 1.2
        else { return nil }

        let projectedWidth = abs(predictedEndTranslation.width) > abs(translation.width)
            ? predictedEndTranslation.width
            : translation.width
        if selectedIndex == assetCount - 1, projectedWidth <= -minimumTranslation {
            return 1
        }
        if selectedIndex == 0, projectedWidth >= minimumTranslation {
            return -1
        }
        return nil
    }
}

private struct AssetViewerMemoryProgress: View {
    let count: Int
    let selectedIndex: Int
    let autoElapsed: TimeInterval
    let autoStartedAt: Date?
    let autoRotationEnabled: Bool

    var body: some View {
        TimelineView(.animation(
            minimumInterval: 1.0 / 30.0,
            paused: autoStartedAt == nil
        )) { timeline in
            tracker(progress: currentProgress(at: timeline.date))
        }
        .frame(height: 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Memory position")
        .accessibilityValue("\(selectedIndex + 1) of \(max(1, count))")
        .accessibilityIdentifier("memory-viewer-progress")
    }

    private func tracker(progress: Double) -> some View {
        GeometryReader { geometry in
            let range = MemoryProgressSegments.visibleRange(
                count: count,
                selectedIndex: selectedIndex,
                width: geometry.size.width
            )
            let segmentCount = max(1, range.count)
            let spacing = MemoryProgressSegments.spacing
            let segmentWidth = max(
                1,
                (geometry.size.width - spacing * CGFloat(segmentCount - 1))
                    / CGFloat(segmentCount)
            )
            HStack(alignment: .center, spacing: spacing) {
                ForEach(range, id: \.self) { index in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.2))

                        Capsule()
                            .fill(Color.primary.opacity(index < selectedIndex ? 0.55 : 1))
                            .frame(
                                width: segmentWidth * fillAmount(
                                    for: index,
                                    currentProgress: progress
                                )
                            )
                    }
                    .frame(width: segmentWidth, height: index == selectedIndex ? 4 : 3)
                }
            }
        }
    }

    private func currentProgress(at date: Date) -> Double {
        guard autoRotationEnabled else { return 1 }
        return AssetViewerMemoryAutoRotation.progress(
            base: autoElapsed,
            startedAt: autoStartedAt,
            now: date
        )
    }

    private func fillAmount(
        for index: Int,
        currentProgress: Double
    ) -> CGFloat {
        if index < selectedIndex {
            return 1
        }
        if index == selectedIndex {
            return CGFloat(currentProgress)
        }
        return 0
    }
}

struct AssetViewerBackdrop: View {
    let videoRect: CGRect?

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
            if let videoRect {
                Color.black
                    .frame(width: videoRect.width, height: videoRect.height)
                    .position(x: videoRect.midX, y: videoRect.midY)
            }
        }
        // Fade one backdrop with an already-black player region. The poster
        // is separately cropped/transformed, and AVKit mounts after opening.
        .compositingGroup()
    }
}

private struct AssetViewerFitPage: View {
    let asset: TimelineAssetSummary
    let media: MediaLibraryController
    let sourceImage: UIImage?
    let isSelected: Bool
    let mediaRect: CGRect
    let pageSize: CGSize
    let animatesFitChanges: Bool
    let showsBackground: Bool
    let usesInsetStage: Bool
    let showsVideoPoster: Bool
    let targetPixels: MediaPixelSize
    let fullResolutionRequestID: Int?
    let videoPosterLoaded: (UIImage) -> Void
    let renderedImageMetadataChanged: (AssetViewerRenderedImageMetadata) -> Void
    let displayedImageChanged: (UIImage, AssetViewerRenderedImageSource) -> Void
    let fullResolutionLoadFailed: (String?) -> Void
    let zoomChanged: (Bool) -> Void
    let livePhotoPressChanged: (Bool) -> Void
    let toggleChrome: () -> Void

    var body: some View {
        ZStack {
            if asset.mediaKind == .video {
                Color.black
                    .frame(width: mediaRect.width, height: mediaRect.height)
                    .position(x: mediaRect.midX, y: mediaRect.midY)
                    .opacity(showsBackground ? 1 : 0)
            } else if !usesInsetStage {
                Color(uiColor: .systemBackground)
                    .opacity(showsBackground ? 1 : 0)
            }
            if asset.mediaKind == .video {
                ImmichThumbnail(
                    descriptor: .init(
                        assetID: asset.id,
                        updatedAt: asset.thumbnailRevision,
                        derivative: .preview,
                        targetPixels: targetPixels
                    ),
                    media: media,
                    contentMode: .fit,
                    showsBackground: false,
                    placeholderImage: sourceImage,
                    didLoad: { response in videoPosterLoaded(response.image) }
                )
                .frame(width: mediaRect.width, height: mediaRect.height)
                .position(x: mediaRect.midX, y: mediaRect.midY)
                // The poster and AVKit surface fit independently during rotation.
                // Hide the poster beneath ready video, but keep it for return transitions.
                .opacity(showsVideoPoster ? 1 : 0)
            } else {
                ZoomableStillImageView(
                    asset: asset,
                    media: media,
                    isSelected: isSelected,
                    sourceImage: sourceImage,
                    targetPixels: targetPixels,
                    fitRect: mediaRect,
                    animatesFitChanges: animatesFitChanges,
                    showsBackground: showsBackground && !usesInsetStage,
                    reportsRenderedImageMetadata: isSelected,
                    fullResolutionRequestID: fullResolutionRequestID,
                    renderedImageMetadataChanged: renderedImageMetadataChanged,
                    displayedImageChanged: displayedImageChanged,
                    fullResolutionLoadFailed: fullResolutionLoadFailed,
                    zoomChanged: zoomChanged,
                    livePhotoPressChanged: livePhotoPressChanged,
                    toggleChrome: toggleChrome
                )
                .frame(width: pageSize.width, height: pageSize.height)
            }
        }
        .frame(width: pageSize.width, height: pageSize.height)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.string(asset.mediaKind == .video ? "Video" : "Photo"))
        .accessibilityIdentifier("asset-viewer-page-\(asset.id)")
    }
}

private struct AssetViewerStatusBarVisibilityModifier: ViewModifier {
    let hidden: Bool

    func body(content: Content) -> some View {
        if #available(iOS 27.0, *) {
            content.toolbarVisibility(hidden ? .hidden : .visible, for: .statusBar)
        } else {
            content.statusBarHidden(hidden)
        }
    }
}

extension View {
    @ViewBuilder
    func assetViewerTransitionSource(
        assetID: String,
        namespace: Namespace.ID?
    ) -> some View {
        if let namespace {
            matchedTransitionSource(id: assetID, in: namespace)
        } else {
            self
        }
    }
}
