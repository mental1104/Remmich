import Combine
import Nuke
import OSLog
import SwiftUI
import UIKit

/// Session-owned bridge. Geometry is read on demand for viewer dismissal and
/// never published through SwiftUI for each pinch/scroll frame.
@MainActor
final class TimelineSemanticRuntime {
    weak var controller: TimelineSemanticCollectionController?
    var preparedOpeningCatalog: TimelineSemanticCatalog?
    var lastVisitedAssetID: String?
    var thumbnailPreheatPlan: TimelineResidencyPlan?
    fileprivate var browsingAnchor: TimelineRootReturnAnchor?

    func dismissalTarget(assetID: String, aspectRatio: Double) -> AssetViewerDismissalTarget? {
        controller?.dismissalTarget(assetID: assetID, aspectRatio: aspectRatio)
    }

    func openingSource(for asset: TimelineAssetSummary) -> (target: AssetViewerDismissalTarget, image: UIImage?)? {
        controller?.openingSource(for: asset)
    }

    func changeScale(coarser: Bool) {
        controller?.changeScale(coarser: coarser)
    }

    func beginViewerPresentation() {
        controller?.beginViewerPresentation()
    }

    func beginGrouping() {
        lastVisitedAssetID = nil
        controller?.captureRootReturnOrigin()
    }

    func prepareRootReturn(assetID: String? = nil) {
        controller?.prepareRootReturn(assetID: assetID ?? lastVisitedAssetID)
        lastVisitedAssetID = nil
    }
}

private struct TimelineRootReturnAnchor {
    let assetID: String
    let viewportFraction: CGFloat
    let atLatest: Bool
    let atTop: Bool
}

struct TimelineSemanticCollectionView: UIViewControllerRepresentable {
    let catalog: TimelineSemanticCatalog
    let revision: UInt64
    let scale: TimelineSemanticScale
    let media: MediaLibraryController
    var presenceRevision: Int = 0
    let namespace: Namespace.ID?
    let bottomClearance: CGFloat
    var topClearance: CGFloat = 0
    var pinnedHeaderTopClearance: CGFloat?
    let runtime: TimelineSemanticRuntime
    let latestRequest: Int
    let isActive: Bool
    var includesDateCardsInPinch = true
    var isOpeningWindow = false
    var tracksStartupPhotos = false
    var openingStore: PhotosTimelineStore?
    var openingTileDisplayed: (() -> Void)?
    var scenePlan: TimelineScenePlan?
    var assetSelectionActive = false
    var selectedAssetIDs: Set<String> = []
    var toggleScene: (String) -> Bool = { _ in false }
    let hiddenThumbnailID: String?
    let hiddenLivePhotoID: String?
    var additionalHiddenThumbnailIDs: Set<String> = []
    var additionalHiddenBadgeIDs: Set<String> = []
    let selectAsset: (TimelineAssetSummary, [TimelineAssetSummary]) -> Void
    var applySelection: ([TimelineAssetSummary], [TimelineAssetSummary]) -> Void = { _, _ in }
    var previewAsset: TimelineAssetPreviewAction?
    let selectGroup: (PhotosRangeRoute, String?) -> Void
    let scaleChanged: (TimelineSemanticScale) -> Void
    var transitionScaleChanged: (TimelineSemanticScale) -> Void = { _ in }
    let scrolled: (CGFloat, CGFloat, Bool) -> Void
    let visibleAssetsChanged: ([TimelineAssetSummary], MediaPixelSize, TimelineSemanticScale) -> Void
    let refresh: () async -> Void
    var loadOlder: () async -> Void = {}
    var focusChanged: (TimelineAssetSummary) -> Void = { _ in }

    /// 任何单张/批量选择模式都恢复原始投影，封面不能被暗中解释为整组资产选择。
    var effectiveScenePlan: TimelineScenePlan? {
        assetSelectionActive || isOpeningWindow ? nil : scenePlan
    }

    func makeUIViewController(context _: Context) -> TimelineSemanticCollectionController {
        let controller = TimelineSemanticCollectionController()
        runtime.controller = controller
        controller.updateFromSwiftUI(self)
        return controller
    }

    func updateUIViewController(_ controller: TimelineSemanticCollectionController, context _: Context) {
        runtime.controller = controller
        controller.updateFromSwiftUI(self)
    }

    static func dismantleUIViewController(_ controller: TimelineSemanticCollectionController, coordinator _: ()) {
        controller.stop()
    }
}

nonisolated enum TimelineLatestScrollPolicy {
    static func startOffset(distance: CGFloat, destination: CGFloat, minimumOffset: CGFloat, viewportHeight: CGFloat, reduceMotion: Bool) -> CGFloat {
        guard !reduceMotion else { return destination }
        let travel = min(max(0, distance), max(0, viewportHeight))
        return max(minimumOffset, destination - travel)
    }
}

nonisolated struct TimelineLatestScrollSpring {
    var position: CGFloat
    var velocity: CGFloat
    var destination: CGFloat

    mutating func advance(by elapsed: TimeInterval) -> Bool {
        // Analytic critically damped motion stays stable across variable refresh
        // rates and retains velocity when the destination changes.
        let frequency: CGFloat = 20
        let time = CGFloat(max(0, elapsed))
        let displacement = position - destination
        let coefficient = velocity + frequency * displacement
        let decay = exp(-frequency * time)
        position = destination + (displacement + coefficient * time) * decay
        velocity = (velocity - frequency * coefficient * time) * decay
        if abs(position - destination) < 0.5, abs(velocity) < 5 {
            position = destination
            velocity = 0
            return true
        }
        return false
    }
}

/// Predict only bounded thumbnail neighborhoods; no image work or full-library scan.
nonisolated enum TimelineThumbnailPreheatGeometry {
    static func regions(viewport: CGRect, velocity: CGFloat, landingY: CGFloat?, contentHeight: CGFloat) -> (nearby: CGRect, landing: CGRect) {
        let height = max(1, viewport.height)
        let speed = velocity.isFinite ? velocity : 0
        let knownLanding = landingY.flatMap { $0.isFinite ? $0 : nil }
        let proposed = knownLanding ?? (viewport.minY + speed * 0.22)
        let bounded = min(max(0, proposed), max(0, contentHeight - height))
        // Two spatial queries stay bounded even when the OS landing is far away.
        let travel = knownLanding == nil ? min(height * 6, max(-height * 6, bounded - viewport.minY)) : bounded - viewport.minY
        let predicted = viewport.offsetBy(dx: 0, dy: travel)
        return (viewport.insetBy(dx: 0, dy: -height * 0.75), predicted.insetBy(dx: 0, dy: -height * 0.35))
    }

    static func orderedIndices(_ candidates: [Int], frames: [CGRect], viewport: CGRect, velocity: CGFloat, landing: CGRect, limit: Int = 144) -> [Int] {
        let height = max(1, viewport.height)
        let direction: CGFloat = velocity < 0 ? -1 : 1
        func score(_ index: Int) -> CGFloat {
            let delta = frames[index].midY - viewport.midY
            let nearby = abs(delta) / height + (delta * direction < 0 ? 1 : 0)
            let predicted = abs(frames[index].midY - landing.midY) / height + 0.5
            return min(nearby, predicted)
        }
        return Set(candidates).filter { frames.indices.contains($0) }.sorted {
            let left = score($0), right = score($1)
            return left == right ? $0 < $1 : left < right
        }.prefix(max(0, limit)).map(\.self)
    }
}

private final class TimelineSemanticCollectionLayout: UICollectionViewLayout {
    private(set) var frames: [CGRect] = []
    private var frameIndex = TimelineFrameQueryIndex(frames: [])

    func installFrames(_ frames: [CGRect], preparedIndex: TimelineFrameQueryIndex? = nil) {
        self.frames = frames
        frameIndex = preparedIndex ?? TimelineFrameQueryIndex(frames: frames)
    }

    func intersectingIndices(in rect: CGRect) -> [Int] {
        frameIndex.indices(in: rect)
    }

    func focusedIndex(in viewport: CGRect, at point: CGPoint) -> Int? {
        frameIndex.nearestIndex(in: viewport, to: point, excluding: headerIndexSet)
    }

    var headerIndices: [Int] = [] {
        didSet { headerIndexSet = Set(headerIndices) }
    }

    private var headerIndexSet = Set<Int>()
    var pinnedHeaderTopInset: CGFloat = 0
    var height: CGFloat = 0

    override var collectionViewContentSize: CGSize {
        CGSize(width: collectionView?.bounds.width ?? 0, height: height)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard let collectionView, collectionView.numberOfSections > 0 else { return [] }
        let itemCount = collectionView.numberOfItems(inSection: 0)
        let top = collectionView.contentOffset.y + pinnedHeaderTopInset
        let pinned = TimelinePinnedDayHeaderGeometry.activeIndex(frames: frames, headers: headerIndices, top: top)
        var visible = intersectingIndices(in: rect)
        if let pinned, !visible.contains(pinned) {
            visible.append(pinned)
            visible.sort()
        }
        return visible.compactMap { index in
            guard index < itemCount else { return nil }
            let frame = index == pinned
                ? TimelinePinnedDayHeaderGeometry.frame(at: index, frames: frames, headers: headerIndices, top: top)
                : frames[index]
            guard frame.intersects(rect) else { return nil }
            return attributes(at: index, frame: frame)
        }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section == 0, frames.indices.contains(indexPath.item),
              let collectionView, collectionView.numberOfSections > 0,
              indexPath.item < collectionView.numberOfItems(inSection: 0) else { return nil }
        let top = collectionView.contentOffset.y + pinnedHeaderTopInset
        let frame = headerIndexSet.contains(indexPath.item)
            ? TimelinePinnedDayHeaderGeometry.frame(at: indexPath.item, frames: frames, headers: headerIndices, top: top)
            : frames[indexPath.item]
        return attributes(at: indexPath.item, frame: frame)
    }

    override func shouldInvalidateLayout(forBoundsChange _: CGRect) -> Bool {
        !headerIndices.isEmpty
    }

    private func attributes(at index: Int, frame: CGRect) -> UICollectionViewLayoutAttributes {
        let indexPath = IndexPath(item: index, section: 0)
        let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attributes.frame = frame
        if headerIndexSet.contains(index) {
            attributes.zIndex = 10
        }
        return attributes
    }
}

@MainActor
final class TimelineSemanticCoverVisibility: ObservableObject {
    @Published private(set) var isVisible: Bool
    private var pendingChange: Task<Void, Never>?

    init(isVisible: Bool) {
        self.isVisible = isVisible
    }

    func setVisible(_ visible: Bool, deferred: Bool = false) {
        pendingChange?.cancel()
        pendingChange = nil
        guard isVisible != visible else { return }
        if deferred {
            pendingChange = Task { @MainActor [weak self] in
                guard !Task.isCancelled, let self else { return }
                pendingChange = nil
                isVisible = visible
            }
            return
        }
        isVisible = visible
    }
}

private struct TimelineSemanticObservedVisibility<Content: View>: View {
    @ObservedObject var visibility: TimelineSemanticCoverVisibility
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        content(visibility.isVisible)
    }
}

/// Keep the logo separate from `image`: only decoded asset pixels may enter
/// handoffImages, and late asset deliveries must still see an empty image slot.
final class TimelineSemanticTransitionImageView: UIImageView {
    let placeholderView = RemmichCoverPlaceholderView(frame: .zero)

    override var image: UIImage? {
        didSet { placeholderView.isHidden = image != nil }
    }

    override init(image: UIImage?) {
        super.init(image: image)
        contentMode = .scaleAspectFill
        placeholderView.isHidden = image != nil
        addSubview(placeholderView)
    }

    func hidePlaceholderForHandoff() {
        placeholderView.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeholderView.frame = bounds
        placeholderView.setNeedsLayout()
        placeholderView.layoutIfNeeded()
    }
}

/// Visual effects must retain alpha 1 throughout their ancestor chain. Apply
/// coverage to a mask on the effect itself, which UIKit forwards to its layers.
private final class TimelineHeaderMaterialView: UIVisualEffectView {
    private let coverageMask = UIView()
    private(set) var coverage: CGFloat = 0

    override init(effect: UIVisualEffect?) {
        super.init(effect: effect)
        updateCoverageMask()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setCoverage(_ value: CGFloat) {
        let next = min(1, max(0, value))
        guard coverage != next else { return }
        coverage = next
        updateCoverageMask()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if coverageMask.frame != bounds {
            updateCoverageMask()
        }
    }

    private func updateCoverageMask() {
        coverageMask.frame = bounds
        coverageMask.backgroundColor = UIColor.black.withAlphaComponent(coverage)
        // UIKit copies an effect mask. Reassign it when coverage or size changes.
        mask = coverageMask
    }
}

final class TimelineSemanticCollectionCell: UICollectionViewCell {
    private static let headerHorizontalInset: CGFloat = 16
    private static let headerBackgroundHorizontalPadding: CGFloat = 7
    private static let headerBackgroundVerticalPadding: CGFloat = 3
    private static let headerBackgroundMaximumOpacity: CGFloat = 0.72

    private(set) var coverVisibility: TimelineSemanticCoverVisibility?
    var coverAssetID: String?
    var coverImage: UIImage?
    var coverImageAssetID: String?
    var nodeID: String?
    private var hostingController: UIHostingController<AnyView>?
    private let selectionBadge = UIImageView()
    private let presenceBadge = UIImageView()
    private var displayedPresence: TimelineAssetPresence?
    private let headerTitleMaterialView = TimelineHeaderMaterialView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
    private let headerCountMaterialView = TimelineHeaderMaterialView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
    private let headerTitleLabel = UILabel()
    private let headerCountLabel = UILabel()
    private var headerNaturalY: CGFloat?
    private(set) var isPinnedHeader = false
    private(set) var hasContent = false
    #if DEBUG
        private(set) var hostedRootUpdateCount = 0
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        for materialView in [headerTitleMaterialView, headerCountMaterialView] {
            materialView.isUserInteractionEnabled = false
            materialView.clipsToBounds = true
            contentView.insertSubview(materialView, at: 0)
        }
        headerTitleLabel.font = .preferredFont(forTextStyle: .headline)
        headerTitleLabel.textColor = .label
        headerTitleLabel.adjustsFontForContentSizeCategory = true
        headerCountLabel.font = .preferredFont(forTextStyle: .subheadline)
        headerCountLabel.textColor = .secondaryLabel
        headerCountLabel.adjustsFontForContentSizeCategory = true
        for label in [headerTitleLabel, headerCountLabel] {
            label.isHidden = true
            label.isUserInteractionEnabled = false
            contentView.addSubview(label)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelection(active: Bool, selected: Bool) {
        selectionBadge.isHidden = !active
        if !active {
            presenceBadge.isHidden = true
        }
        selectionBadge.isUserInteractionEnabled = false
        selectionBadge.image = UIImage(systemName: selected ? "checkmark.circle.fill" : "circle",
                                       withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .semibold))
        selectionBadge.tintColor = selected ? .systemBlue : .white
        selectionBadge.backgroundColor = UIColor.black.withAlphaComponent(0.3)
        selectionBadge.layer.cornerRadius = 14
        selectionBadge.clipsToBounds = true
        if selectionBadge.superview == nil {
            contentView.addSubview(selectionBadge)
        }
        contentView.bringSubviewToFront(selectionBadge)
        selectionBadge.frame = CGRect(x: max(0, contentView.bounds.width - 34), y: max(0, contentView.bounds.height - 34), width: 28, height: 28)
        accessibilityValue = active ? L10n.string(selected ? "Selected" : "Not selected") : nil
    }

    func setPresence(_ presence: TimelineAssetPresence?) {
        guard presence != displayedPresence || (presence != nil && presenceBadge.isHidden) else { return }
        displayedPresence = presence
        guard let presence else { presenceBadge.isHidden = true; return }
        let symbol: String, description: String
        switch presence {
        case .photos:
            symbol = "photo.fill"
            description = L10n.string("Photos library item, including iCloud optimized items")
        case .immichUnlinked:
            symbol = "cloud"
            description = L10n.string("Immich display confirmed; no verified Photos association")
        case .pending:
            symbol = "ellipsis"
            description = L10n.string("Photo source has not been confirmed")
        }
        presenceBadge.image = UIImage(systemName: symbol,
                                      withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        presenceBadge.contentMode = .center
        presenceBadge.tintColor = presence == .photos ? .systemMint : .white
        presenceBadge.backgroundColor = UIColor.black.withAlphaComponent(0.48)
        presenceBadge.layer.cornerRadius = 11
        presenceBadge.clipsToBounds = true
        presenceBadge.isUserInteractionEnabled = false
        presenceBadge.isHidden = false
        presenceBadge.accessibilityLabel = description
        presenceBadge.isAccessibilityElement = true
        if presenceBadge.superview == nil {
            contentView.addSubview(presenceBadge)
        }
        contentView.bringSubviewToFront(presenceBadge)
        layoutPresenceBadge()
    }

    private func layoutPresenceBadge() {
        guard !presenceBadge.isHidden else { return }
        presenceBadge.frame = CGRect(x: 5, y: 5, width: 22, height: 22)
        contentView.bringSubviewToFront(presenceBadge)
    }

    func setHostedContent(_ content: some View, parent: UIViewController,
                          coverVisibility: TimelineSemanticCoverVisibility? = nil)
    {
        #if DEBUG
            hostedRootUpdateCount += 1
            ViewerOpeningDiagnostics.hostedGridRootChanged()
        #endif
        // The observer belongs to this hosted root, not the reusable UIKit cell.
        // Replacing content must not publish to the outgoing SwiftUI tree while
        // updateUIViewController is synchronously installing a new projection.
        self.coverVisibility = coverVisibility
        headerNaturalY = nil
        headerTitleLabel.isHidden = true
        headerCountLabel.isHidden = true
        headerTitleMaterialView.setCoverage(0)
        headerCountMaterialView.setCoverage(0)
        isPinnedHeader = false
        clipsToBounds = true
        contentView.clipsToBounds = true
        let root = AnyView(content)
        if let hostingController {
            hostingController.rootView = root
        } else {
            let controller = UIHostingController(rootView: root)
            controller.safeAreaRegions = []
            controller.view.backgroundColor = .clear
            controller.view.clipsToBounds = true
            controller.view.frame = contentView.bounds
            controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            parent.addChild(controller)
            contentView.addSubview(controller.view)
            controller.didMove(toParent: parent)
            hostingController = controller
        }
        hostingController?.view.alpha = 1
        hasContent = true
    }

    func setHeaderContent(title: String, count: String, naturalY: CGFloat, pinned: Bool) {
        hostingController?.rootView = AnyView(EmptyView())
        hostingController?.view.alpha = 0
        coverVisibility = nil
        clipsToBounds = true
        contentView.clipsToBounds = true
        headerTitleLabel.text = title
        headerTitleLabel.isHidden = false
        headerTitleLabel.alpha = 1
        headerCountLabel.text = count
        headerCountLabel.isHidden = false
        headerCountLabel.alpha = 1
        headerNaturalY = naturalY
        isPinnedHeader = pinned
        hasContent = true
        setNeedsLayout()
    }

    func clearContent() {
        contentView.isHidden = false
        hostingController?.rootView = AnyView(EmptyView())
        coverVisibility = nil
        headerNaturalY = nil
        headerTitleLabel.text = nil
        headerTitleLabel.isHidden = true
        headerTitleLabel.alpha = 1
        headerCountLabel.text = nil
        headerCountLabel.isHidden = true
        headerCountLabel.alpha = 1
        headerTitleMaterialView.setCoverage(0)
        headerCountMaterialView.setCoverage(0)
        isPinnedHeader = false
        hasContent = false
    }

    var hostedSafeAreaRegions: SafeAreaRegions? {
        hostingController?.safeAreaRegions
    }

    var hostedViewFrame: CGRect? {
        hostingController?.view.frame
    }

    var hostedViewClipsToBounds: Bool {
        hostingController?.view.clipsToBounds == true
    }

    func setHeaderOpacity(_ opacity: CGFloat) {
        if headerNaturalY != nil {
            headerTitleLabel.alpha = opacity
            headerCountLabel.alpha = opacity
        }
    }

    func setHeaderBackgroundOpacity(_ opacity: CGFloat) {
        guard headerNaturalY != nil else { return }
        let subtleOpacity = opacity * Self.headerBackgroundMaximumOpacity
        headerTitleMaterialView.setCoverage(subtleOpacity)
        headerCountMaterialView.setCoverage(subtleOpacity)
    }

    func setPresentationVisible(_ visible: Bool) {
        if headerNaturalY != nil {
            // Hiding content preserves alpha 1 for the effect's ancestors.
            alpha = 1
            contentView.isHidden = !visible
        } else {
            contentView.isHidden = false
            alpha = visible ? 1 : 0
        }
    }

    /// Geometry belongs to the deterministic collection layout. SwiftUI's
    /// hosted GeometryReader must not self-size cells during scrolling.
    override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        layoutAttributes
    }

