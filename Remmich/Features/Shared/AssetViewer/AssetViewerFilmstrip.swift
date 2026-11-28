import SwiftUI
import UIKit

/// The full sequence stays available, but UIKit materializes only the visible fixed-size cells.
struct AssetViewerFilmstrip: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale

    let assets: [TimelineAssetSummary]
    let selectedAssetID: String
    let selectedIndex: Int?
    let media: MediaLibraryController
    let select: (String) -> Void

    init(assets: [TimelineAssetSummary], selectedAssetID: String, selectedIndex: Int? = nil,
         media: MediaLibraryController, select: @escaping (String) -> Void)
    {
        self.assets = assets; self.selectedAssetID = selectedAssetID; self.selectedIndex = selectedIndex
        self.media = media; self.select = select
    }

    var body: some View {
        AssetViewerFilmstripSurface(input: .init(assets: assets, selectedAssetID: selectedAssetID,
                                                 selectedIndex: selectedIndex, media: media, displayScale: displayScale,
                                                 colorScheme: colorScheme, locale: locale, select: select))
            .frame(height: AssetViewerFilmstripLayout.height)
    }
}

@MainActor
struct AssetViewerFilmstripInput {
    let assets: [TimelineAssetSummary]
    let selectedAssetID: String
    let selectedIndex: Int?
    let media: MediaLibraryController
    let displayScale: CGFloat
    let colorScheme: ColorScheme
    let locale: Locale
    let select: (String) -> Void
}

private struct AssetViewerFilmstripSurface: UIViewRepresentable {
    let input: AssetViewerFilmstripInput

    func makeUIView(context _: Context) -> AssetViewerFilmstripCollectionView {
        AssetViewerFilmstripCollectionView()
    }

    func updateUIView(_ view: AssetViewerFilmstripCollectionView, context _: Context) {
        view.update(input)
    }

    static func dismantleUIView(_ view: AssetViewerFilmstripCollectionView, coordinator _: ()) {
        view.stop()
    }
}

/// No flow-layout prefix walk is needed to locate an item thousands of positions into the row.
@MainActor
final class AssetViewerFilmstripLayout: UICollectionViewLayout {
    static let itemWidth: CGFloat = 40
    static let itemHeight: CGFloat = 44
    static let spacing: CGFloat = 4
    static let sideInset: CGFloat = 16
    static let height: CGFloat = 52
    static let stride = itemWidth + spacing

    var itemCount = 0

    private var viewportWidth: CGFloat {
        max(0, collectionView?.bounds.width ?? 0)
    }

    private var rowWidth: CGFloat {
        guard itemCount > 0 else { return 0 }
        return CGFloat(itemCount) * Self.stride - Self.spacing
    }

    private var leadingInset: CGFloat {
        max(Self.sideInset, (viewportWidth - rowWidth) / 2)
    }

    override var collectionViewContentSize: CGSize {
        .init(width: max(viewportWidth, rowWidth + 2 * Self.sideInset), height: Self.height)
    }

    func centeredOffset(for index: Int) -> CGFloat {
        let center = leadingInset + CGFloat(index) * Self.stride + Self.itemWidth / 2
        return min(max(0, center - viewportWidth / 2), max(0, collectionViewContentSize.width - viewportWidth))
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section == 0, (0 ..< itemCount).contains(indexPath.item) else { return nil }
        let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attributes.frame = .init(x: leadingInset + CGFloat(indexPath.item) * Self.stride,
                                 y: (Self.height - Self.itemHeight) / 2,
                                 width: Self.itemWidth, height: Self.itemHeight)
        return attributes
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard itemCount > 0, rect.minX.isFinite, rect.maxX.isFinite else { return [] }
        let lower = max(0, min(collectionViewContentSize.width, rect.minX))
        let upper = max(0, min(collectionViewContentSize.width, rect.maxX))
        let first = max(0, min(itemCount - 1, Int(floor((lower - leadingInset) / Self.stride)) - 1))
        let last = max(0, min(itemCount - 1, Int(ceil((upper - leadingInset) / Self.stride)) + 1))
        guard first <= last else { return [] }
        return (first ... last).compactMap {
            guard let value = layoutAttributesForItem(at: .init(item: $0, section: 0)), value.frame.intersects(rect) else { return nil }
            return value
        }
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        collectionView?.bounds.size != newBounds.size
    }
}