    override func apply(_ layoutAttributes: UICollectionViewLayoutAttributes) {
        super.apply(layoutAttributes)
        guard let headerNaturalY else { return }
        let pinned = layoutAttributes.frame.minY > headerNaturalY + 0.5
        guard pinned != isPinnedHeader else { return }
        isPinnedHeader = pinned
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if headerNaturalY != nil {
            layoutHeaderLabel(headerTitleLabel, materialView: headerTitleMaterialView, trailing: false)
            layoutHeaderLabel(headerCountLabel, materialView: headerCountMaterialView, trailing: true)
        }
        hostingController?.view.frame = contentView.bounds
        layoutPresenceBadge()
        if !selectionBadge.isHidden {
            contentView.bringSubviewToFront(selectionBadge)
            selectionBadge.frame = CGRect(x: max(0, contentView.bounds.width - 34), y: max(0, contentView.bounds.height - 34), width: 28, height: 28)
        }
    }

    private func layoutHeaderLabel(_ label: UILabel, materialView: UIVisualEffectView, trailing: Bool) {
        label.font = .preferredFont(forTextStyle: trailing ? .subheadline : .headline)
        let fittingSize = label.sizeThatFits(CGSize(width: .greatestFiniteMagnitude, height: contentView.bounds.height))
        let labelSize = CGSize(width: ceil(fittingSize.width), height: ceil(fittingSize.height))
        label.frame = CGRect(
            x: trailing ? contentView.bounds.width - Self.headerHorizontalInset - labelSize.width : Self.headerHorizontalInset,
            y: (contentView.bounds.height - labelSize.height) / 2,
            width: labelSize.width,
            height: labelSize.height
        )
        materialView.frame = label.frame.insetBy(
            dx: -Self.headerBackgroundHorizontalPadding,
            dy: -Self.headerBackgroundVerticalPadding
        )
        materialView.layer.cornerRadius = materialView.bounds.height / 2
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearContent()
        setSelection(active: false, selected: false)
        coverAssetID = nil
        coverImage = nil
        coverImageAssetID = nil
        nodeID = nil
        isAccessibilityElement = false
        accessibilityLabel = nil
        accessibilityIdentifier = nil
        accessibilityTraits = []
        alpha = 1
        clipsToBounds = true
        contentView.clipsToBounds = true
    }

    isolated deinit {
        hostingController?.willMove(toParent: nil)
        hostingController?.view.removeFromSuperview()
        hostingController?.removeFromParent()
    }
}

nonisolated enum TimelineSemanticTransitionPolicy {
    static let sourceLimit = 64
    static let sourceOverscan: CGFloat = 0.15
    static let warmLimit = 64

    static func sourceIndexes(
        items: [TimelineSemanticProjection.Item],
        viewport: CGRect,
        focus: CGPoint,
        candidateIndexes: [Int]? = nil
    ) -> [Int] {
        let area = viewport.insetBy(dx: 0, dy: -viewport.height * sourceOverscan)
        let candidates = (candidateIndexes ?? Array(items.indices)).compactMap { index -> (offset: Int, element: TimelineSemanticProjection.Item)? in
            guard items.indices.contains(index), !items[index].isHeader, items[index].frame.intersects(area) else { return nil }
            return (index, items[index])
        }
        let visible = candidates.filter { $0.element.frame.intersects(viewport) }
        let visibleIndexes = Set(visible.map(\.offset))
        let overscan = candidates.filter { !visibleIndexes.contains($0.offset) }.sorted {
            hypot($0.element.frame.midX - focus.x, $0.element.frame.midY - focus.y)
                < hypot($1.element.frame.midX - focus.x, $1.element.frame.midY - focus.y)
        }
        return Array((visible + overscan).prefix(max(sourceLimit, visible.count)).map(\.offset))
    }

    static func warmIndexes(
        items: [TimelineSemanticProjection.Item],
        area: CGRect,
        focus: CGPoint,
        candidateIndexes: [Int]? = nil
    ) -> [Int] {
        (candidateIndexes ?? Array(items.indices)).compactMap { index -> (offset: Int, element: TimelineSemanticProjection.Item)? in
            guard items.indices.contains(index), !items[index].isHeader, items[index].frame.intersects(area) else { return nil }
            return (index, items[index])
        }.sorted {
            hypot($0.element.frame.midX - focus.x, $0.element.frame.midY - focus.y)
                < hypot($1.element.frame.midX - focus.x, $1.element.frame.midY - focus.y)
        }.prefix(warmLimit).map(\.offset)
    }
}

private final class TimelineSemanticCollectionSurface: UICollectionView, NativeTabPageGestureBlocking {
    var blocksNativeRootPaging = false
}

@MainActor
final class TimelineSemanticCollectionController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate, UIGestureRecognizerDelegate {
    private static let signposter = OSSignposter(subsystem: "io.github.ender-wang.Remmich", category: "SemanticZoom")
    private var input: TimelineSemanticCollectionView?
    /// Keep the installed geometry while a viewer/tab covers the grid.
    private var suspendedProjectionInput: TimelineSemanticCollectionView?
    private var viewerPresentationPending = false
    private var deferredInput: TimelineSemanticCollectionView?
    private var catalog: TimelineSemanticCatalog?
    private var revision: UInt64?
    private var scale: TimelineSemanticScale = .square
    private var projection: TimelineSemanticProjection?
    private var materializedAssetBounds: (minY: CGFloat, maxY: CGFloat)?
    private var completeProjections: [TimelineSemanticScale: CompleteProjection] = [:]
    private nonisolated struct SceneGeometryKey: Equatable, Sendable {
        let revision: UInt64
        let scene: UInt64?
        let scale: TimelineSemanticScale
        let size: CGSize
        let minimumHeight: CGFloat
        let isPhone: Bool
        let dark: Bool
        let owner: UUID
    }

    private var sceneGeometryTask: Task<Void, Never>?
    private var sceneGeometryKey: SceneGeometryKey?
    private var preparedSceneGeometry: (key: SceneGeometryKey, scenes: ResolvedTimelineScenes?, projection: CompleteProjection)?
    private var pendingSceneInput: TimelineSemanticCollectionView?

    private var resolvedScenes: ResolvedTimelineScenes?
    private var pendingSceneAnchor: (assetID: String, viewportY: CGFloat)?
    private var deferredAppearanceRebuild = false

    private nonisolated struct CompleteProjection: Sendable {
        let projection: TimelineSemanticProjection
        let frames: [CGRect]
        let frameIndex: TimelineFrameQueryIndex
        let verticalItems: [Int]
        let nodeItems: [Int]
        let headers: [Int]

        init(_ projection: TimelineSemanticProjection) {
            self.projection = projection
            frames = projection.items.map(\.frame)
            frameIndex = TimelineFrameQueryIndex(frames: frames)
            let indexes = projection.items.indices.filter { !projection.items[$0].isHeader }
            headers = projection.items.indices.filter { projection.items[$0].isHeader }
            nodeItems = indexes.sorted {
                let left = projection.items[$0].nodeIndex, right = projection.items[$1].nodeIndex
                return left == right ? $0 < $1 : left < right
            }
            verticalItems = projection.scale.isAssets ? indexes : indexes.sorted {
                projection.items[$0].frame.midY < projection.items[$1].frame.midY
            }
        }

        /// 只物化窗口内节点；滚动扩窗不能每次遍历八万条完整布局。
        func items(in range: Range<Int>) -> [TimelineSemanticProjection.Item] {
            func boundary(_ node: Int) -> Int {
                var low = 0, high = nodeItems.count
                while low < high {
                    let middle = (low + high) / 2
                    if projection.items[nodeItems[middle]].nodeIndex < node {
                        low = middle + 1
                    } else {
                        high = middle
                    }
                }
                return low
            }
            let matches = nodeItems[boundary(range.lowerBound) ..< boundary(range.upperBound)]
            let visibleHeaders = headers.filter { projection.items[$0].assetRange.overlaps(range) }
            return (Array(matches) + visibleHeaders).sorted().map { projection.items[$0] }
        }

        func nearest(to y: CGFloat) -> TimelineSemanticProjection.Item? {
            guard !verticalItems.isEmpty else { return nil }
            var low = 0
            var high = verticalItems.count
            while low < high {
                let middle = (low + high) / 2
                if projection.items[verticalItems[middle]].frame.midY < y {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            return [max(0, low - 1), min(low, verticalItems.count - 1)].map {
                projection.items[verticalItems[$0]]
            }.min { abs($0.frame.midY - y) < abs($1.frame.midY - y) }
        }
    }

    private let layout = TimelineSemanticCollectionLayout()
    private var collection: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var lastSize = CGSize.zero
    private var lastOffset: CGFloat = 0
    private var lastLatestRequest = 0
    private var latestScrollSpring: TimelineLatestScrollSpring?
    private var latestScrollDisplayLink: CADisplayLink?
    private var startupPhotoDisplayLink: CADisplayLink?
    #if DEBUG
        private let scrollPerformanceDiagnostics = TimelineScrollPerformanceDiagnostics()
    #endif
    private var startupPhotoDisplayTicks = 0
    private var latestScrollTimestamp: CFTimeInterval?
    private var scrollSampleTimestamp: CFTimeInterval?
    private var scrollVelocity: CGFloat = 0
    private var scrollLandingY: CGFloat?
    private var lastPrefetchIDs: [String] = []
    private var lastVisibleIDs = Set<String>()
    private lazy var rangeSelectionPan = UIPanGestureRecognizer(target: self, action: #selector(dragSelected(_:)))
    private struct SelectionDrag {
        var plan: TimelineDragSelectionRange
        let baseline: Set<String>
        let selects: Bool
        let revision: UInt64
        let owner: UUID
    }

    private var selectionDrag: SelectionDrag?
    private var selectionDragPoint = CGPoint.zero
    private var selectionDragStartPoint = CGPoint.zero
    private var selectionScrollLink: CADisplayLink?
    private var selectionScrollTime: CFTimeInterval = 0
    private var selectionPresenceTask: Task<Void, Never>?
    private var selectionPresenceIDs = Set<String>()
    private var selectionPresenceOwner: UUID?
    private var gesture: TimelineSemanticZoomGesture?
    private var pinchCentroid = CGPoint.zero
    private var target: TimelineSemanticProjection?
    private var focusAssetIndex = 0
    private var preGroupingAnchor: TimelineRootReturnAnchor?
    private var pendingRootReturn: TimelineRootReturnAnchor?
    private var isUpdatingSwiftUI = false
    private var targetOffset: CGFloat = 0
    private(set) var animator: UIViewPropertyAnimator?
    private var transitionSurface: UIView?
    private var transitionMediaSurface: UIView?
    private var transitionItems: [TransitionItem] = []
    private var transitionHostingControllers: [UIViewController] = []
    private var transitionHostingControllerPool: [UIHostingController<AnyView>] = []
    private var transitionHostingControllerCursor = 0
    private var transitionChromeControllers: [TransitionChromeKey: UIHostingController<AnyView>] = [:]
    private var transitionChromeKeysInUse = Set<TransitionChromeKey>()
    private var transitionChromeWarmTask: Task<Void, Never>?
    private var transitionChromeWarmGeneration: UInt64 = 0
    private(set) var windowExpansionTask: Task<Void, Never>?
    private var olderExpansionRearmOffset: CGFloat?
    private var newerExpansionRearmOffset: CGFloat?
    private var handoffImages: [String: UIImage] = [:]
    private var representativeAssets: [String: Int] = [:]
    private var isInstalling = false
    private(set) var installationCount = 0
    private var isExpanding = false
    private var hiddenThumbnailID: String?
    private var hiddenLivePhotoID: String?
    private var loadOlderTask: Task<Void, Never>?
    private var viewportTask: Task<Void, Never>?
    private var transitionWarmTask: Task<Void, Never>?
    private var itemIndexes: [String: Int] = [:]
    private var lastPublishedTarget: MediaPixelSize?
    private var lastPublishedScale: TimelineSemanticScale?
    private var transitionPrefetcher: ImagePrefetcher?
    private var warmPipeline: ImagePipeline?
    private var warmedRequests: [MediaRequestDescriptor: ImageRequest] = [:]
    private var localTransitionTasks: [Task<Void, Never>] = []
    private var isPresentationCrossfading = false

    private struct TransitionItem {
        let view: UIView
        let start: CGRect
        var end: CGRect
        let incoming: Bool
        let disappears: Bool
        let startRadius: CGFloat
        let endRadius: CGFloat
        var isChrome = false
        var usesLayerTransform = false
        var relayoutsContent = false
        var startHeaderAppearance: HeaderAppearance?
        var endHeaderAppearance: HeaderAppearance?
    }

    private struct HeaderAppearance {
        let opacity: CGFloat
        let backgroundOpacity: CGFloat
    }

    private struct TransitionChromeKey: Hashable {
        let role: String
        let identity: String
        let signature: String
        let widthPixels: Int
        let heightPixels: Int
        let interfaceStyle: Int
        let contentSizeCategory: String
    }

    private struct TransitionChromePlan {
        let key: TransitionChromeKey
        let content: AnyView
        let size: CGSize
    }

    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
        collection = TimelineSemanticCollectionSurface(frame: .zero, collectionViewLayout: layout)
        collection.backgroundColor = .clear
        collection.contentInsetAdjustmentBehavior = .never
        collection.automaticallyAdjustsScrollIndicatorInsets = false
        collection.alwaysBounceVertical = true
        collection.delegate = self
        collection.register(TimelineSemanticCollectionCell.self, forCellWithReuseIdentifier: "semantic")
        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collection) { [weak self] collection, path, _ in
            self?.collectionView(collection, cellForItemAt: path)
        }
        view.addSubview(collection)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.delegate = self
        pinch.name = "timeline-semantic-pinch"
        pinch.cancelsTouchesInView = true
        collection.addGestureRecognizer(pinch)
        rangeSelectionPan.minimumNumberOfTouches = 1
        rangeSelectionPan.maximumNumberOfTouches = 1
        rangeSelectionPan.delegate = self
        rangeSelectionPan.cancelsTouchesInView = true
        rangeSelectionPan.isEnabled = false
        collection.addGestureRecognizer(rangeSelectionPan)
        // 横向起手归拖选，竖向起手立即失败并交回普通滚动，不同时移动内容和选区。
        collection.panGestureRecognizer.require(toFail: rangeSelectionPan)
        collection.panGestureRecognizer.maximumNumberOfTouches = 1
        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(self, action: #selector(refreshRequested), for: .valueChanged)
        collection.refreshControl = refreshControl
        collection.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Show Fewer Items", target: self, selector: #selector(coarsen)),
            UIAccessibilityCustomAction(name: "Show More Items", target: self, selector: #selector(refine)),
        ]
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (controller: TimelineSemanticCollectionController, _: UITraitCollection) in
            controller.rebuildForAppearance()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(restoreDeferredAppearance), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(receivedMemoryWarning), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        restoreDeferredAppearance()
        scheduleStartupPhotoDisplayCheck()
    }

    #if DEBUG
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            scrollPerformanceDiagnostics.stop()
        }
    #endif

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.bounds.width > 0, view.bounds.height > 0 else { return }
        let changed = lastSize != view.bounds.size
        guard changed else { return }
        // Chrome can change only the viewport height. A tall timeline's item
        // geometry still has the same width/column layout; rebuilding 90k frames
        // here stalls both scrolling and viewer presentation.
        let nextSize = view.bounds.size
        let minimumHeight = max(collection.bounds.height, nextSize.height) - collection.contentInset.bottom
        if lastSize.width == nextSize.width,
           (lastSize.width < lastSize.height) == (nextSize.width < nextSize.height),
           let projection, projection.height > minimumHeight
        {
            let latest = isAtLatest
            let offset = collection.contentOffset.y
            isInstalling = true
            collection.frame = view.bounds
            lastSize = nextSize
            let bottom = max(-collection.contentInset.top, layout.height - nextSize.height + collection.contentInset.bottom)
            collection.contentOffset.y = latest ? bottom : min(bottom, max(-collection.contentInset.top, offset))
            lastOffset = collection.contentOffset.y
            completeProjections = completeProjections.filter { $0.value.projection.height > minimumHeight }
            layout.invalidateLayout()
            isInstalling = false
            updateVisibleHeaderAppearances()
            return
        }
        cancelLatestScroll()
        let focus = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY))
        let focusY = focus.map { $0.frame.midY - collection.contentOffset.y }
        let sourceHeight = max(1, collection.bounds.height)
        let wasAtLatest = isAtLatest
        let wasAtTop = collection.contentOffset.y <= -collection.contentInset.top + 1
        collection.frame = view.bounds
        gesture = nil
        completePresentationCleanup()
        lastSize = view.bounds.size
        completeProjections.removeAll()
        guard let catalog else { return }
        if let anchor = pendingRootReturn, scale.isAssets, input?.isActive == true,
           let asset = catalog.assetIndexes[anchor.assetID]
        {
            install(makeProjection(scale: scale, focus: asset), focusing: asset,
                    viewportY: anchor.viewportFraction * collection.bounds.height,
                    latest: anchor.atLatest, alignTop: anchor.atTop && !anchor.atLatest)
            pendingRootReturn = nil
            return
        }
        let asset = focus.map(representativeIndex) ?? max(0, catalog.assets.count - 1)
        let next = makeProjection(scale: scale, focus: asset)
        install(next, focusing: asset, viewportY: focusY.map { $0 / sourceHeight * view.bounds.height },
                latest: focus == nil || wasAtLatest, alignTop: wasAtTop && !wasAtLatest)
        if catalog.assets.isEmpty {
            loadOlderIfNeeded()
        }
    }

    private func rebuildForAppearance() {
        guard UIApplication.shared.applicationState == .active, viewIfLoaded?.window != nil else {
            deferredAppearanceRebuild = true
            return
        }
        deferredAppearanceRebuild = false
        guard catalog != nil, lastSize.width > 0 else { return }
        completeProjections.removeAll()
        interrupted()
        let focus = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY))
        let asset = focus.map(representativeIndex) ?? max(0, catalog!.assets.count - 1)
        let wasAtTop = collection.contentOffset.y <= -collection.contentInset.top + 1
        install(makeProjection(scale: scale, focus: asset), focusing: asset,
                viewportY: focus.map { $0.frame.midY - collection.contentOffset.y },
                latest: isAtLatest, alignTop: wasAtTop && !isAtLatest)
    }

    @objc private func restoreDeferredAppearance() {
        guard deferredAppearanceRebuild else { return }
        rebuildForAppearance()
    }

    /// State setters during presentation can synchronously re-enter SwiftUI before
    /// isActive becomes false. Freeze geometry before the first setter, not after.
    func beginViewerPresentation() {
        viewerPresentationPending = true
        collection.isUserInteractionEnabled = false
    }

    func updateFromSwiftUI(_ value: TimelineSemanticCollectionView) {
        #if DEBUG
            let workStartedAt = CACurrentMediaTime()
            defer { scrollPerformanceDiagnostics.recordWork("GridUpdate", seconds: CACurrentMediaTime() - workStartedAt) }
        #endif
        isUpdatingSwiftUI = true
        defer { isUpdatingSwiftUI = false }
        update(value)
    }

    func update(_ value: TimelineSemanticCollectionView) {
        loadViewIfNeeded()
        if !value.isActive || !value.assetSelectionActive || value.revision != revision
            || value.scale != scale || input?.media !== value.media
        {
            finishSelectionDrag()
        }
        rangeSelectionPan.isEnabled = value.isActive && value.assetSelectionActive && value.scale.isAssets
        (collection as? TimelineSemanticCollectionSurface)?.blocksNativeRootPaging = value.isActive && value.assetSelectionActive
        #if DEBUG
            if !value.isActive || !value.scale.isAssets {
                scrollPerformanceDiagnostics.stop()
            }
        #endif
        if gesture != nil || animator != nil {
            deferredInput = value
            if !value.isActive {
                interrupted()
            }
            return
        }
        let previousVisibility = input
        if !value.isActive || viewerPresentationPending, let installed = suspendedProjectionInput ?? input,
           projection != nil, installed.scale == value.scale, installed.media === value.media
        {
            suspendedProjectionInput = installed
            if !value.isActive {
                viewerPresentationPending = false
            }
            input = value
            cancelSelectionPresence()
            collection.isUserInteractionEnabled = false
            collection.accessibilityElementsHidden = true
            cancelLatestScroll()
            updateSourceVisibility(value, previous: previousVisibility)
            for cell in collection.visibleCells {
                (cell as? TimelineSemanticCollectionCell)?.coverVisibility?.setVisible(false, deferred: isUpdatingSwiftUI)
            }
            return
        }
        // Compare against the projection that is actually installed, not the newest
        // covered-grid input. This applies catalog/scene/inset changes once on return.
        let resumingProjection = suspendedProjectionInput != nil
        let previous = suspendedProjectionInput ?? input
        suspendedProjectionInput = nil
        let sceneChanged = previous?.effectiveScenePlan?.revision != value.effectiveScenePlan?.revision
            || previous?.assetSelectionActive != value.assetSelectionActive
        if sceneChanged, value.isActive, previous?.isActive == true, !resumingProjection,
           previous?.assetSelectionActive == value.assetSelectionActive,
           projection != nil, revision == value.revision, scale == value.scale, lastSize.width > 0
        {
            let key = SceneGeometryKey(revision: value.revision, scene: value.effectiveScenePlan?.revision,
                                       scale: value.scale, size: lastSize,
                                       minimumHeight: max(0, collection.bounds.height - value.bottomClearance),
                                       isPhone: traitCollection.userInterfaceIdiom == .phone,
                                       dark: traitCollection.userInterfaceStyle == .dark, owner: value.media.management.generation)
            pendingSceneInput = value
            if preparedSceneGeometry?.key != key {
                if sceneGeometryKey != key {
                    sceneGeometryTask?.cancel()
                    sceneGeometryKey = key
                    let catalog = value.catalog, plan = value.effectiveScenePlan
                    sceneGeometryTask = Task { [weak self] in
                        guard let result = try? await Self.prepareSceneGeometry(catalog: catalog, plan: plan, key: key),
                              !Task.isCancelled, let self, sceneGeometryKey == key,
                              value.media.management.generation == key.owner else { return }
                        preparedSceneGeometry = (key, result.0, result.1)
                        sceneGeometryTask = nil
                        if !collection.isDragging, !collection.isDecelerating, input?.isActive == true,
                           let pendingSceneInput
                        {
                            update(pendingSceneInput)
                        }
                    }
                }
                return
            }
        } else {
            // Visibility/selection/catalog transitions keep their immediate lifecycle
            // contract. An old preparation cannot replace a returning grid's input.
            sceneGeometryTask?.cancel(); sceneGeometryTask = nil
            sceneGeometryKey = nil; preparedSceneGeometry = nil; pendingSceneInput = nil
        }
        let completesOpeningWindow = previous?.isOpeningWindow == true && !value.isOpeningWindow
        if completesOpeningWindow, value.isActive, collection.isDragging || collection.isDecelerating {
            deferredInput = value
            return
        }
        if completesOpeningWindow {
            deferredInput = nil
        }
        input = value
        // Selection-only changes update UIKit badges, never recreate image roots or projections.
        if previous?.selectedAssetIDs != value.selectedAssetIDs || previous?.assetSelectionActive != value.assetSelectionActive {
            for cell in collection.visibleCells {
                guard let cell = cell as? TimelineSemanticCollectionCell else { continue }
                cell.setSelection(active: value.assetSelectionActive && cell.coverAssetID != nil && scale.isAssets,
                                  selected: cell.coverAssetID.map(value.selectedAssetIDs.contains) ?? false)
            }
        }
        if previous?.presenceRevision != value.presenceRevision {
            selectionPresenceIDs = []
        }
        refreshSelectionPresence()
        if previous == nil, pendingRootReturn == nil {
            pendingRootReturn = value.runtime.browsingAnchor
        }
        if !resumingProjection, pendingRootReturn == nil, pendingSceneAnchor == nil, let previous, revision == value.revision, scale == value.scale,
           previous.isOpeningWindow == value.isOpeningWindow,
           previous.isActive == value.isActive, previous.latestRequest == value.latestRequest,
           previous.hiddenThumbnailID == value.hiddenThumbnailID, previous.hiddenLivePhotoID == value.hiddenLivePhotoID,
           previous.additionalHiddenThumbnailIDs == value.additionalHiddenThumbnailIDs,
           previous.additionalHiddenBadgeIDs == value.additionalHiddenBadgeIDs,
           previous.effectiveScenePlan?.revision == value.effectiveScenePlan?.revision,
           previous.assetSelectionActive == value.assetSelectionActive,
           abs(previous.bottomClearance - value.bottomClearance) < 0.5,
           abs(previous.topClearance - value.topClearance) < 0.5,
           abs((previous.pinnedHeaderTopClearance ?? previous.topClearance)
               - (value.pinnedHeaderTopClearance ?? value.topClearance)) < 0.5,
           previous.media === value.media
        {
            return
        }
        collection.isUserInteractionEnabled = value.isActive
        collection.accessibilityElementsHidden = !value.isActive
        let oldFocus = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY))
        let oldFocusID = oldFocus.flatMap { item in catalog.map { $0.assets[representativeIndex(item)].id } }
        let focusY = oldFocus.map { $0.frame.midY - collection.contentOffset.y }
        let latest = projection == nil || isAtLatest
        let wasAtTop = collection.contentOffset.y <= -collection.contentInset.top + 1
        let needsCatalog = revision != value.revision || completesOpeningWindow
        let needsScenes = previous?.effectiveScenePlan?.revision != value.effectiveScenePlan?.revision
            || previous?.assetSelectionActive != value.assetSelectionActive
        if needsCatalog || needsScenes {
            completeProjections.removeAll()
        }
        catalog = value.catalog
        revision = value.revision
        if needsCatalog || needsScenes {
            if let prepared = preparedSceneGeometry {
                resolvedScenes = prepared.scenes
            } else {
                resolvedScenes = value.effectiveScenePlan.map { ResolvedTimelineScenes(plan: $0, catalog: value.catalog) }
            }
        }
        let needsScale = scale != value.scale
        scale = value.scale
        let bottomInsetChanged = abs(collection.contentInset.bottom - value.bottomClearance) > 0.5
        let largestMinimumHeight = max(0, collection.bounds.height - min(collection.contentInset.bottom, value.bottomClearance))
        let bottomAlignmentChanged = bottomInsetChanged && (projection?.height ?? 0) <= largestMinimumHeight
        if bottomInsetChanged {
            // Only a short, bottom-aligned projection depends on this clearance.
            // Full-library geometry must survive compact-tab-bar changes.
            completeProjections = completeProjections.filter { $0.value.projection.height > largestMinimumHeight }
        }
        if let prepared = preparedSceneGeometry {
            completeProjections[value.scale] = prepared.projection
            preparedSceneGeometry = nil; pendingSceneInput = nil; sceneGeometryKey = nil
        }
        let topInsetChanged = abs(collection.contentInset.top - value.topClearance) > 0.5
        let pinnedInset = value.pinnedHeaderTopClearance ?? value.topClearance
        let pinnedInsetChanged = abs(layout.pinnedHeaderTopInset - pinnedInset) > 0.5
        let latestRequested = value.latestRequest != lastLatestRequest
        lastLatestRequest = value.latestRequest
        let jumpToLatest = latestRequested && value.isActive && (previous != nil || pendingRootReturn == nil)
        if !jumpToLatest, needsCatalog || needsScale || bottomInsetChanged || !value.isActive {
            cancelLatestScroll()
        }
        let oldOffsetY = collection.contentOffset.y
        let oldBottomGap = max(0, layout.height - oldOffsetY - collection.bounds.height + collection.contentInset.bottom)
        isInstalling = true
        collection.contentInset = UIEdgeInsets(top: value.topClearance, left: 0, bottom: value.bottomClearance, right: 0)
        layout.pinnedHeaderTopInset = pinnedInset
        collection.verticalScrollIndicatorInsets = UIEdgeInsets(
            top: value.topClearance + TimelineSemanticProjection.topPadding,
            left: 0,
            bottom: value.bottomClearance + TimelineSemanticProjection.bottomPadding,
            right: 0
        )
        if bottomInsetChanged, !bottomAlignmentChanged {
            let bottom = max(-value.topClearance, layout.height - collection.bounds.height + value.bottomClearance)
            collection.contentOffset.y = latest ? bottom : min(bottom, max(-value.topClearance, oldOffsetY))
            lastOffset = collection.contentOffset.y
        }
        if (topInsetChanged || pinnedInsetChanged) && !bottomInsetChanged {
            collection.contentOffset.y = wasAtTop && !latest ? -value.topClearance : oldOffsetY
            lastOffset = collection.contentOffset.y
            layout.invalidateLayout()
        }
        isInstalling = false
        if topInsetChanged || pinnedInsetChanged {
            updateVisibleHeaderAppearances()
        }
        let projectionMissing = projection == nil
        if needsCatalog || needsScale {
            representativeAssets = [:]
        }
        // A latest request can arrive in the same SwiftUI transaction as a new
        // catalog. Build its final destination once instead of installing the
        // old focus and immediately replacing it with the newest window.
        if let anchor = pendingRootReturn, scale.isAssets, value.isActive, !value.catalog.assets.isEmpty,
           value.catalog.assetIndexes[anchor.assetID] == nil
        {
            pendingRootReturn = preGroupingAnchor.flatMap {
                value.catalog.assetIndexes[$0.assetID] != nil ? $0 : nil
            }
        }
        if let anchor = pendingSceneAnchor, scale.isAssets, value.isActive,
           let original = value.catalog.assetIndexes[anchor.assetID], lastSize.width > 0
        {
            let focus = resolvedScenes?.visibleAnchor(for: original) ?? original
            install(makeProjection(scale: scale, focus: focus), focusing: focus, viewportY: anchor.viewportY,
                    latest: false, refreshContents: true)
            pendingSceneAnchor = nil
            pendingRootReturn = nil
        } else if let anchor = pendingRootReturn, scale.isAssets, value.isActive,
                  let focus = value.catalog.assetIndexes[anchor.assetID], lastSize.width > 0
        {
            install(makeProjection(scale: scale, focus: focus), focusing: focus,
                    viewportY: anchor.viewportFraction * collection.bounds.height,
                    latest: anchor.atLatest, refreshContents: needsCatalog,
                    alignTop: anchor.atTop && !anchor.atLatest && !completesOpeningWindow)
            pendingRootReturn = nil
        } else if jumpToLatest {
            pendingRootReturn = nil
            if latestScrollSpring != nil, !needsCatalog, !needsScale {
                // The same running spring already targets latest. Repeated
                // retaps must not reinstall its window or reset its velocity.
            } else if lastSize.width > 0 {
                let velocity = latestScrollSpring?.velocity
                    ?? (scrollSampleTimestamp.map { CACurrentMediaTime() - $0 < 0.15 } == true ? scrollVelocity : 0)
                cancelLatestScroll()
                let focus = max(0, value.catalog.assets.count - 1)
                install(makeProjection(scale: scale, focus: focus), focusing: focus, viewportY: nil, latest: true,
                        refreshContents: needsCatalog)
                if previous != nil {
                    settleLatestScroll(distance: needsCatalog || needsScale ? collection.bounds.height : oldBottomGap, velocity: velocity)
                }
            }
        } else if needsCatalog || needsScale || needsScenes || projectionMissing || bottomAlignmentChanged {
            let focus = oldFocusID.flatMap { value.catalog.assetIndexes[$0] } ?? max(0, value.catalog.assets.count - 1)
            if lastSize.width > 0 {
                install(makeProjection(scale: scale, focus: focus, range: needsCatalog || needsScale || needsScenes || projectionMissing ? nil : projection?.nodeRange),
                        focusing: focus, viewportY: focusY, latest: latest && !needsScale,
                        refreshContents: needsCatalog || needsScenes, alignTop: wasAtTop && !latest && !needsScale && !completesOpeningWindow)
            }
        }
        updateSourceVisibility(value, previous: previousVisibility)
        let activityChanged = previousVisibility?.isActive != value.isActive
        if activityChanged, value.isActive {
            publishViewport()
            scheduleStartupPhotoDisplayCheck()
        }
        if topInsetChanged, !bottomInsetChanged {
            publishViewport()
        }
    }

    /// Scene responses may arrive during a fling. Compute immutable full-library
    /// geometry off MainActor; install its bounded window only after scrolling ends.
    @concurrent private static func prepareSceneGeometry(catalog: TimelineSemanticCatalog, plan: TimelineScenePlan?,
                                                         key: SceneGeometryKey) async throws -> (ResolvedTimelineScenes?, CompleteProjection)
    {
        try Task.checkCancellation()
        let scenes = plan.map { ResolvedTimelineScenes(plan: $0, catalog: catalog) }
        let original = TimelineSemanticProjection.complete(catalog: catalog, scale: key.scale, size: key.size,
                                                           isPhone: key.isPhone, dark: key.dark)
        try Task.checkCancellation()
        let geometry = scenes.map { TimelineSceneGeometry.apply(to: original, scenes: $0, size: key.size,
                                                                isPhone: key.isPhone, dark: key.dark) } ?? original
        let result = CompleteProjection(geometry.bottomAligned(minimumHeight: key.minimumHeight))
        try Task.checkCancellation()
        return (scenes, result)
    }

    /// A hero needs only its source/badge roots changed, not a new grid snapshot.
    private func updateSourceVisibility(_ value: TimelineSemanticCollectionView, previous: TimelineSemanticCollectionView?) {
        let hiddenChanged = hiddenThumbnailID != value.hiddenThumbnailID || hiddenLivePhotoID != value.hiddenLivePhotoID
            || previous?.additionalHiddenThumbnailIDs != value.additionalHiddenThumbnailIDs
            || previous?.additionalHiddenBadgeIDs != value.additionalHiddenBadgeIDs
        var changedHiddenIDs = (previous?.additionalHiddenThumbnailIDs ?? []).symmetricDifference(value.additionalHiddenThumbnailIDs)
        changedHiddenIDs.formUnion((previous?.additionalHiddenBadgeIDs ?? []).symmetricDifference(value.additionalHiddenBadgeIDs))
        if hiddenThumbnailID != value.hiddenThumbnailID {
            changedHiddenIDs.formUnion([hiddenThumbnailID, value.hiddenThumbnailID].compactMap(\.self))
        }
        if hiddenLivePhotoID != value.hiddenLivePhotoID {
            changedHiddenIDs.formUnion([hiddenLivePhotoID, value.hiddenLivePhotoID].compactMap(\.self))
        }
        hiddenThumbnailID = value.hiddenThumbnailID
        hiddenLivePhotoID = value.hiddenLivePhotoID
        let activityChanged = previous?.isActive != value.isActive
        // Asset roots do not consume isActive. Their UIKit interaction/accessibility was already
        // updated above; only source/badge visibility changes need to replace a hosted root.
        // Grouped covers still receive activity so an obscured slideshow stops immediately.
        if !changedHiddenIDs.isEmpty || (!scale.isAssets && (hiddenChanged || activityChanged)) {
            for path in collection.indexPathsForVisibleItems {
                if scale.isAssets {
                    guard let cell = collection.cellForItem(at: path) as? TimelineSemanticCollectionCell,
                          let id = cell.nodeID, changedHiddenIDs.contains(id) else { continue }
                }
                configure(path)
            }
        }
    }

    private var isAtLatest: Bool {
        guard let projection, let catalog else { return true }
        return projection.nodeRange.upperBound == catalog.count(at: scale)
            && layout.height - collection.contentOffset.y - collection.bounds.height + collection.contentInset.bottom < 24
    }

    private func settleLatestScroll(distance: CGFloat, velocity: CGFloat) {
        let destination = collection.contentOffset
        let start = TimelineLatestScrollPolicy.startOffset(
            distance: distance, destination: destination.y, minimumOffset: -collection.contentInset.top,
            viewportHeight: collection.bounds.height,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        )
        guard destination.y - start > 1 else { return }
        // Only the destination window is materialized. Settle through its last
        // viewport instead of scrolling through unmaterialized history.
        isInstalling = true
        collection.setContentOffset(CGPoint(x: destination.x, y: start), animated: false)
        collection.layoutIfNeeded()
        lastOffset = start
        scrollSampleTimestamp = nil
        isInstalling = false
        latestScrollSpring = .init(position: start, velocity: velocity, destination: destination.y)
        latestScrollTimestamp = nil
        let link = CADisplayLink(target: self, selector: #selector(advanceLatestScroll(_:)))
        latestScrollDisplayLink = link
        link.add(to: .main, forMode: .common)
    }

    private func cancelLatestScroll() {
        latestScrollDisplayLink?.invalidate()
        latestScrollDisplayLink = nil
        latestScrollSpring = nil
        latestScrollTimestamp = nil
    }

    @objc private func advanceLatestScroll(_ link: CADisplayLink) {
        guard var spring = latestScrollSpring, input?.isActive == true,
              !collection.isTracking, !collection.isDragging else { cancelLatestScroll(); return }
        if UIAccessibility.isReduceMotionEnabled {
            cancelLatestScroll()
            collection.setContentOffset(CGPoint(x: 0, y: spring.destination), animated: false)
            publishScrollGestureBoundary()
            publishViewport()
            return
        }
        let elapsed = latestScrollTimestamp.map { link.timestamp - $0 } ?? link.duration
        latestScrollTimestamp = link.timestamp
        let finished = spring.advance(by: elapsed)
        let bounded = min(max(-collection.contentInset.top, spring.position),
                          max(0, layout.height - collection.bounds.height + collection.contentInset.bottom))
        if bounded != spring.position {
            spring.position = bounded
            spring.velocity = 0
        }
        latestScrollSpring = spring
        collection.setContentOffset(CGPoint(x: 0, y: spring.position), animated: false)
        if finished {
            cancelLatestScroll()
            scrollVelocity = 0
            publishScrollGestureBoundary()
            publishViewport()
        }
    }

    private func makeProjection(scale: TimelineSemanticScale, focus: Int, range: Range<Int>? = nil) -> TimelineSemanticProjection {
        #if DEBUG
            let workStartedAt = CACurrentMediaTime()
            defer { scrollPerformanceDiagnostics.recordWork("ProjectionBuild", seconds: CACurrentMediaTime() - workStartedAt) }
        #endif
        let interval = Self.signposter.beginInterval("ProjectionBuild", id: Self.signposter.makeSignpostID())
        defer { Self.signposter.endInterval("ProjectionBuild", interval) }
        let complete = completeProjection(at: scale)
        // UICollectionView already virtualizes cells. Keep asset metadata positions
        // stable across fast scrolling instead of rebasing a 180-item window.
        // No images or hosting controllers are materialized by this metadata array.
        if scale.isAssets {
            return complete
        }
        let indexed = completeProjections[scale]
        return complete.window(
            catalog: catalog!, focusAssetIndex: focus, size: lastSize,
            isPhone: traitCollection.userInterfaceIdiom == .phone, requestedRange: range, scenes: scale.isAssets ? resolvedScenes : nil,
            selectItems: indexed.map { cache in { range in cache.items(in: range) } }
        )
    }

    private func completeProjection(at scale: TimelineSemanticScale) -> TimelineSemanticProjection {
        #if DEBUG
            let workStartedAt = CACurrentMediaTime()
            defer { scrollPerformanceDiagnostics.recordWork("CompleteProjection", seconds: CACurrentMediaTime() - workStartedAt) }
        #endif
        if let cached = completeProjections[scale] {
            return cached.projection
        }
        let original = TimelineSemanticProjection.complete(
            catalog: catalog!, scale: scale, size: lastSize,
            isPhone: traitCollection.userInterfaceIdiom == .phone,
            dark: traitCollection.userInterfaceStyle == .dark
        )
        let geometry = resolvedScenes.map {
            TimelineSceneGeometry.apply(to: original, scenes: $0, size: lastSize,
                                        isPhone: traitCollection.userInterfaceIdiom == .phone, dark: traitCollection.userInterfaceStyle == .dark)
        } ?? original
        let complete = geometry.bottomAligned(minimumHeight: max(0, collection.bounds.height - collection.contentInset.bottom))
        // Keep the active and neighboring scales warm without retaining every
        // full-library asset layout after traversing the zoom ladder.
        if completeProjections.count >= 3,
           let furthest = completeProjections.keys.max(by: {
               abs($0.rawValue - self.scale.rawValue) < abs($1.rawValue - self.scale.rawValue)
           })
        {
            completeProjections.removeValue(forKey: furthest)
        }
        completeProjections[scale] = CompleteProjection(complete)
        return complete
    }

    /// Full asset grids reuse their prepared spatial index. Date-card windows
    /// remain bounded, so their fallback never scans the full asset catalog.
    private func projectionIndexes(_ value: TimelineSemanticProjection, in area: CGRect) -> [Int] {
        if value.scale.isAssets, let prepared = completeProjections[value.scale] {
            return prepared.frameIndex.indices(in: area)
        }
        return value.items.indices.filter { value.items[$0].frame.intersects(area) }
    }

    private func offset(for next: TimelineSemanticProjection, focus: Int, viewportY: CGFloat?, latest: Bool) -> CGFloat {
        let height = max(next.height, collection.bounds.height - collection.contentInset.bottom)
        let maximum = max(0, height - collection.bounds.height + collection.contentInset.bottom)
        let target = next.scale.isAssets ? resolvedScenes?.visibleAnchor(for: focus) ?? focus : focus
        guard !latest, let item = next.items.first(where: { !$0.isHeader && $0.assetRange.contains(target) }) else { return maximum }
        return min(maximum, max(-collection.contentInset.top, item.frame.midY - (viewportY ?? collection.bounds.height / 2)))
    }

    private func install(_ next: TimelineSemanticProjection, focusing focus: Int, viewportY: CGFloat?, latest: Bool,
                         refreshContents: Bool = false, alignTop: Bool = false)
    {
        #if DEBUG
            let workStartedAt = CACurrentMediaTime()
            defer { scrollPerformanceDiagnostics.recordWork("CollectionInstall", seconds: CACurrentMediaTime() - workStartedAt) }
        #endif
        if !next.scale.isAssets {
            captureRootReturnOrigin()
        }
        installationCount += 1
        let interval = Self.signposter.beginInterval("CollectionInstall", id: Self.signposter.makeSignpostID())
        defer { Self.signposter.endInterval("CollectionInstall", interval) }
        isInstalling = true
        let oldScale = projection?.scale
        let replaceScaleBehindTransition = oldScale != nil && oldScale != next.scale && transitionSurface != nil
        let oldIDs = Set(dataSource.snapshot().itemIdentifiers)
        if oldScale != next.scale || refreshContents {
            olderExpansionRearmOffset = nil
            newerExpansionRearmOffset = nil
        }
        projection = next
        materializedAssetBounds = nil
        for item in next.items where !item.isHeader {
            let previous = materializedAssetBounds
            materializedAssetBounds = (min(previous?.minY ?? item.frame.minY, item.frame.minY),
                                       max(previous?.maxY ?? item.frame.maxY, item.frame.maxY))
        }
        itemIndexes = Dictionary(uniqueKeysWithValues: next.items.enumerated().map { ($0.element.id, $0.offset) })
        scale = next.scale
        let prepared = next.scale.isAssets ? completeProjections[next.scale] : nil
        layout.installFrames(prepared?.frames ?? next.items.map(\.frame), preparedIndex: prepared?.frameIndex)
        layout.headerIndices = next.scale.isAssets ? next.items.indices.filter { next.items[$0].isHeader } : []
        layout.height = max(next.height, collection.bounds.height - collection.contentInset.bottom)
        let y = alignTop ? -collection.contentInset.top : offset(for: next, focus: focus, viewportY: viewportY, latest: latest)
        UIView.performWithoutAnimation {
            var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
            snapshot.appendSections([0])
            let ids = next.items.map(\.id)
            snapshot.appendItems(ids)
            let applyInterval = Self.signposter.beginInterval("SnapshotApply", id: Self.signposter.makeSignpostID())
            #if DEBUG
                let applyIntervalStartedAt = CACurrentMediaTime()
            #endif
            if replaceScaleBehindTransition {
                // The transition surface already owns the visible pixels. A
                // full scale change replaces its item identities, so avoid
                // diffable batch rebasing of cells that cannot be reused.
                dataSource.applySnapshotUsingReloadData(snapshot)
            } else {
                dataSource.apply(snapshot, animatingDifferences: false)
            }
            Self.signposter.endInterval("SnapshotApply", applyInterval)
            #if DEBUG
                scrollPerformanceDiagnostics.recordWork("SnapshotApply", seconds: CACurrentMediaTime() - applyIntervalStartedAt)
            #endif
            let layoutInterval = Self.signposter.beginInterval("CollectionLayout", id: Self.signposter.makeSignpostID())
            #if DEBUG
                let layoutIntervalStartedAt = CACurrentMediaTime()
            #endif
            layout.invalidateLayout()
            collection.contentOffset = CGPoint(x: 0, y: y)
            collection.layoutIfNeeded()
            Self.signposter.endInterval("CollectionLayout", layoutInterval)
            #if DEBUG
                scrollPerformanceDiagnostics.recordWork("CollectionLayout", seconds: CACurrentMediaTime() - layoutIntervalStartedAt)
            #endif
            if !replaceScaleBehindTransition, oldScale != next.scale || refreshContents {
                let configureInterval = Self.signposter.beginInterval("VisibleCellConfigure", id: Self.signposter.makeSignpostID())
                #if DEBUG
                    let configureIntervalStartedAt = CACurrentMediaTime()
                #endif
                for path in collection.indexPathsForVisibleItems {
                    if let id = dataSource.itemIdentifier(for: path), oldIDs.contains(id) {
                        configure(path)
                    }
                }
                Self.signposter.endInterval("VisibleCellConfigure", configureInterval)
                #if DEBUG
                    scrollPerformanceDiagnostics.recordWork("VisibleCellConfigure", seconds: CACurrentMediaTime() - configureIntervalStartedAt)
                #endif
            }
        }
        lastOffset = y
        isInstalling = false
        updateVisibleHeaderAppearances()
        let viewportInterval = Self.signposter.beginInterval("ViewportPublish", id: Self.signposter.makeSignpostID())
        publishViewport()
        Self.signposter.endInterval("ViewportPublish", viewportInterval)
    }

    func collectionView(_: UICollectionView, numberOfItemsInSection _: Int) -> Int {
        projection?.items.count ?? 0
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "semantic", for: indexPath)
        configure(indexPath, cell: cell as? TimelineSemanticCollectionCell)
        return cell
    }

    private func configure(_ path: IndexPath, cell supplied: TimelineSemanticCollectionCell? = nil) {
        #if DEBUG
            let workStartedAt = CACurrentMediaTime()
            defer { scrollPerformanceDiagnostics.recordWork("CellConfigure", seconds: CACurrentMediaTime() - workStartedAt) }
        #endif
        guard let input, let catalog, let projection, projection.items.indices.contains(path.item),
              let cell = supplied ?? collection.cellForItem(at: path) as? TimelineSemanticCollectionCell else { return }
        let item = projection.items[path.item]
        if cell.nodeID != item.id {
            cell.coverImage = nil
            cell.coverImageAssetID = nil
        }
        cell.contentView.isUserInteractionEnabled = true
        cell.clipsToBounds = true
        cell.contentView.clipsToBounds = true
        cell.isAccessibilityElement = false
        cell.accessibilityIdentifier = nil
        cell.accessibilityLabel = nil
        cell.accessibilityTraits = []
        cell.nodeID = item.id
        let assetIndex = representativeIndex(item)
        let asset = catalog.assets[assetIndex]
        let coversVisible = input.isActive && gesture == nil && transitionSurface == nil
        if item.isHeader {
            let date = catalog.assets[item.assetRange.lowerBound].timelineLocalDate
            let displayedY = layout.layoutAttributesForItem(at: path)?.frame.minY ?? item.frame.minY
            let initiallyPinned = displayedY > item.frame.minY + 0.5
            cell.setHeaderContent(
                title: dayHeaderTitle(date),
                count: "\(item.assetRange.count.formatted()) items",
                naturalY: item.frame.minY,
                pinned: initiallyPinned
            )
            cell.setHeaderOpacity(headerOpacity(at: path.item))
            cell.setHeaderBackgroundOpacity(headerBackgroundOpacity(at: path.item))
        } else if scale.isAssets {
            cell.coverAssetID = asset.id
            cell.setHostedContent(
                TimelineAssetThumbnail(asset: asset, media: input.media,
                                       assetLayout: .square,
                                       requestSide: max(item.frame.width, item.frame.height),
                                       visibilityChanged: { _, _ in }, viewportChanged: { _, _ in },
                                       transitionNamespace: input.namespace,
                                       assetSelected: { [weak self] selected in
                                           self?.activateAsset(selected.id)
                                       },
                                       placeholderImage: handoffImages[item.id],
                                       imageLoaded: { [weak self, weak cell] image in
                                           guard cell?.nodeID == item.id, cell?.coverAssetID == asset.id else { return }
                                           cell?.coverImage = image
                                           cell?.coverImageAssetID = asset.id
                                           self?.scheduleStartupPhotoDisplayCheck()
                                       },
                                       hiddenLivePhotoBadgeAssetID: input.hiddenLivePhotoID,
                                       hiddenReturningThumbnailAssetID: input.hiddenThumbnailID)
                    .environment(\.timelineHiddenSourceAssetIDs, input.additionalHiddenThumbnailIDs)
                    .environment(\.timelineHiddenBadgeAssetIDs, input.additionalHiddenBadgeIDs)
                    .modifier(TimelineSceneDecoration(group: resolvedScenes?.covers[assetIndex],
                                                      originalDate: sceneMemberDate(at: assetIndex),
                                                      hidden: input.additionalHiddenBadgeIDs.contains(asset.id) || input.hiddenThumbnailID == asset.id,
                                                      toggle: { [weak self] in self?.toggleSceneGroup(at: asset.id) }))
                    .environment(\.timelineAssetPreviewAction, TimelineAssetPreviewAction { [weak self] asset, image, _ in
                        guard let self, gesture == nil, animator == nil,
                              let input = self.input, input.isActive, !input.assetSelectionActive else { return }
                        input.previewAsset?.open(asset, image, Array(catalog.assets[max(0, assetIndex - 80) ..< min(catalog.assets.count, assetIndex + 81)].reversed()))
                    }),
                parent: self
            )
        } else {
            let group = catalog.groups[scale]![item.nodeIndex]
            let coverCount = min(TimelineGroupedCatalogEntry.coverLimit, item.assetRange.count)
            var covers = (0 ..< coverCount).map { slot in
                catalog.assets[item.assetRange.lowerBound + slot * (item.assetRange.count - 1) / max(1, coverCount - 1)]
            }
            covers.removeAll { $0.id == asset.id }
            covers.insert(asset, at: 0)
            // 日/月封面优先复用组内已验证本机关联；只看有界候选，不为滚动扫描整库。
            let localCover = item.assetRange.prefix(64).lazy.map { catalog.assets[$0] }.first {
                input.media.localMediaMatches.hasLocalPhotoIdentity(assetID: $0.id, revision: $0.thumbnailRevision)
            } ?? covers.first {
                input.media.localMediaMatches.hasLocalPhotoIdentity(assetID: $0.id, revision: $0.thumbnailRevision)
            }
            if let localCover {
                covers.removeAll { $0.id == localCover.id }
                covers.insert(localCover, at: 0)
            }
            let coverRevisions = Dictionary(uniqueKeysWithValues: covers.map { ($0.id, $0.thumbnailRevision) })
            let motion = TimelineRangeCoverMotion(
                rotates: !(scale == .day && item.isFeatured),
                durationScale: item.isFeatured && scale != .day ? 1.5 : 1,
                initialDelay: Double(TimelineRangeMosaicPlanner.stableSeed(item.id) % 1000) / 1000 * TimelineCoverAnimation.cycleDuration
            )
            cell.coverAssetID = asset.id
            let contentID = "\(item.id):\(revision ?? 0)"
            let placeholderImage = handoffImages[item.id]
            let coverVisibility = TimelineSemanticCoverVisibility(isVisible: coversVisible)
            cell.setHostedContent(
                TimelineSemanticObservedVisibility(visibility: coverVisibility) { [weak self, weak cell] visible in
                    PhotosRangeCard(title: group.route.navigationTitle, count: group.assets.count,
                                    systemImage: "calendar", assets: covers, media: input.media,
                                    motion: motion, externallyVisible: visible,
                                    placeholderImage: placeholderImage,
                                    imageLoaded: { [weak self, weak cell] assetID, image in
                                        guard let self, let cell, let thumbnailRevision = coverRevisions[assetID] else { return }
                                        groupCoverDidLoad(image, assetID: assetID, thumbnailRevision: thumbnailRevision,
                                                          nodeID: item.id, cell: cell)
                                    },
                                    onCoverChanged: { [weak cell] assetID in
                                        guard cell?.nodeID == item.id else { return }
                                        if cell?.coverAssetID != assetID {
                                            cell?.coverImage = nil
                                            cell?.coverImageAssetID = nil
                                        }
                                        cell?.coverAssetID = assetID
                                    })
                                    .id(contentID)
                },
                parent: self, coverVisibility: coverVisibility
            )
            cell.isAccessibilityElement = true
            cell.accessibilityLabel = "\(group.route.navigationTitle), \(group.assets.count) items"
            cell.accessibilityTraits = .button
        }
        cell.setSelection(active: input.assetSelectionActive && !item.isHeader && scale.isAssets,
                          selected: input.selectedAssetIDs.contains(asset.id))
        cell.setPresence(input.assetSelectionActive && !item.isHeader && scale.isAssets ? input.media.selectionPresence(for: asset) : nil)
        cell.setPresentationVisible(transitionSurface == nil || (isPresentationCrossfading && !item.isHeader))
    }

    /// assetID来自真实单张点击；折叠封面先展开，其他路径仍传原catalog邻域，不把封面当整组资产选择。
    func activateAsset(_ assetID: String) {
        guard gesture == nil, animator == nil, let input, input.isActive, let catalog,
              let index = catalog.assetIndexes[assetID] else { return }
        if let group = resolvedScenes?.covers[index], !group.expanded, !input.assetSelectionActive, toggleSceneGroup(at: assetID) {
            return
        }
        if input.assetSelectionActive {
            input.selectAsset(catalog.assets[index], []); return
        }
        input.selectAsset(catalog.assets[index], Array(catalog.assets[max(0, index - 80) ..< min(catalog.assets.count, index + 81)].reversed()))
    }

    #if DEBUG
        /// 只操作本App现有网格定位；用于观察真实cell图像，不合成系统触摸或打开详情。
        func liveRevealArrival(assetID: String) -> Bool {
            guard gesture == nil, animator == nil, input?.isActive == true, scale.isAssets,
                  let catalog, let index = catalog.assetIndexes[assetID], lastSize.width > 0 else { return false }
            // 和普通日期跳转一样先物化目标窗口，不能只在当前屏附近的projection里查找。
            install(makeProjection(scale: scale, focus: index), focusing: index,
                    viewportY: collection.bounds.height / 2, latest: false, refreshContents: true)
            collection.layoutIfNeeded()
            return true
        }

        func liveArrivalImages(expectedIDs: Set<String>) -> Set<String> {
            Set(collection.visibleCells.compactMap { cell -> String? in
                guard let cell = cell as? TimelineSemanticCollectionCell, let id = cell.coverAssetID,
                      cell.window != nil, !cell.isHidden, cell.hasContent, cell.contentView.alpha > 0.01,
                      cell.frame.intersects(collection.bounds), expectedIDs.contains(id.lowercased()),
                      cell.coverImage != nil, cell.coverImageAssetID == id else { return nil }
                return id.lowercased()
            })
        }

        /// Calls the same App-owned selection/preview actions as a decoded visible grid cell.
        /// This does not synthesize touches or claim to test recognizer arbitration.
        func liveDetailSelection(preview: Bool) -> Bool {
            guard gesture == nil, animator == nil, let input, input.isActive, let catalog, scale.isAssets else { return false }
            let visible = collection.visibleCells.compactMap { $0 as? TimelineSemanticCollectionCell }.sorted { $0.frame.minY < $1.frame.minY }
            guard let cell = visible.first(where: { cell in
                guard cell.coverImage != nil, let id = cell.coverAssetID, let index = catalog.assetIndexes[id] else { return false }
                let asset = catalog.assets[index]
                return asset.mediaKind == .image && asset.livePhotoVideoID == nil && resolvedScenes?.covers[index] == nil
            }), let id = cell.coverAssetID, let index = catalog.assetIndexes[id] else { return false }
            let assets = Array(catalog.assets[max(0, index - 80) ..< min(catalog.assets.count, index + 81)].reversed())
            if preview {
                input.previewAsset?.open(catalog.assets[index], cell.coverImage, assets)
            } else {
                activateAsset(id)
            }
            return true
        }
    #endif

    /// 跨日成员附注真正拍摄日；只读原catalog，不把封面日期写回成员摘要。
    private func sceneMemberDate(at index: Int) -> Date? {
        guard let catalog, let cover = resolvedScenes?.coverByMember[index], cover != index,
              TimelineCaptureDay(capturedAt: catalog.assets[cover].captureLocalDate) != TimelineCaptureDay(capturedAt: catalog.assets[index].captureLocalDate) else { return nil }
        return catalog.assets[index].captureLocalDate
    }

    /// coverID为已验证封面；先记录其当前屏幕Y再改显示状态，下次SwiftUI更新锚定该真实原asset索引。
    @discardableResult
    func toggleSceneGroup(at coverID: String) -> Bool {
        guard gesture == nil, animator == nil, let input, input.isActive, !input.assetSelectionActive,
              let index = catalog?.assetIndexes[coverID], let group = resolvedScenes?.covers[index],
              let projection, let itemIndex = itemIndexes[coverID], projection.items.indices.contains(itemIndex),
              !projection.items[itemIndex].isHeader else { return false }
        let item = projection.items[itemIndex]
        let anchor = (coverID, item.frame.midY - collection.contentOffset.y)
        guard input.toggleScene(group.id) else { return false }
        pendingSceneAnchor = anchor
        return true
    }

    func groupCoverDidLoad(_ image: UIImage, assetID: String, thumbnailRevision: Date,
                           nodeID: String, cell: TimelineSemanticCollectionCell)
    {
        guard let catalog, let assetIndex = catalog.assetIndexes[assetID],
              catalog.assets[assetIndex].thumbnailRevision == thumbnailRevision,
              cell.nodeID == nodeID, cell.coverAssetID == assetID else { return }
        cell.coverImage = image
        cell.coverImageAssetID = assetID
        // A native card can finish decoding before the transition's local-only
        // request. Share that ready image instead of revealing an empty tile.
        guard let surface = transitionSurface, let target, projection?.scale == target.scale,
              representativeAssets[nodeID] == assetIndex,
              target.items.contains(where: { $0.id == nodeID && $0.assetRange.contains(assetIndex) }),
              let tile = transitionItems.first(where: { $0.view.accessibilityIdentifier == "semantic-zoom-target:\(nodeID)" }),
              let imageView = tile.view as? UIImageView else { return }
        fillTransitionImage(image, into: imageView, destinationID: nodeID, surface: surface)
    }

    func collectionView(_: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt _: IndexPath) {
        // Cancel hosted thumbnail/slideshow tasks immediately when virtualized out.
        (cell as? TimelineSemanticCollectionCell)?.clearContent()
    }

    func collectionView(_: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if (cell as? TimelineSemanticCollectionCell)?.hasContent == false {
            configure(indexPath, cell: cell as? TimelineSemanticCollectionCell)
        }
        scheduleStartupPhotoDisplayCheck()
    }

    private func scheduleStartupPhotoDisplayCheck() {
        guard startupPhotoDisplayLink == nil, let input, input.isActive,
              awaitsOpeningDisplay(input),
              scale.isAssets, view.window != nil else { return }
        startupPhotoDisplayTicks = 0
        let link = CADisplayLink(target: self, selector: #selector(checkStartupPhotoDisplay(_:)))
        startupPhotoDisplayLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func checkStartupPhotoDisplay(_: CADisplayLink) {
        guard let input, input.isActive, view.window != nil,
              UIApplication.shared.applicationState != .background,
              awaitsOpeningDisplay(input), scale.isAssets
        else {
            stopStartupPhotoDisplayCheck()
            return
        }
        guard !isInstalling else { return }
        let viewport = collection.bounds.inset(by: collection.contentInset)
        let hasPhoto = collection.visibleCells.contains { cell in
            guard let cell = cell as? TimelineSemanticCollectionCell,
                  cell.coverImage != nil, let id = cell.coverImageAssetID,
                  id != input.hiddenThumbnailID, !input.additionalHiddenThumbnailIDs.contains(id) else { return false }
            return cell.frame.intersects(viewport)
        }
        guard hasPhoto else {
            stopStartupPhotoDisplayCheck()
            return
        }
        startupPhotoDisplayTicks += 1
        guard startupPhotoDisplayTicks >= 2 else { return }
        stopStartupPhotoDisplayCheck()
        if input.tracksStartupPhotos {
            input.media.noteVisibleStartupPhoto()
        }
        input.openingStore?.resumeOpeningHistory()
        input.openingTileDisplayed?()
    }

    private func awaitsOpeningDisplay(_ input: TimelineSemanticCollectionView) -> Bool {
        (input.tracksStartupPhotos && input.media.awaitsFirstVisibleStartupPhoto)
            || input.openingStore?.awaitsOpeningDisplay == true
            || input.openingTileDisplayed != nil
    }

    private func stopStartupPhotoDisplayCheck() {
        startupPhotoDisplayLink?.invalidate()
        startupPhotoDisplayLink = nil
    }

    func collectionView(_: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard gesture == nil, animator == nil, let input, let catalog, let projection,
              projection.items.indices.contains(indexPath.item), !scale.isAssets else { return }
        let item = projection.items[indexPath.item]
        guard !item.isHeader else { return }
        let cell = collection.cellForItem(at: indexPath) as? TimelineSemanticCollectionCell
        input.selectGroup(catalog.groups[scale]![item.nodeIndex].route, cell?.coverAssetID)
    }

    private func representativeIndex(_ item: TimelineSemanticProjection.Item) -> Int {
        if let catalog, let index = itemIndexes[item.id],
           let cell = collection.cellForItem(at: IndexPath(item: index, section: 0)) as? TimelineSemanticCollectionCell,
           let id = cell.coverAssetID, let assetIndex = catalog.assetIndexes[id], item.assetRange.contains(assetIndex)
        {
            return assetIndex
        }
        if let preferred = representativeAssets[item.id], item.assetRange.contains(preferred) {
            return preferred
        }
        return item.assetRange.upperBound - 1
    }

    private func focusedItem(at point: CGPoint) -> TimelineSemanticProjection.Item? {
        #if DEBUG
            let startedAt = CACurrentMediaTime()
            defer { scrollPerformanceDiagnostics.recordWork("FocusLookup", seconds: CACurrentMediaTime() - startedAt) }
        #endif
        guard let projection, let index = layout.focusedIndex(in: collection.bounds, at: point),
              projection.items.indices.contains(index) else { return nil }
        return projection.items[index]
    }

    private func selectionAssetIndex(at point: CGPoint) -> Int? {
        guard let projection else { return nil }
        let location = collection.convert(point, from: view)
        if let path = collection.indexPathForItem(at: location), projection.items.indices.contains(path.item),
           !projection.items[path.item].isHeader
        {
            return projection.items[path.item].assetRange.lowerBound
        }
        // 间隙、日期行或边缘只查当前可见空间窗口，不能扫描八万项catalog。
        return projectionIndexes(projection, in: collection.bounds).map { projection.items[$0] }
            .filter { !$0.isHeader }.min {
                hypot($0.frame.midX - location.x, $0.frame.midY - location.y)
                    < hypot($1.frame.midX - location.x, $1.frame.midY - location.y)
            }?.assetRange.lowerBound
    }

    @objc private func dragSelected(_ pan: UIPanGestureRecognizer) {
        selectionDragPoint = pan.location(in: view)
        switch pan.state {
        case .began:
            guard let input, input.isActive, input.assetSelectionActive, let catalog, let anchor = selectionAssetIndex(at: selectionDragStartPoint), catalog.assets.indices.contains(anchor) else { return }
            collection.setContentOffset(collection.contentOffset, animated: false)
            selectionDrag = SelectionDrag(plan: .init(anchor: anchor), baseline: input.selectedAssetIDs,
                                          selects: !input.selectedAssetIDs.contains(catalog.assets[anchor].id),
                                          revision: input.revision, owner: input.media.management.generation)
            #if DEBUG
                scrollPerformanceDiagnostics.recordSelectionEvent("began")
            #endif
            updateDragSelection()
            selectionScrollTime = 0
            let link = CADisplayLink(target: self, selector: #selector(scrollSelectionEdge(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
            link.add(to: .main, forMode: .common)
            selectionScrollLink = link
        case .changed:
            updateDragSelection()
        case .ended:
            updateDragSelection(); finishSelectionDrag()
        case .cancelled, .failed:
            finishSelectionDrag()
        default: break
        }
    }

    private func updateDragSelection() {
        guard var drag = selectionDrag, let input, input.isActive, input.assetSelectionActive,
              drag.revision == revision, drag.owner == input.media.management.generation,
              let catalog, let index = selectionAssetIndex(at: selectionDragPoint),
              catalog.assets.indices.contains(index) else { finishSelectionDrag(); return }
        let changes = drag.plan.advance(to: index)
        let count = changes.entered.reduce(0) { $0 + $1.count } + changes.exited.reduce(0) { $0 + $1.count }
        guard count <= 1024 else { finishSelectionDrag(); return }
        selectionDrag = drag
        #if DEBUG
            if count > 0 {
                scrollPerformanceDiagnostics.recordSelectionEvent("applied", delta: count)
            }
        #endif
        guard count > 0 else { return }
        var selected: [TimelineAssetSummary] = [], deselected: [TimelineAssetSummary] = []
        for range in changes.entered {
            for index in range {
                let asset = catalog.assets[index]
                if drag.selects {
                    selected.append(asset)
                } else {
                    deselected.append(asset)
                }
            }
        }
        for range in changes.exited {
            for index in range {
                let asset = catalog.assets[index]
                if drag.baseline.contains(asset.id) {
                    selected.append(asset)
                } else {
                    deselected.append(asset)
                }
            }
        }
        input.applySelection(selected, deselected)
    }

    @objc private func scrollSelectionEdge(_ link: CADisplayLink) {
        guard selectionDrag != nil, let input, input.isActive, input.assetSelectionActive else {
            finishSelectionDrag(); return
        }
        let elapsed = selectionScrollTime == 0 ? 1.0 / 30 : min(0.05, link.timestamp - selectionScrollTime)
        selectionScrollTime = link.timestamp
        let top = max(0, input.topClearance) + 40
        let bottom = max(top + 1, view.bounds.height - input.bottomClearance - 80 - 40)
        let y = selectionDragPoint.y
        let speed: CGFloat = y < top ? -min(600, (top - y) * 6) : y > bottom ? min(600, (y - bottom) * 6) : 0
        guard speed != 0 else { return }
        let minimum = -collection.adjustedContentInset.top
        let maximum = max(minimum, collection.contentSize.height - collection.bounds.height + collection.adjustedContentInset.bottom)
        let next = min(maximum, max(minimum, collection.contentOffset.y + speed * elapsed))
        guard abs(next - collection.contentOffset.y) > 0.1 else { return }
        collection.setContentOffset(CGPoint(x: collection.contentOffset.x, y: next), animated: false)
        updateDragSelection()
    }

    private func finishSelectionDrag() {
        #if DEBUG
            if selectionDrag != nil {
                scrollPerformanceDiagnostics.recordSelectionEvent("finished", flush: true)
            }
        #endif
        selectionScrollLink?.invalidate(); selectionScrollLink = nil
        selectionDrag = nil; selectionScrollTime = 0
    }

    @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            cancelLatestScroll()
            finishPresentation()
            cancelTransitionWarmup()
            guard input?.isActive == true, let focused = focusedItem(at: recognizer.location(in: collection)) else { return }
            focusAssetIndex = representativeIndex(focused)
            pinchCentroid = recognizer.location(in: view)
            gesture = TimelineSemanticZoomGesture()
            collection.setContentOffset(collection.contentOffset, animated: false)
            collection.panGestureRecognizer.isEnabled = false
        case .changed:
            guard gesture != nil else { return }
            gesture?.update(magnification: recognizer.scale)
            if target == nil, let coarser = gesture?.coarser, let next = nextPinchScale(coarser: coarser) {
                prepareTransition(to: next)
            }
            renderProgress(gesture?.progress ?? 0)
        case .ended:
            guard let gesture else { return }
            settle(commit: gesture.commits(magnification: recognizer.scale) && target != nil)
        case .cancelled, .failed:
            cancelTracking()
        default: break
        }
    }

    private func nextPinchScale(coarser: Bool) -> TimelineSemanticScale? {
        scale.adjacent(coarser: coarser, includesDateCards: input?.includesDateCardsInPinch ?? true)
    }

    private func prepareTransition(to nextScale: TimelineSemanticScale) {
        guard let source = projection, let catalog else { return }
        let next = makeProjection(scale: nextScale, focus: focusAssetIndex)
        guard !next.items.isEmpty else { return }
        target = next
        input?.transitionScaleChanged(nextScale)
        targetOffset = offset(for: next, focus: focusAssetIndex, viewportY: pinchCentroid.y, latest: false)
        collection.panGestureRecognizer.isEnabled = false
        handoffImages = [:]
        cancelTransitionChromeWarmup()
        transitionHostingControllerCursor = 0
        transitionChromeKeysInUse = []
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        let surface = UIView(frame: view.bounds)
        surface.isUserInteractionEnabled = false
        surface.clipsToBounds = true
        view.addSubview(surface)
        transitionSurface = surface
        // Headers stay above the media and keep their own opacity while the
        // media alone fades into the installed collection at release.
        let mediaSurface = UIView(frame: surface.bounds)
        mediaSurface.accessibilityIdentifier = "semantic-zoom-media"
        mediaSurface.clipsToBounds = true
        surface.addSubview(mediaSurface)
        transitionMediaSurface = mediaSurface

        // Include a bounded apron around the source, and every tile that can
        // appear in the destination viewport. Target coverage is unconditional:
        // a neighboring period can arrive even without a visible source member.
        let sourceIndexes = TimelineSemanticTransitionPolicy.sourceIndexes(
            items: source.items,
            viewport: collection.bounds,
            focus: CGPoint(x: pinchCentroid.x, y: collection.contentOffset.y + pinchCentroid.y),
            candidateIndexes: layout.intersectingIndices(in: collection.bounds.insetBy(dx: 0, dy: -collection.bounds.height * TimelineSemanticTransitionPolicy.sourceOverscan))
        )
        let sources = sourceIndexes.map { (offset: $0, element: source.items[$0]) }
        let targetArea = CGRect(x: 0, y: targetOffset, width: view.bounds.width, height: view.bounds.height)
            .insetBy(dx: 0, dy: -view.bounds.height * 0.25)
        let targetCandidates = projectionIndexes(next, in: targetArea)
        let destinations = targetCandidates.map { next.items[$0] }.filter { !$0.isHeader }
        var selectedSources: [String: String] = [:]
        var targetRepresentatives: [String: Int] = [:]
        for destination in destinations {
            let selected = sources.filter { $0.element.assetRange.overlaps(destination.assetRange) }.min {
                distance($0.element.frame, offset: collection.contentOffset.y)
                    < distance($1.element.frame, offset: collection.contentOffset.y)
            }
            if let selected {
                selectedSources[destination.id] = selected.element.id
                let representative = representativeIndex(selected.element)
                targetRepresentatives[destination.id] = destination.assetRange.contains(representative)
                    ? representative : destination.assetRange.lowerBound
            } else {
                targetRepresentatives[destination.id] = destination.assetRange.lowerBound
            }
        }

        var represented = Set<String>()
        var snapshotsContainingChrome = Set<String>()
        for (index, item) in sources {
            let representative = representativeIndex(item)
            guard let destination = destinations.first(where: { $0.assetRange.contains(representative) }) else { continue }
            let asset = catalog.assets[representative]
            let start = imageRect(item: item, scale: scale, asset: asset).offsetBy(dx: 0, dy: -collection.contentOffset.y)
            let end = imageRect(item: destination, scale: nextScale, asset: asset).offsetBy(dx: 0, dy: -targetOffset)
            let sourceCell = collection.cellForItem(at: IndexPath(item: index, section: 0)) as? TimelineSemanticCollectionCell
            let image = sourceCell?.coverImageAssetID == asset.id
                ? sourceCell?.coverImage
                : cachedImage(asset: asset, frame: item.frame)
            let snapshot: UIView
            if let image {
                let imageView = UIImageView(image: image)
                imageView.contentMode = .scaleAspectFill
                snapshot = imageView
            } else if !nextScale.isAssets {
                // A captured placeholder would stretch its logo and could not
                // accept a cover that finishes loading before pinch release.
                snapshot = TimelineSemanticTransitionImageView(image: nil)
            } else if let cell = collection.cellForItem(at: IndexPath(item: index, section: 0)),
                      let captured = cell.resizableSnapshotView(
                          from: imageRect(item: item, scale: scale, asset: asset).offsetBy(dx: -item.frame.minX, dy: -item.frame.minY),
                          afterScreenUpdates: false, withCapInsets: .zero
                      )
            {
                snapshot = captured
                if !scale.isAssets {
                    snapshotsContainingChrome.insert(item.id)
                }
            } else {
                continue
            }
            let keepsCover = selectedSources[destination.id] == item.id
                && targetRepresentatives[destination.id] == representative
                && represented.insert(destination.id).inserted
            if let tile = snapshot as? TimelineSemanticTransitionImageView {
                tile.placeholderView.sourceCaption = placeholderCaption(for: item, scale: scale)
                tile.placeholderView.caption = placeholderCaption(for: destination, scale: nextScale)
                tile.placeholderView.progress = 0
            }
            if keepsCover {
                snapshot.accessibilityIdentifier = "semantic-zoom-target:\(destination.id)"
                if let image {
                    handoffImages[destination.id] = image
                }
            }
            addTransition(snapshot, start: start, end: end, incoming: false, disappears: !keepsCover,
                          startRadius: radius(scale), endRadius: radius(nextScale), to: surface)
        }

        for destination in destinations where !represented.contains(destination.id) {
            let representative = targetRepresentatives[destination.id]!
            let asset = catalog.assets[representative]
            let end = imageRect(item: destination, scale: nextScale, asset: asset).offsetBy(dx: 0, dy: -targetOffset)
            let sourceItem = sources.first(where: { $0.element.assetRange.overlaps(destination.assetRange) })?.element
            let start: CGRect
            if let sourceItem {
                start = imageRect(item: sourceItem, scale: scale, asset: asset).offsetBy(dx: 0, dy: -collection.contentOffset.y)
            } else {
                let side = min(end.width, end.height)
                start = CGRect(x: end.midX - side / 2,
                               y: end.midY < view.bounds.midY ? -side : view.bounds.height,
                               width: side, height: side)
            }
            let cached = cachedImage(asset: asset, frame: destination.frame)
            if let cached {
                handoffImages[destination.id] = cached
            }
            let imageView = nextScale.isAssets ? UIImageView(image: cached) : TimelineSemanticTransitionImageView(image: cached)
            imageView.contentMode = .scaleAspectFill
            if let tile = imageView as? TimelineSemanticTransitionImageView {
                tile.placeholderView.sourceCaption = sourceItem.flatMap { placeholderCaption(for: $0, scale: scale) }
                tile.placeholderView.caption = placeholderCaption(for: destination, scale: nextScale)
                tile.placeholderView.progress = 0
            }
            imageView.backgroundColor = nextScale.isAssets ? .tertiarySystemFill : .clear
            imageView.accessibilityIdentifier = "semantic-zoom-target:\(destination.id)"
            if imageView.image == nil {
                loadLocalTransitionImage(into: imageView, destinationID: destination.id, asset: asset,
                                         frame: destination.frame, scale: nextScale, surface: surface)
            }
            addTransition(imageView, start: start, end: end, incoming: true, disappears: false,
                          startRadius: radius(scale), endRadius: radius(nextScale), to: surface)
        }
        representativeAssets.merge(targetRepresentatives, uniquingKeysWith: { _, new in new })
        let assetLayoutOnly = scale.isAssets && nextScale.isAssets
        let sourceFrames = layout.frames
        let sourceHeaders = layout.headerIndices
        let sourceTop = collection.contentOffset.y + layout.pinnedHeaderTopInset
        let sourcePinnedHeader = TimelinePinnedDayHeaderGeometry.activeIndex(
            frames: sourceFrames, headers: sourceHeaders, top: sourceTop
        )
        let preparedTarget = nextScale.isAssets ? completeProjections[nextScale] : nil
        let targetFrames = preparedTarget?.frames ?? next.items.map(\.frame)
        let targetHeaders = preparedTarget?.headers ?? []
        let targetTop = targetOffset + layout.pinnedHeaderTopInset
        let targetPinnedHeader = TimelinePinnedDayHeaderGeometry.activeIndex(
            frames: targetFrames, headers: targetHeaders, top: targetTop
        )
        var carriedHeaderIDs = Set<String>()
        let sourceChromeArea = CGRect(x: 0, y: collection.contentOffset.y,
                                      width: collection.bounds.width, height: collection.bounds.height)
        var sourceChromeIndexes = Set(layout.intersectingIndices(in: sourceChromeArea))
        if let sourcePinnedHeader {
            sourceChromeIndexes.insert(sourcePinnedHeader)
        }
        for sourceIndex in sourceChromeIndexes.sorted() {
            let sourceItem = source.items[sourceIndex]
            guard (sourceItem.frame.intersects(sourceChromeArea) || sourceIndex == sourcePinnedHeader)
                && (sourceItem.isHeader || !scale.isAssets)
                && !snapshotsContainingChrome.contains(sourceItem.id) else { continue }
            let sourceFrame = sourceIndex == sourcePinnedHeader
                ? TimelinePinnedDayHeaderGeometry.frame(at: sourceIndex, frames: sourceFrames, headers: sourceHeaders, top: sourceTop)
                : sourceItem.frame
            let start = sourceFrame.offsetBy(dx: 0, dy: -collection.contentOffset.y)
            let matchingHeaderIndex = assetLayoutOnly && sourceItem.isHeader
                ? targetHeaders.first(where: { next.items[$0].id == sourceItem.id }) : nil
            let matchingHeaderFrame = matchingHeaderIndex.map { index in
                index == targetPinnedHeader
                    ? TimelinePinnedDayHeaderGeometry.frame(at: index, frames: targetFrames,
                                                            headers: targetHeaders, top: targetTop)
                    : next.items[index].frame
            }
            let end = if let matchingHeaderFrame {
                matchingHeaderFrame.offsetBy(dx: 0, dy: -targetOffset)
            } else if assetLayoutOnly, sourceItem.isHeader {
                start
            } else {
                destinations.first(where: { $0.assetRange.overlaps(sourceItem.assetRange) })
                    .map { $0.frame.offsetBy(dx: 0, dy: -targetOffset) } ?? start
            }
            let chrome: UIView
            let sourceAppearance: HeaderAppearance?
            let destinationAppearance: HeaderAppearance?
            if sourceItem.isHeader {
                sourceAppearance = headerAppearance(at: sourceIndex, frames: sourceFrames, headers: sourceHeaders, top: sourceTop)
                destinationAppearance = matchingHeaderIndex.map {
                    headerAppearance(at: $0, frames: targetFrames, headers: targetHeaders, top: targetTop)
                } ?? sourceAppearance
                chrome = transitionHeaderView(for: sourceItem, catalog: catalog, appearance: sourceAppearance!)
                chrome.accessibilityIdentifier = "semantic-zoom-header:\(sourceItem.id)"
            } else {
                guard let plan = transitionChromePlan(for: sourceItem, scale: scale, catalog: catalog) else { continue }
                chrome = transitionChromeView(plan)
                sourceAppearance = nil
                destinationAppearance = nil
            }
            if matchingHeaderIndex != nil {
                carriedHeaderIDs.insert(sourceItem.id)
            }
            addTransition(chrome, start: start, end: end, incoming: false, disappears: matchingHeaderIndex == nil,
                          startRadius: 0, endRadius: 0, to: surface, hosted: !sourceItem.isHeader)
            transitionItems[transitionItems.count - 1].isChrome = true
            transitionItems[transitionItems.count - 1].relayoutsContent = sourceItem.isHeader
            transitionItems[transitionItems.count - 1].startHeaderAppearance = sourceAppearance
            transitionItems[transitionItems.count - 1].endHeaderAppearance = destinationAppearance
        }
        var destinationChromeIndexes = Set(targetCandidates)
        if let targetPinnedHeader {
            destinationChromeIndexes.insert(targetPinnedHeader)
        }
        for destinationIndex in destinationChromeIndexes.sorted() {
            let destination = next.items[destinationIndex]
            guard destination.frame.intersects(targetArea) || destinationIndex == targetPinnedHeader,
                  destination.isHeader || !nextScale.isAssets else { continue }
            if assetLayoutOnly, destination.isHeader, carriedHeaderIDs.contains(destination.id) {
                continue
            }
            let destinationFrame = destinationIndex == targetPinnedHeader
                ? TimelinePinnedDayHeaderGeometry.frame(at: destinationIndex, frames: targetFrames,
                                                        headers: targetHeaders, top: targetTop)
                : destination.frame
            let end = destinationFrame.offsetBy(dx: 0, dy: -targetOffset)
            let chrome: UIView
            let appearance: HeaderAppearance?
            if destination.isHeader {
                appearance = headerAppearance(at: destinationIndex, frames: targetFrames, headers: targetHeaders, top: targetTop)
                chrome = transitionHeaderView(for: destination, catalog: catalog, appearance: appearance!)
                chrome.accessibilityIdentifier = "semantic-zoom-header:\(destination.id)"
            } else {
                guard let plan = transitionChromePlan(for: destination, scale: nextScale, catalog: catalog) else { continue }
                chrome = transitionChromeView(plan)
                appearance = nil
            }
            let start = assetLayoutOnly && destination.isHeader ? end : end.offsetBy(dx: 0, dy: 12)
            addTransition(chrome, start: start, end: end, incoming: true, disappears: false,
                          startRadius: 0, endRadius: 0, to: surface, hosted: !destination.isHeader)
            transitionItems[transitionItems.count - 1].isChrome = true
            transitionItems[transitionItems.count - 1].relayoutsContent = destination.isHeader
            transitionItems[transitionItems.count - 1].startHeaderAppearance = appearance
            transitionItems[transitionItems.count - 1].endHeaderAppearance = appearance
        }
        if nextScale.isAssets {
            for destination in destinations {
                let representative = targetRepresentatives[destination.id]!
                let asset = catalog.assets[representative]
                guard hasAssetOverlay(asset) else { continue }
                let end = imageRect(item: destination, scale: nextScale, asset: asset)
                    .offsetBy(dx: 0, dy: -targetOffset)
                let sourceItem = sources.first { $0.element.assetRange.contains(representative) }?.element
                let start = sourceItem.map {
                    imageRect(item: $0, scale: scale, asset: asset)
                        .offsetBy(dx: 0, dy: -collection.contentOffset.y)
                } ?? end.offsetBy(dx: 0, dy: 12)
                let badge = transitionChromeView(badgeTransitionChromePlan(asset: asset, size: end.size))
                badge.accessibilityIdentifier = "semantic-zoom-overlay:\(asset.id)"
                addTransition(badge, start: start, end: end,
                              incoming: !scale.isAssets || sourceItem == nil, disappears: false,
                              startRadius: 0, endRadius: 0, to: surface)
                transitionItems[transitionItems.count - 1].relayoutsContent = true
            }
        } else if scale.isAssets {
            for (_, sourceItem) in sources {
                let representative = representativeIndex(sourceItem)
                let asset = catalog.assets[representative]
                guard hasAssetOverlay(asset),
                      let destination = destinations.first(where: { $0.assetRange.contains(representative) })
                else { continue }
                let start = imageRect(item: sourceItem, scale: scale, asset: asset)
                    .offsetBy(dx: 0, dy: -collection.contentOffset.y)
                let end = imageRect(item: destination, scale: nextScale, asset: asset)
                    .offsetBy(dx: 0, dy: -targetOffset)
                let badge = transitionChromeView(badgeTransitionChromePlan(asset: asset, size: start.size))
                badge.accessibilityIdentifier = "semantic-zoom-overlay:\(asset.id)"
                addTransition(badge, start: start, end: end, incoming: false, disappears: true,
                              startRadius: 0, endRadius: 0, to: surface)
                transitionItems[transitionItems.count - 1].relayoutsContent = true
            }
        }
        for cell in collection.visibleCells {
            (cell as? TimelineSemanticCollectionCell)?.setPresentationVisible(false)
        }
        if !scale.isAssets {
            for path in collection.indexPathsForVisibleItems {
                configure(path)
            }
        }
    }

    private func cachedImage(asset: TimelineAssetSummary, frame: CGRect) -> UIImage? {
        guard let media = input?.media else { return nil }
        let side = min(2048, max(1, Int((max(frame.width, frame.height) * traitCollection.displayScale).rounded(.up))))
        for pixels in [side, 900] {
            let descriptor = MediaRequestDescriptor(assetID: asset.id, updatedAt: asset.thumbnailRevision,
                                                    derivative: .thumbnail, targetPixels: .init(width: pixels, height: pixels))
            if let request = media.imageRequest(for: descriptor), let image = media.pipeline?.cache.cachedImage(for: request, caches: [.memory])?.image {
                return image
            }
        }
        return nil
    }

    private func loadLocalTransitionImage(into imageView: UIImageView, destinationID: String,
                                          asset: TimelineAssetSummary, frame: CGRect,
                                          scale: TimelineSemanticScale, surface: UIView)
    {
        guard let media = input?.media, let pipeline = media.pipeline else { return }
        let descriptor = thumbnailDescriptor(asset: asset, frame: frame, scale: scale)
        guard let pixels = descriptor.targetPixels,
              media.viewerThumbnailFallbackRequest(for: asset, targetPixels: pixels) != nil,
              let request = media.imageRequest(for: descriptor) else { return }
        // Only an already-managed local file may be decoded for the apron.
        // No server request or decode completion gates the gesture or commit.
        let imageTask = pipeline.imageTask(with: request)
        let task = Task { @MainActor [weak self, weak imageView, weak surface] in
            let response = try? await withTaskCancellationHandler { try await imageTask.response } onCancel: { imageTask.cancel() }
            guard !Task.isCancelled, let self, let surface, transitionSurface === surface,
                  let imageView, let response else { return }
            media.retainTimelineThumbnail(response.container, descriptor: descriptor, cacheType: response.cacheType)
            fillTransitionImage(response.image, into: imageView, destinationID: destinationID, surface: surface)
            if let index = itemIndexes[destinationID],
               let cell = collection.cellForItem(at: IndexPath(item: index, section: 0)) as? TimelineSemanticCollectionCell
            {
                configure(IndexPath(item: index, section: 0), cell: cell)
            }
        }
        localTransitionTasks.append(task)
    }

    private func fillTransitionImage(_ image: UIImage, into imageView: UIImageView,
                                     destinationID: String, surface: UIView)
    {
        guard transitionSurface === surface, imageView.image == nil else { return }
        handoffImages[destinationID] = image
        let duration = imageView is TimelineSemanticTransitionImageView ? RemmichCoverPlaceholder.fadeDuration : 0.12
        UIView.transition(with: imageView, duration: UIAccessibility.isReduceMotionEnabled ? 0 : duration,
                          options: [.transitionCrossDissolve, .allowUserInteraction])
        {
            imageView.image = image
        }
    }

    private func imageRect(item: TimelineSemanticProjection.Item, scale _: TimelineSemanticScale, asset _: TimelineAssetSummary) -> CGRect {
        item.frame
    }

    private func radius(_ scale: TimelineSemanticScale) -> CGFloat {
        scale.isAssets ? 0 : DesignMetrics.defaultCornerRadius
    }

    private func placeholderCaption(for item: TimelineSemanticProjection.Item, scale: TimelineSemanticScale) -> RemmichCoverPlaceholder.Caption? {
        guard !scale.isAssets, let group = catalog?.groups[scale]?[item.nodeIndex] else { return nil }
        return .init(title: group.route.navigationTitle, count: group.assets.count, isFeatured: item.isFeatured)
    }

    private func distance(_ frame: CGRect, offset: CGFloat) -> CGFloat {
        hypot(frame.midX - pinchCentroid.x, frame.midY - offset - pinchCentroid.y)
    }

    private func addTransition(_ snapshot: UIView, start: CGRect, end: CGRect, incoming: Bool, disappears: Bool,
                               startRadius: CGFloat, endRadius: CGFloat, to surface: UIView, hosted: Bool = false)
    {
        if hosted {
            snapshot.layer.setAffineTransform(.identity)
        }
        snapshot.frame = hosted ? end : start
        if hosted {
            snapshot.layer.setAffineTransform(Self.transitionTransform(from: end, to: start))
        }
        snapshot.clipsToBounds = true
        snapshot.layer.cornerRadius = startRadius
        if let header = snapshot as? TimelineSemanticCollectionCell {
            header.setPresentationVisible(!incoming)
        } else {
            snapshot.alpha = incoming ? 0 : 1
        }
        let container = snapshot is TimelineSemanticCollectionCell ? surface : transitionMediaSurface ?? surface
        container.addSubview(snapshot)
        if !hosted {
            snapshot.setNeedsLayout()
            snapshot.layoutIfNeeded()
        }
        transitionItems.append(TransitionItem(view: snapshot, start: start, end: end, incoming: incoming,
                                              disappears: disappears, startRadius: startRadius, endRadius: endRadius,
                                              usesLayerTransform: hosted))
        transitionItems[transitionItems.count - 1].relayoutsContent = snapshot is TimelineSemanticTransitionImageView
    }

    static func transitionTransform(from base: CGRect, to target: CGRect) -> CGAffineTransform {
        CGAffineTransform(a: target.width / max(1, base.width), b: 0,
                          c: 0, d: target.height / max(1, base.height),
                          tx: target.midX - base.midX, ty: target.midY - base.midY)
    }

    private func transitionChromeView(_ plan: TransitionChromePlan) -> UIView {
        if let controller = transitionChromeControllers[plan.key],
           transitionChromeKeysInUse.insert(plan.key).inserted
        {
            controller.view.layer.setAffineTransform(.identity)
            controller.view.frame = CGRect(origin: .zero, size: plan.size)
            controller.view.accessibilityIdentifier = nil
            transitionHostingControllers.append(controller)
            return controller.view
        }

        let controller: UIHostingController<AnyView>
        if transitionHostingControllerPool.indices.contains(transitionHostingControllerCursor) {
            controller = transitionHostingControllerPool[transitionHostingControllerCursor]
            controller.rootView = plan.content
        } else {
            controller = UIHostingController(rootView: plan.content)
            controller.safeAreaRegions = []
            controller.view.backgroundColor = .clear
            transitionHostingControllerPool.append(controller)
        }
        transitionHostingControllerCursor += 1
        controller.safeAreaRegions = []
        controller.view.backgroundColor = .clear
        controller.view.layer.setAffineTransform(.identity)
        controller.view.frame = CGRect(origin: .zero, size: plan.size)
        controller.view.accessibilityIdentifier = nil
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        transitionHostingControllers.append(controller)
        return controller.view
    }

    private func headerAppearance(at index: Int, frames: [CGRect], headers: [Int], top: CGFloat) -> HeaderAppearance {
        .init(
            opacity: TimelinePinnedDayHeaderGeometry.opacity(at: index, frames: frames, headers: headers, top: top),
            backgroundOpacity: TimelinePinnedDayHeaderGeometry.backgroundOpacity(at: index, frames: frames, headers: headers, top: top)
        )
    }

    private func transitionHeaderView(
        for item: TimelineSemanticProjection.Item,
        catalog: TimelineSemanticCatalog,
        appearance: HeaderAppearance
    ) -> TimelineSemanticCollectionCell {
        let cell = TimelineSemanticCollectionCell(frame: CGRect(origin: .zero, size: item.frame.size))
        cell.nodeID = item.id
        cell.setHeaderContent(
            title: dayHeaderTitle(catalog.assets[item.assetRange.lowerBound].timelineLocalDate),
            count: "\(item.assetRange.count.formatted()) items",
            naturalY: item.frame.minY, pinned: false
        )
        cell.setHeaderOpacity(appearance.opacity)
        cell.setHeaderBackgroundOpacity(appearance.backgroundOpacity)
        return cell
    }

    private func dayHeaderTitle(_ date: Date) -> String {
        if input?.media.savedPhotosLibrary != nil, date == .distantPast {
            return "Unknown Save Date"
        }
        return TimelineCaptureDateFormatting.string(from: date, dateStyle: .long, timeStyle: .none)
    }

    private func transitionChromePlan(
        for item: TimelineSemanticProjection.Item,
        scale: TimelineSemanticScale,
        catalog: TimelineSemanticCatalog
    ) -> TransitionChromePlan? {
        if item.isHeader {
            return nil // Transition headers reuse the native steady-state renderer.
        }

        if !scale.isAssets {
            guard let groups = catalog.groups[scale], groups.indices.contains(item.nodeIndex) else { return nil }
            let group = groups[item.nodeIndex]
            let title = group.route.navigationTitle
            let count = group.assets.count
            return makeTransitionChromePlan(
                role: "group",
                identity: "\(scale.rawValue):\(item.id)",
                signature: "\(title)|\(count)|\(item.isFeatured)",
                size: item.frame.size,
                content: PhotosRangeCardChrome(title: title, count: count, isFeatured: item.isFeatured)
            )
        }

        guard catalog.assets.indices.contains(item.assetRange.lowerBound) else { return nil }
        let asset = catalog.assets[item.assetRange.lowerBound]
        guard hasAssetOverlay(asset) else { return nil }
        return badgeTransitionChromePlan(
            asset: asset,
            size: imageRect(item: item, scale: scale, asset: asset).size
        )
    }

    private func hasAssetOverlay(_ asset: TimelineAssetSummary) -> Bool {
        TimelineAssetOverlay.isVisible(for: asset, savedToPhotos: input?.media.exports.saved(asset) ?? false,
                                       isDownloading: input?.media.exports.isDownloading(asset) ?? false)
    }

    private func badgeTransitionChromePlan(asset: TimelineAssetSummary, size: CGSize) -> TransitionChromePlan {
        let saved = input?.media.exports.saved(asset) ?? false
        let downloading = input?.media.exports.isDownloading(asset) ?? false
        return makeTransitionChromePlan(
            role: "badge",
            identity: asset.id,
            signature: "\(asset.isFavorite)|\(asset.livePhotoVideoID != nil)|\(asset.projectionType ?? "")|\(asset.stack?.assetCount ?? 0)|\(asset.mediaKind == .video)|\(asset.durationMilliseconds ?? -1)|\(input?.hiddenLivePhotoID == asset.id)|\(saved)|\(downloading)",
            size: size,
            content: TimelineAssetOverlay(
                asset: asset,
                hiddenLivePhotoBadgeAssetID: input?.hiddenLivePhotoID,
                savedToPhotos: saved,
                isDownloading: downloading
            )
        )
    }

    private func makeTransitionChromePlan(
        role: String,
        identity: String,
        signature: String,
        size: CGSize,
        content: some View
    ) -> TransitionChromePlan {
        let displayScale = traitCollection.displayScale
        let colorScheme: ColorScheme = traitCollection.userInterfaceStyle == .dark ? .dark : .light
        let key = TransitionChromeKey(
            role: role,
            identity: identity,
            signature: signature,
            widthPixels: max(1, Int((size.width * displayScale).rounded())),
            heightPixels: max(1, Int((size.height * displayScale).rounded())),
            interfaceStyle: traitCollection.userInterfaceStyle.rawValue,
            contentSizeCategory: traitCollection.preferredContentSizeCategory.rawValue
        )
        return TransitionChromePlan(
            key: key,
            content: AnyView(content.environment(\.colorScheme, colorScheme)),
            size: size
        )
    }

    private func renderProgress(_ progress: CGFloat) {
        for item in transitionItems {
            if let tile = item.view as? TimelineSemanticTransitionImageView {
                tile.placeholderView.progress = progress
                tile.setNeedsLayout()
            }
            let frame = CGRect(x: mix(item.start.minX, item.end.minX, progress), y: mix(item.start.minY, item.end.minY, progress),
                               width: mix(item.start.width, item.end.width, progress), height: mix(item.start.height, item.end.height, progress))
            if item.usesLayerTransform {
                item.view.layer.setAffineTransform(Self.transitionTransform(from: item.end, to: frame))
            } else {
                let changesSize = item.view.bounds.size != frame.size
                item.view.frame = frame
                if item.relayoutsContent, changesSize || item.view is TimelineSemanticTransitionImageView {
                    item.view.setNeedsLayout()
                    item.view.layoutIfNeeded()
                }
            }
            item.view.layer.cornerRadius = mix(item.startRadius, item.endRadius, progress)
            let opacity: CGFloat = if item.isChrome {
                item.incoming ? progress : item.disappears ? 1 - progress : 1
            } else {
                item.incoming ? min(1, progress * 2) : item.disappears ? max(0, 1 - progress * 1.5) : 1
            }
            if let header = item.view as? TimelineSemanticCollectionCell,
               let start = item.startHeaderAppearance, let end = item.endHeaderAppearance
            {
                header.setPresentationVisible(opacity > 0)
                header.setHeaderOpacity(mix(start.opacity, end.opacity, progress) * opacity)
                header.setHeaderBackgroundOpacity(mix(start.backgroundOpacity, end.backgroundOpacity, progress) * opacity)
            } else {
                item.view.alpha = opacity
            }
        }
    }

    private func mix(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    private func settle(commit: Bool) {
        let progress = gesture?.progress ?? 0
        gesture = nil
        if commit, let target {
            install(target, focusing: focusAssetIndex, viewportY: pinchCentroid.y, latest: false)
            // UICollectionView rounds installed cell geometry to display
            // pixels. Use those actual endpoints before settling the labels.
            for index in transitionItems.indices {
                guard let header = transitionItems[index].view as? TimelineSemanticCollectionCell,
                      let id = header.nodeID, let itemIndex = itemIndexes[id],
                      let native = collection.cellForItem(at: IndexPath(item: itemIndex, section: 0)) else { continue }
                transitionItems[index].end = collection.convert(native.frame, to: view)
                transitionItems[index].endHeaderAppearance = HeaderAppearance(
                    opacity: headerOpacity(at: itemIndex), backgroundOpacity: headerBackgroundOpacity(at: itemIndex)
                )
            }
            input?.scaleChanged(target.scale)
        }
        guard !UIAccessibility.isReduceMotionEnabled, transitionSurface != nil else { finishPresentation(); return }
        let duration = 0.16 + Double(commit ? 1 - progress : progress) * 0.18
        let animator = UIViewPropertyAnimator(duration: duration, dampingRatio: 1) { [weak self] in
            self?.renderProgress(commit ? 1 : 0)
        }
        self.animator = animator
        animator.addCompletion { [weak self] _ in self?.finishPresentation() }
        animator.startAnimation()
    }

    private func cancelTracking() {
        guard gesture != nil else { return }
        settle(commit: false)
    }

    private func finishPresentation() {
        guard !isPresentationCrossfading else { return }
        // Explicit finish invokes completions while the animator is stopped.
        if animator?.state == .active {
            animator?.stopAnimation(true)
        }
        animator = nil
        guard let surface = transitionSurface else {
            completePresentationCleanup()
            return
        }
        collection?.alpha = 1
        for path in collection.indexPathsForVisibleItems {
            guard let projection, projection.items.indices.contains(path.item),
                  let cell = collection.cellForItem(at: path) else { continue }
            (cell as? TimelineSemanticCollectionCell)?.setPresentationVisible(!projection.items[path.item].isHeader)
        }
        if !scale.isAssets {
            // Swap identical logos in one frame. Compositing two translucent
            // copies during the media fade would briefly darken the placeholder.
            for item in transitionItems {
                (item.view as? TimelineSemanticTransitionImageView)?.hidePlaceholderForHandoff()
            }
        }
        guard !UIAccessibility.isReduceMotionEnabled else {
            completePresentationCleanup(surface: surface)
            return
        }
        isPresentationCrossfading = true
        let mediaSurface = transitionMediaSurface
        let fade = UIViewPropertyAnimator(duration: 0.18, curve: .easeOut) {
            mediaSurface?.alpha = 0
        }
        animator = fade
        fade.addCompletion { [weak self, weak surface] _ in
            guard let self, let surface, transitionSurface === surface else { return }
            completePresentationCleanup(surface: surface)
        }
        fade.startAnimation()
    }

    private func completePresentationCleanup(surface: UIView? = nil) {
        if let surface, transitionSurface !== surface {
            return
        }
        if animator?.state == .active {
            animator?.stopAnimation(true)
        }
        animator = nil
        isPresentationCrossfading = false
        localTransitionTasks.forEach { $0.cancel() }
        localTransitionTasks = []
        transitionSurface?.removeFromSuperview()
        transitionSurface = nil
        transitionMediaSurface = nil
        if collection != nil, !scale.isAssets {
            for cell in collection.visibleCells.compactMap({ $0 as? TimelineSemanticCollectionCell }) {
                let isVisible = deferredInput?.isActive ?? input?.isActive ?? false
                cell.coverVisibility?.setVisible(isVisible, deferred: isUpdatingSwiftUI)
            }
        }
        transitionItems = []
        transitionHostingControllers = []
        transitionChromeKeysInUse = []
        target = nil
        input?.transitionScaleChanged(scale)
        collection?.alpha = 1
        collection?.panGestureRecognizer.isEnabled = true
        collection?.visibleCells.forEach { ($0 as? TimelineSemanticCollectionCell)?.setPresentationVisible(true) }
        handoffImages = [:]
        if let deferred = deferredInput {
            deferredInput = nil
            update(deferred)
        }
        publishViewport()
    }

    @objc private func interrupted() {
        finishSelectionDrag()
        #if DEBUG
            scrollPerformanceDiagnostics.stop()
        #endif
        cancelLatestScroll()
        collection?.setContentOffset(collection.contentOffset, animated: false)
        gesture = nil
        cancelTransitionWarmup()
        windowExpansionTask?.cancel()
        windowExpansionTask = nil
        completePresentationCleanup()
    }

    func stop() {
        cancelSelectionPresence()
        sceneGeometryTask?.cancel(); sceneGeometryTask = nil
        preparedSceneGeometry = nil; pendingSceneInput = nil; sceneGeometryKey = nil
        stopStartupPhotoDisplayCheck()
        if let runtime = input?.runtime {
            runtime.browsingAnchor = currentBrowsingAnchor() ?? preGroupingAnchor ?? runtime.browsingAnchor
        }
        interrupted()
        windowExpansionTask?.cancel()
        windowExpansionTask = nil
        loadOlderTask?.cancel()
        loadOlderTask = nil
        viewportTask?.cancel()
        viewportTask = nil
        cancelTransitionChromeWarmup(resetCache: true)
        transitionPrefetcher?.stopPrefetching()
        transitionPrefetcher = nil
        warmedRequests = [:]
        warmPipeline = nil
        transitionHostingControllers = []
        transitionHostingControllerPool = []
        transitionHostingControllerCursor = 0
        deferredInput = nil
        input = nil
        preGroupingAnchor = nil
        pendingRootReturn = nil
        completeProjections.removeAll()
        collection?.visibleCells.forEach { ($0 as? TimelineSemanticCollectionCell)?.clearContent() }
    }

    func captureRootReturnOrigin() {
        if let anchor = currentBrowsingAnchor() {
            preGroupingAnchor = anchor
        }
    }

    private func currentBrowsingAnchor() -> TimelineRootReturnAnchor? {
        guard projection?.scale.isAssets == true,
              let item = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY)), let catalog else { return nil }
        // update() may already hold the destination scale. Measure the
        // bookmark's edge against the still-installed asset projection.
        let atLatest = projection.map { $0.nodeRange.upperBound == catalog.count(at: $0.scale) } == true
            && layout.height - collection.contentOffset.y - collection.bounds.height + collection.contentInset.bottom < 24
        return TimelineRootReturnAnchor(
            assetID: catalog.assets[representativeIndex(item)].id,
            viewportFraction: (item.frame.midY - collection.contentOffset.y) / max(1, collection.bounds.height),
            atLatest: atLatest, atTop: collection.contentOffset.y <= -collection.contentInset.top + 1
        )
    }

    func prepareRootReturn(assetID: String?) {
        finishPresentation()
        if let assetID, catalog?.assetIndexes[assetID] != nil {
            pendingRootReturn = .init(assetID: assetID, viewportFraction: 0.5, atLatest: false, atTop: false)
        } else if let anchor = preGroupingAnchor, catalog?.assetIndexes[anchor.assetID] != nil {
            pendingRootReturn = anchor
        } else {
            pendingRootReturn = nil
        }
    }

    func changeScale(coarser: Bool) {
        guard gesture == nil, let next = nextPinchScale(coarser: coarser),
              let focused = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY)) else { return }
        finishPresentation()
        focusAssetIndex = representativeIndex(focused)
        pinchCentroid = CGPoint(x: collection.bounds.width / 2, y: focused.frame.midY - collection.contentOffset.y)
        prepareTransition(to: next)
        settle(commit: true)
        if UIAccessibility.isVoiceOverRunning {
            let index = projection?.items.firstIndex { !$0.isHeader && $0.assetRange.contains(focusAssetIndex) }
            let cell = index.flatMap { collection.cellForItem(at: IndexPath(item: $0, section: 0)) }
            UIAccessibility.post(notification: .layoutChanged, argument: cell ?? collection)
        }
    }

    @objc private func coarsen() -> Bool {
        changeScale(coarser: true); return true
    }

    @objc private func refine() -> Bool {
        changeScale(coarser: false); return true
    }

    @objc private func refreshRequested() {
        guard let input else { return }
        Task { [weak self] in
            await input.refresh()
            self?.collection.refreshControl?.endRefreshing()
        }
    }

    func scrollViewWillBeginDragging(_: UIScrollView) {
        scrollLandingY = nil
        scrollSampleTimestamp = nil
        scrollVelocity = 0
        cancelLatestScroll()
        guard input?.isActive == true, gesture == nil, animator == nil else { return }
        #if DEBUG
            scrollPerformanceDiagnostics.start(scrollView: collection) { [weak self] in
                guard let self else { return false }
                return input?.isActive == true && scale.isAssets && gesture == nil && animator == nil
            }
        #endif
        publishScrollGestureBoundary()
        cancelTransitionWarmup()
        olderExpansionRearmOffset = nil
        newerExpansionRearmOffset = nil
    }

    func scrollViewWillEndDragging(_: UIScrollView, withVelocity _: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        scrollLandingY = targetContentOffset.pointee.y
        // Publish the OS-predicted landing region before deceleration begins.
        viewportTask?.cancel()
        viewportTask = nil
        publishViewport()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        #if DEBUG
            let workStartedAt = CACurrentMediaTime()
            defer { scrollPerformanceDiagnostics.recordWork("ScrollCallback", seconds: CACurrentMediaTime() - workStartedAt) }
        #endif
        guard !isInstalling, gesture == nil, animator == nil, input?.isActive == true else { return }
        let now = CACurrentMediaTime()
        if let previous = scrollSampleTimestamp, now > previous {
            scrollVelocity = (scrollView.contentOffset.y - lastOffset) / (now - previous)
        }
        scrollSampleTimestamp = now
        updateVisibleHeaderAppearances()
        let gap = bottomGap(for: scrollView)
        input?.scrolled(scrollView.contentOffset.y - lastOffset, gap, scrollView.isDragging || scrollView.isDecelerating)
        lastOffset = scrollView.contentOffset.y
        scheduleViewportPublication()
        scheduleWindowExpansion()
    }

    private func bottomGap(for scrollView: UIScrollView) -> CGFloat {
        isAtLatest ? 0 : max(25, layout.height - scrollView.contentOffset.y - scrollView.bounds.height + scrollView.contentInset.bottom)
    }

    private func publishScrollGestureBoundary() {
        guard let collection, input?.isActive == true else { return }
        input?.scrolled(0, bottomGap(for: collection), false)
    }

    private func headerOpacity(at index: Int) -> CGFloat {
        TimelinePinnedDayHeaderGeometry.opacity(
            at: index,
            frames: layout.frames,
            headers: layout.headerIndices,
            top: collection.contentOffset.y + layout.pinnedHeaderTopInset
        )
    }

    private func headerBackgroundOpacity(at index: Int) -> CGFloat {
        TimelinePinnedDayHeaderGeometry.backgroundOpacity(
            at: index,
            frames: layout.frames,
            headers: layout.headerIndices,
            top: collection.contentOffset.y + layout.pinnedHeaderTopInset
        )
    }

    private func updateVisibleHeaderAppearances() {
        guard scale.isAssets, let projection else { return }
        for path in collection.indexPathsForVisibleItems
            where projection.items.indices.contains(path.item) && projection.items[path.item].isHeader
        {
            guard let cell = collection.cellForItem(at: path) as? TimelineSemanticCollectionCell else { continue }
            cell.setHeaderOpacity(headerOpacity(at: path.item))
            cell.setHeaderBackgroundOpacity(headerBackgroundOpacity(at: path.item))
        }
    }

    func scrollViewDidEndDecelerating(_: UIScrollView) {
        scrollLandingY = nil
        scrollVelocity = 0
        #if DEBUG
            scrollPerformanceDiagnostics.stop()
        #endif
        applyOpeningHistoryAfterScroll()
        publishScrollGestureBoundary()
        viewportTask?.cancel()
        viewportTask = nil
        publishViewport()
        loadOlderIfNeeded()
    }

    func scrollViewDidEndDragging(_: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            scrollLandingY = nil
            scrollVelocity = 0
            #if DEBUG
                scrollPerformanceDiagnostics.stop()
            #endif
            applyOpeningHistoryAfterScroll()
            publishScrollGestureBoundary()
            viewportTask?.cancel()
            viewportTask = nil
            publishViewport(); loadOlderIfNeeded()
        }
    }

    private func applyOpeningHistoryAfterScroll() {
        if preparedSceneGeometry != nil, let pendingSceneInput, input?.isActive == true {
            update(pendingSceneInput)
        }
        guard gesture == nil, animator == nil, input?.isOpeningWindow == true,
              let deferredInput, !deferredInput.isOpeningWindow else { return }
        update(deferredInput)
    }

    private func loadOlderIfNeeded() {
        guard loadOlderTask == nil, gesture == nil, animator == nil,
              projection?.nodeRange.lowerBound == 0,
              collection.contentOffset.y < collection.bounds.height,
              let input, input.isActive else { return }
        loadOlderTask = Task { [weak self] in
            await input.loadOlder()
            self?.loadOlderTask = nil
        }
    }

    private func publishViewport() {
        #if DEBUG
            let workStartedAt = CACurrentMediaTime()
            defer { scrollPerformanceDiagnostics.recordWork("ViewportPublish", seconds: CACurrentMediaTime() - workStartedAt) }
        #endif
        guard let input, input.isActive, let catalog, let projection, collection != nil,
              gesture == nil, animator == nil, transitionSurface == nil, !isInstalling else { return }
        refreshSelectionPresence()
        let visibleItems = collection.indexPathsForVisibleItems.compactMap { path -> TimelineSemanticProjection.Item? in
            guard projection.items.indices.contains(path.item) else { return nil }
            let item = projection.items[path.item]
            return item.isHeader ? nil : item
        }
        let indexes = visibleItems.map(representativeIndex)
        let assets = indexes.map { catalog.assets[$0] }
        let ids = Set(assets.map(\.id))
        if !collection.isDragging, !collection.isDecelerating,
           let item = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY))
        {
            input.focusChanged(catalog.assets[representativeIndex(item)])
        }
        let side = scale.isAssets
            ? visibleItems.map { max($0.frame.width, $0.frame.height) }.max().map { min(2048, max(1, Int(($0 * traitCollection.displayScale).rounded(.up)))) } ?? 1
            : 900
        let target = MediaPixelSize(width: side, height: side)
        if !collection.isDragging, !collection.isDecelerating {
            scheduleTransitionWarmup()
        }
        var prefetch: [TimelineAssetSummary] = []
        if scale.isAssets {
            let regions = TimelineThumbnailPreheatGeometry.regions(viewport: collection.bounds, velocity: scrollVelocity,
                                                                   landingY: scrollLandingY, contentHeight: layout.height)
            let candidates = (layout.intersectingIndices(in: regions.nearby) + layout.intersectingIndices(in: regions.landing)).filter {
                !projection.items[$0].isHeader && !ids.contains(projection.items[$0].id)
            }
            let ordered = TimelineThumbnailPreheatGeometry.orderedIndices(candidates, frames: layout.frames,
                                                                          viewport: collection.bounds, velocity: scrollVelocity, landing: regions.landing)
            prefetch = ordered.map { catalog.assets[representativeIndex(projection.items[$0])] }
            #if DEBUG
                scrollPerformanceDiagnostics.recordPreheat(prefetchCount: prefetch.count,
                                                           lookaheadScreens: Double((regions.landing.midY - collection.bounds.midY) / max(1, collection.bounds.height)))
            #endif
        }
        let prefetchIDs = prefetch.map(\.id)
        guard ids != lastVisibleIDs || target != lastPublishedTarget || scale != lastPublishedScale || prefetchIDs != lastPrefetchIDs else { return }
        lastVisibleIDs = ids
        lastPrefetchIDs = prefetchIDs
        lastPublishedTarget = target
        lastPublishedScale = scale
        input.runtime.thumbnailPreheatPlan = scale.isAssets
            ? .init(newestAssets: [], viewportAssets: assets, prefetchAssets: prefetch)
            : nil
        input.visibleAssetsChanged(assets, target, scale)
    }

    private func cancelSelectionPresence() {
        selectionPresenceTask?.cancel(); selectionPresenceTask = nil
        selectionPresenceIDs = []; selectionPresenceOwner = nil
    }

    private func selectionVisibleAssets() -> [(TimelineSemanticCollectionCell, TimelineAssetSummary)] {
        guard let catalog, let projection else { return [] }
        return collection.indexPathsForVisibleItems.compactMap { path in
            guard projection.items.indices.contains(path.item), !projection.items[path.item].isHeader,
                  let cell = collection.cellForItem(at: path) as? TimelineSemanticCollectionCell else { return nil }
            return (cell, catalog.assets[representativeIndex(projection.items[path.item])])
        }
    }

    private func refreshSelectionPresence() {
        guard let input, input.isActive, input.assetSelectionActive, scale.isAssets, collection != nil else {
            cancelSelectionPresence(); return
        }
        let visible = selectionVisibleAssets()
        for (cell, asset) in visible {
            cell.setPresence(input.media.selectionPresence(for: asset))
        }
        let assets = visible.map(\.1), ids = Set(assets.map(\.id)), owner = input.media.management.generation
        guard ids != selectionPresenceIDs || owner != selectionPresenceOwner else { return }
        selectionPresenceIDs = ids; selectionPresenceOwner = owner
        selectionPresenceTask?.cancel()
        let media = input.media
        selectionPresenceTask = Task { @MainActor [weak self] in
            await media.prepareSelectionPresence(assets)
            guard !Task.isCancelled, let self, let current = self.input, current.isActive,
                  current.assetSelectionActive, current.media === media, media.management.generation == owner else { return }
            for (cell, asset) in selectionVisibleAssets() {
                cell.setPresence(media.selectionPresence(for: asset))
            }
        }
    }

    private func scheduleTransitionWarmup() {
        guard transitionWarmTask == nil else { return }
        transitionWarmTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(350))
            } catch {
                return
            }
            guard let self else { return }
            transitionWarmTask = nil
            guard !Task.isCancelled, gesture == nil, animator == nil, transitionSurface == nil,
                  !collection.isDragging, !collection.isDecelerating, input?.isActive == true else { return }
            let interval = Self.signposter.beginInterval("TransitionWarmup", id: Self.signposter.makeSignpostID())
            warmTransitionNeighborhood()
            Self.signposter.endInterval("TransitionWarmup", interval)
        }
    }

    private func cancelTransitionWarmup() {
        transitionWarmTask?.cancel()
        transitionWarmTask = nil
    }

    private func warmTransitionNeighborhood() {
        guard let input, let catalog, let projection, let pipeline = input.media.pipeline,
              let focused = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY)) else { return }
        if warmPipeline !== pipeline {
            transitionPrefetcher?.stopPrefetching()
            transitionPrefetcher = ImagePrefetcher(pipeline: pipeline, destination: .memoryCache, maxConcurrentRequestCount: 2)
            warmPipeline = pipeline
            warmedRequests = [:]
        }
        var descriptors: [MediaRequestDescriptor] = []
        var chromePlans = layout.intersectingIndices(in: collection.bounds).map { projection.items[$0] }.compactMap {
            transitionChromePlan(for: $0, scale: scale, catalog: catalog)
        }
        let adjacentDirections = scale.isAssets ? [true, false] : [false, true]
        for coarser in adjacentDirections {
            // 推测性预热不得在主线程创建整库布局；实际切换仍按需构建目标层级。
            guard let nextScale = nextPinchScale(coarser: coarser), completeProjections[nextScale] != nil else { continue }
            let focus = representativeIndex(focused)
            let next = makeProjection(scale: nextScale, focus: focus)
            let y = offset(for: next, focus: focus, viewportY: focused.frame.midY - collection.contentOffset.y, latest: false)
            let rect = CGRect(origin: CGPoint(x: 0, y: y), size: collection.bounds.size)
            let area = rect.insetBy(dx: 0, dy: -rect.height * 0.25)
            let candidateIndexes = projectionIndexes(next, in: area)
            chromePlans += candidateIndexes.map { next.items[$0] }.compactMap {
                transitionChromePlan(for: $0, scale: nextScale, catalog: catalog)
            }
            let warmIndexes = TimelineSemanticTransitionPolicy.warmIndexes(
                items: next.items,
                area: area,
                focus: CGPoint(x: area.midX, y: rect.midY), candidateIndexes: candidateIndexes
            )
            descriptors += warmIndexes.map { index in
                let item = next.items[index]
                let asset = catalog.assets[item.assetRange.contains(focus) ? focus : item.assetRange.lowerBound]
                return thumbnailDescriptor(asset: asset, frame: item.frame, scale: nextScale)
            }
        }
        let sourceArea = collection.bounds.insetBy(dx: 0, dy: -collection.bounds.height)
        descriptors += layout.intersectingIndices(in: sourceArea).map { projection.items[$0] }.filter { !$0.isHeader }
            .sorted { abs($0.frame.midY - collection.bounds.midY) < abs($1.frame.midY - collection.bounds.midY) }
            .prefix(24).map { item -> MediaRequestDescriptor in
                let asset = catalog.assets[representativeIndex(item)]
                return thumbnailDescriptor(asset: asset, frame: item.frame, scale: scale)
            }
        var seenDescriptors = Set<MediaRequestDescriptor>()
        let orderedDescriptors = descriptors.filter { seenDescriptors.insert($0).inserted }
        let desired = Set(orderedDescriptors)
        let removed = warmedRequests.filter { !desired.contains($0.key) }.map(\.value)
        transitionPrefetcher?.stopPrefetching(with: removed)
        warmedRequests = warmedRequests.filter { desired.contains($0.key) }
        let additions = orderedDescriptors.compactMap { descriptor -> (MediaRequestDescriptor, ImageRequest)? in
            guard warmedRequests[descriptor] == nil else { return nil }
            return input.media.imageRequest(for: descriptor, priority: .low, isSpeculative: true).map { (descriptor, $0) }
        }
        for (descriptor, request) in additions {
            warmedRequests[descriptor] = request
        }
        transitionPrefetcher?.startPrefetching(with: additions.map(\.1))
        scheduleTransitionChromeWarmup(plans: chromePlans)
    }

    private func scheduleTransitionChromeWarmup(plans: [TransitionChromePlan]) {
        var seen = Set<TransitionChromeKey>()
        let desiredPlans = plans.filter { seen.insert($0.key).inserted }
        let boundedPlans = Array(desiredPlans.prefix(TimelineSemanticTransitionPolicy.warmLimit))
        let desiredKeys = Set(boundedPlans.map(\.key))
        transitionChromeControllers = transitionChromeControllers.filter { desiredKeys.contains($0.key) }

        cancelTransitionChromeWarmup()
        let missingPlans = boundedPlans.filter { transitionChromeControllers[$0.key] == nil }
        guard !missingPlans.isEmpty, gesture == nil, transitionSurface == nil else { return }

        transitionChromeWarmGeneration &+= 1
        let generation = transitionChromeWarmGeneration
        transitionChromeWarmTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for plan in missingPlans {
                guard !Task.isCancelled, gesture == nil, transitionSurface == nil else { break }
                let controller = UIHostingController(rootView: plan.content)
                controller.safeAreaRegions = []
                controller.view.backgroundColor = .clear
                controller.view.frame = CGRect(origin: .zero, size: plan.size)
                controller.view.setNeedsLayout()
                controller.view.layoutIfNeeded()
                transitionChromeControllers[plan.key] = controller
                try? await Task.sleep(for: .milliseconds(4))
            }
            if transitionChromeWarmGeneration == generation {
                transitionChromeWarmTask = nil
            }
        }
    }

    private func cancelTransitionChromeWarmup(resetCache: Bool = false) {
        transitionChromeWarmGeneration &+= 1
        transitionChromeWarmTask?.cancel()
        transitionChromeWarmTask = nil
        if resetCache {
            transitionChromeControllers = [:]
            transitionChromeKeysInUse = []
        }
    }

    @objc private func receivedMemoryWarning() {
        interrupted()
        completeProjections.removeAll()
        cancelTransitionChromeWarmup(resetCache: true)
        transitionHostingControllers = []
        transitionHostingControllerPool = []
        transitionHostingControllerCursor = 0
    }

    private func thumbnailDescriptor(asset: TimelineAssetSummary, frame: CGRect, scale: TimelineSemanticScale) -> MediaRequestDescriptor {
        let side = scale.isAssets ? min(2048, max(1, Int((max(frame.width, frame.height) * traitCollection.displayScale).rounded(.up)))) : 900
        return MediaRequestDescriptor(assetID: asset.id, updatedAt: asset.thumbnailRevision, derivative: .thumbnail,
                                      targetPixels: .init(width: side, height: side))
    }

    private func scheduleViewportPublication() {
        guard viewportTask == nil else { return }
        viewportTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            viewportTask = nil
            publishViewport()
        }
    }

    private func scheduleWindowExpansion() {
        guard !scale.isAssets, windowExpansionTask == nil else { return }
        windowExpansionTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            windowExpansionTask = nil
            guard gesture == nil, animator == nil, input?.isActive == true else { return }
            expandWindowIfNeeded()
        }
    }

    private func expandWindowIfNeeded() {
        guard !isExpanding, let projection, let catalog, let bounds = materializedAssetBounds else { return }
        let firstY = bounds.minY, lastY = bounds.maxY
        let viewport = collection.bounds
        let older = viewport.minY - firstY < viewport.height
        let newer = lastY - viewport.maxY < viewport.height
        // Native indicator dragging can jump beyond the materialized window.
        // Rebuild around the destination using metadata, preserving that offset.
        if !layout.intersectingIndices(in: viewport).contains(where: { !projection.items[$0].isHeader }) {
            let maximum = max(0, layout.height - viewport.height + collection.contentInset.bottom)
            guard viewport.minY >= -collection.contentInset.top, viewport.minY <= maximum else { return }
            _ = completeProjection(at: scale)
            guard let focus = completeProjections[scale]?.nearest(to: viewport.midY) else { return }
            isExpanding = true
            let asset = representativeIndex(focus)
            install(makeProjection(scale: scale, focus: asset), focusing: asset,
                    viewportY: focus.frame.midY - collection.contentOffset.y, latest: false)
            olderExpansionRearmOffset = nil
            newerExpansionRearmOffset = nil
            isExpanding = false
            return
        }
        let expandOlder = older && projection.nodeRange.lowerBound > 0
            && olderExpansionRearmOffset.map { collection.contentOffset.y <= $0 } != false
        let expandNewer = newer && projection.nodeRange.upperBound < catalog.count(at: scale)
            && newerExpansionRearmOffset.map { collection.contentOffset.y >= $0 } != false
        guard expandOlder || expandNewer,
              let focus = focusedItem(at: CGPoint(x: collection.bounds.midX, y: collection.bounds.midY)) else { return }
        var lower = expandOlder ? max(0, projection.nodeRange.lowerBound - (scale.isAssets ? 180 : 26)) : projection.nodeRange.lowerBound
        var upper = expandNewer ? min(catalog.count(at: scale), projection.nodeRange.upperBound + (scale.isAssets ? 180 : 26)) : projection.nodeRange.upperBound
        guard lower != projection.nodeRange.lowerBound || upper != projection.nodeRange.upperBound else { return }
        let limit = scale.isAssets ? 1080 : 156
        if upper - lower > limit {
            if expandOlder {
                upper = lower + limit
            } else {
                lower = upper - limit
            }
        }
        isExpanding = true
        let representative = representativeIndex(focus)
        let viewportY = focus.frame.midY - collection.contentOffset.y
        let next = makeProjection(scale: scale, focus: representative, range: lower ..< upper)
        install(next, focusing: representative, viewportY: viewportY, latest: false)
        let rearmDistance = collection.bounds.height * 0.5
        if expandOlder {
            olderExpansionRearmOffset = collection.contentOffset.y - rearmDistance
        }
        if expandNewer {
            newerExpansionRearmOffset = collection.contentOffset.y + rearmDistance
        }
        isExpanding = false
    }

    func openingSource(for asset: TimelineAssetSummary) -> (target: AssetViewerDismissalTarget, image: UIImage?)? {
        guard gesture == nil, animator == nil, scale.isAssets, let projection,
              let index = itemIndexes[asset.id], projection.items.indices.contains(index), !projection.items[index].isHeader,
              let target = dismissalTarget(assetID: asset.id, aspectRatio: asset.aspectRatio),
              let cell = collection.cellForItem(at: IndexPath(item: index, section: 0)) as? TimelineSemanticCollectionCell,
              cell.nodeID == asset.id, cell.coverAssetID == asset.id, !cell.isHidden
        else { return nil }
        // Retain the displayed pixels before presentation changes timeline ownership.
        // A valid frame is useful even when its thumbnail has not finished loading.
        let image = cell.coverImageAssetID == asset.id ? cell.coverImage : nil
        return (target, image ?? cachedImage(asset: asset, frame: projection.items[index].frame))
    }

    func dismissalTarget(assetID: String, aspectRatio _: Double) -> AssetViewerDismissalTarget? {
        guard scale.isAssets, let projection, let index = itemIndexes[assetID],
              projection.items.indices.contains(index), !projection.items[index].isHeader else { return nil }
        let item = projection.items[index]
        guard item.frame.intersects(collection.bounds) else { return nil }
        let frame = collection.convert(item.frame, to: nil)
        return AssetViewerDismissalTarget(imageFrame: frame, cornerRadius: radius(scale), fillsFrame: true)
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if recognizer === rangeSelectionPan {
            // 起点来自touch-down，不能用首次合并move事件的位置或速度反推。
            selectionDragStartPoint = touch.location(in: view)
            #if DEBUG
                scrollPerformanceDiagnostics.recordSelectionEvent("touch")
            #endif
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        if recognizer === rangeSelectionPan {
            guard input?.isActive == true, input?.assetSelectionActive == true, scale.isAssets,
                  gesture == nil, animator == nil else { return false }
            let position = rangeSelectionPan.location(in: view)
            let delta = CGPoint(x: position.x - selectionDragStartPoint.x, y: position.y - selectionDragStartPoint.y)
            let accepted = abs(delta.x) > max(4, abs(delta.y) * 1.15)
                && selectionAssetIndex(at: selectionDragStartPoint) != nil
            #if DEBUG
                scrollPerformanceDiagnostics.recordSelectionEvent(accepted ? "horizontalAccepted" : "verticalRejected", flush: true)
            #endif
            return accepted
        }
        guard selectionDrag == nil else { return false }
        let active = input?.isActive == true
        let hasFocus = focusedItem(at: recognizer.location(in: collection)) != nil
        return active && hasFocus
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        if recognizer === rangeSelectionPan || other === rangeSelectionPan {
            return false
        }
        // UIKit/SwiftUI ancestor recognizers must not veto the two-finger path.
        // Our one-finger pan is explicitly suspended once the pinch begins.
        return true
    }
}