@MainActor
final class AssetViewerFilmstripCollectionView: UICollectionView, UICollectionViewDataSource, UICollectionViewDelegate {
    private let fixedLayout: AssetViewerFilmstripLayout
    private var input: AssetViewerFilmstripInput?
    private var resolvedSelectedIndex: Int?
    private var resolvedSelectionID: String?
    private var resolvedSelectionCount = -1
    private var lastPosition: Position?
    private var animateNextPosition = false
    private var hasPositionedSelection = false
    private(set) var materializedCellCount = 0
    private(set) var cellConfigurationCount = 0

    private struct Position: Equatable {
        let id: String
        let index: Int?
        let count: Int
        let width: CGFloat
    }

    init() {
        fixedLayout = AssetViewerFilmstripLayout()
        super.init(frame: .zero, collectionViewLayout: fixedLayout)
        backgroundColor = .clear
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceHorizontal = false
        scrollsToTop = false
        isPrefetchingEnabled = false
        accessibilityIdentifier = "asset-viewer-filmstrip"
        register(AssetViewerFilmstripCell.self, forCellWithReuseIdentifier: "filmstrip")
        dataSource = self
        delegate = self
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(_ next: AssetViewerFilmstripInput) {
        let previous = input
        input = next // Array assignment shares its existing COW storage; do not map/sort the sequence.
        resolvedSelectedIndex = selectionIndex(in: next)
        let selectionChanged = previous?.selectedAssetID != next.selectedAssetID
            || lastPosition?.index != resolvedSelectedIndex
        animateNextPosition = hasPositionedSelection && selectionChanged
        if fixedLayout.itemCount != next.assets.count {
            fixedLayout.itemCount = next.assets.count
            fixedLayout.invalidateLayout()
            reloadData()
        } else {
            // Same-count replacements can change an ID or revision. Check only the currently visible cells.
            for path in indexPathsForVisibleItems {
                if let cell = cellForItem(at: path) as? AssetViewerFilmstripCell {
                    configure(cell, at: path)
                }
            }
        }
        setNeedsLayout()
    }

    private func selectionIndex(in next: AssetViewerFilmstripInput) -> Int? {
        if let index = next.selectedIndex, next.assets.indices.contains(index), next.assets[index].id == next.selectedAssetID {
            resolvedSelectionID = next.selectedAssetID; resolvedSelectionCount = next.assets.count
            return index
        }
        // Compatibility for callers without an index. The production viewer supplies one;
        // unchanged updates and layout frames never scan the array.
        if resolvedSelectionID == next.selectedAssetID, resolvedSelectionCount == next.assets.count, let index = resolvedSelectedIndex, next.assets.indices.contains(index), next.assets[index].id == next.selectedAssetID {
            return index
        }
        resolvedSelectionID = next.selectedAssetID; resolvedSelectionCount = next.assets.count
        return next.assets.firstIndex { $0.id == next.selectedAssetID }
    }

    override func layoutSubviews() {
        if let input, bounds.width > 0 {
            let position = Position(id: input.selectedAssetID, index: resolvedSelectedIndex,
                                    count: input.assets.count, width: bounds.width)
            if position != lastPosition {
                // Install the arithmetic offset before UIKit asks for visible cells, so the
                // first frame at index 8,000 never materializes the preceding 8,000 items.
                let animated = animateNextPosition && lastPosition?.width == bounds.width && window != nil
                    && !UIAccessibility.isReduceMotionEnabled
                lastPosition = position
                animateNextPosition = false
                fixedLayout.invalidateLayout()
                contentSize = fixedLayout.collectionViewContentSize
                let x = position.index.map { fixedLayout.centeredOffset(for: $0) } ?? 0
                setContentOffset(.init(x: x, y: 0), animated: animated)
                hasPositionedSelection = true
            }
        }
        super.layoutSubviews()
    }

    func collectionView(_: UICollectionView, numberOfItemsInSection _: Int) -> Int {
        input?.assets.count ?? 0
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "filmstrip", for: indexPath)
        guard let cell = cell as? AssetViewerFilmstripCell else { return cell }
        if !cell.wasCounted {
            cell.wasCounted = true; materializedCellCount += 1
        }
        configure(cell, at: indexPath)
        return cell
    }

    private func configure(_ cell: AssetViewerFilmstripCell, at path: IndexPath) {
        guard let input, input.assets.indices.contains(path.item) else { return }
        let asset = input.assets[path.item]
        let pixels = max(1, Int((44 * input.displayScale).rounded()))
        let key = AssetViewerFilmstripCell.Key(id: asset.id, revision: asset.thumbnailRevision,
                                               capturedAt: asset.captureLocalDate, selected: asset.id == input.selectedAssetID,
                                               pixels: pixels, dark: input.colorScheme == .dark,
                                               locale: input.locale.identifier, media: ObjectIdentifier(input.media))
        cell.activate = { [weak self] in self?.input?.select(asset.id) }
        guard cell.key != key else { return }
        cell.key = key; cellConfigurationCount += 1
        cell.button.accessibilityLabel = TimelineCaptureDateFormatting.string(from: asset.captureLocalDate, dateStyle: .medium, timeStyle: .short)
        cell.button.accessibilityIdentifier = "asset-viewer-filmstrip-\(asset.id)"
        cell.button.accessibilityTraits = key.selected ? [.button, .selected] : [.button]
        cell.button.isSelected = key.selected
        cell.button.layer.borderWidth = key.selected ? 2 : 0
        cell.button.layer.borderColor = (key.dark ? UIColor.white : UIColor.black).cgColor
        let media = input.media, colorScheme = input.colorScheme, locale = input.locale
        // Preserve the existing image source, pending retry and cancellation contracts.
        // Only visible reusable cells host these small thumbnail views.
        cell.contentConfiguration = UIHostingConfiguration {
            ImmichThumbnail(descriptor: .init(assetID: asset.id, updatedAt: asset.thumbnailRevision,
                                              derivative: .thumbnail, targetPixels: .init(width: pixels, height: pixels)),
                            media: media, contentMode: .fill)
                .frame(width: AssetViewerFilmstripLayout.itemWidth, height: AssetViewerFilmstripLayout.itemHeight)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .environment(\.colorScheme, colorScheme)
                .environment(\.locale, locale)
        }.margins(.all, 0)
    }

    func collectionView(_: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt _: IndexPath) {
        guard let cell = cell as? AssetViewerFilmstripCell else { return }
        cell.key = nil; cell.activate = nil; cell.contentConfiguration = nil
    }

    func stop() {
        for cell in visibleCells {
            cell.contentConfiguration = nil
        }
        input = nil
        dataSource = nil
        delegate = nil
    }
}

@MainActor
final class AssetViewerFilmstripCell: UICollectionViewCell {
    struct Key: Equatable {
        let id: String
        let revision: Date
        let capturedAt: Date
        let selected: Bool
        let pixels: Int
        let dark: Bool
        let locale: String
        let media: ObjectIdentifier
    }

    var key: Key?
    var activate: (() -> Void)?
    var wasCounted = false
    let button = UIButton(type: .custom)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = false
        button.backgroundColor = .clear
        button.layer.cornerRadius = 4
        button.isAccessibilityElement = true
        button.addTarget(self, action: #selector(activateSelection), for: .touchUpInside)
        addSubview(button)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func activateSelection() {
        activate?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        button.frame = bounds
        bringSubviewToFront(button)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        key = nil; activate = nil; contentConfiguration = nil
    }
}
