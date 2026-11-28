import CoreGraphics
import Foundation

nonisolated enum TimelineSemanticScale: Int, CaseIterable, Sendable {
    case square, natural, day, week, month, year

    var isAssets: Bool {
        rawValue < Self.day.rawValue
    }

    func adjacent(coarser: Bool, includesDateCards: Bool = true) -> Self? {
        guard let next = Self(rawValue: rawValue + (coarser ? 1 : -1)),
              includesDateCards || !coarser || next.isAssets else { return nil }
        return next
    }
}

/// Metadata is indexed once outside the gesture. Every group owns a range in
/// chronological assets; overlap comes from ranges, never from a bucket owner.
final nonisolated class TimelineSemanticCatalog: Sendable {
    struct Group: Sendable {
        let id: String
        let date: Date
        let assets: Range<Int>
        let route: PhotosRangeRoute
    }

    let assets: [TimelineAssetSummary]
    let assetIndexes: [String: Int]
    let groups: [TimelineSemanticScale: [Group]]
    let standardMosaicBlocks: [TimelineSemanticScale: [TimelineRangeMosaicBlockPlan]]
    let landscapeMosaicBlocks: [TimelineSemanticScale: [TimelineRangeMosaicBlockPlan]]

    init(assets source: [TimelineAssetSummary]) {
        var seen = Set<String>()
        assets = source.filter { seen.insert($0.id).inserted }.sorted {
            $0.isOrdered(before: $1)
        }
        assetIndexes = Dictionary(uniqueKeysWithValues: assets.enumerated().map { ($0.element.id, $0.offset) })
        var projections: [TimelineSemanticScale: [Group]] = [:]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        for scale in [TimelineSemanticScale.day, .week, .month, .year] {
            if Task.isCancelled {
                break
            }
            var result: [Group] = []
            var lower = 0
            while lower < assets.count {
                if Task.isCancelled {
                    break
                }
                let date = assets[lower].timelineLocalDate
                let interval = calendar.dateInterval(of: scale == .day ? .day : scale == .week ? .weekOfYear : scale == .month ? .month : .year, for: date)!
                // ISO week identity is authoritative, independently of locale.
                let day = TimelineCaptureDay(capturedAt: date)
                let week = TimelineWeekID(day: day)!
                let start = scale == .week ? week.startDate : interval.start
                let end = scale == .week ? start.addingTimeInterval(7 * 86400) : interval.end
                var upper = lower + 1
                while upper < assets.count, assets[upper].timelineLocalDate < end {
                    upper += 1
                }
                let month = calendar.dateComponents([.year, .month], from: date)
                let bucket = TimelineBucketID(rawValue: String(format: "%04d-%02d-01", month.year!, month.month!))
                let route: PhotosRangeRoute
                let id: String
                switch scale {
                case .day:
                    id = "day:\(day.id)"
                    route = .day(bucket, day)
                case .week:
                    id = "week:\(week.id)"
                    // Route ownership is only for existing scoped navigation.
                    let last = calendar.dateComponents([.year, .month], from: end.addingTimeInterval(-1))
                    let owner = TimelineBucketID(rawValue: String(format: "%04d-%02d-01", last.year!, last.month!))
                    route = .week(owner, week, .library)
                case .month:
                    id = "month:\(bucket.rawValue)"
                    route = .month(bucket)
                default:
                    id = "year:\(month.year!)"
                    route = .year(month.year!)
                }
                result.append(Group(id: id, date: start, assets: lower ..< upper, route: route))
                lower = upper
            }
            projections[scale] = result
        }
        groups = projections
        standardMosaicBlocks = projections.mapValues { groups in
            TimelineRangeMosaicPlanner.blocks(keys: groups.map(\.id), layout: .standard)
        }
        landscapeMosaicBlocks = projections.mapValues { groups in
            TimelineRangeMosaicPlanner.blocks(keys: groups.map(\.id), layout: .landscape)
        }
    }

    func mosaicBlocks(at scale: TimelineSemanticScale, layout: TimelineRangeMosaicLayout) -> [TimelineRangeMosaicBlockPlan] {
        switch layout {
        case .standard: standardMosaicBlocks[scale, default: []]
        case .landscape: landscapeMosaicBlocks[scale, default: []]
        }
    }

    func index(containing assetIndex: Int, scale: TimelineSemanticScale) -> Int? {
        if scale.isAssets {
            return assets.indices.contains(assetIndex) ? assetIndex : nil
        }
        let nodes = groups[scale, default: []]
        var low = 0
        var high = nodes.count
        while low < high {
            let middle = (low + high) / 2
            if nodes[middle].assets.upperBound <= assetIndex {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return nodes.indices.contains(low) && nodes[low].assets.contains(assetIndex) ? low : nil
    }

    func count(at scale: TimelineSemanticScale) -> Int {
        scale.isAssets ? assets.count : groups[scale, default: []].count
    }

    func membership(at index: Int, scale: TimelineSemanticScale) -> Range<Int> {
        scale.isAssets ? index ..< index + 1 : groups[scale]![index].assets
    }

    func overlapping(_ range: Range<Int>, scale: TimelineSemanticScale) -> Range<Int>? {
        guard !range.isEmpty,
              let first = index(containing: range.lowerBound, scale: scale),
              let last = index(containing: range.upperBound - 1, scale: scale)
        else { return nil }
        return first ..< last + 1
    }
}

nonisolated struct TimelineSemanticProjection: Sendable {
    static let topPadding: CGFloat = 12
    static let bottomPadding: CGFloat = 21

    struct Item: Sendable {
        let id: String
        let nodeIndex: Int
        let assetRange: Range<Int>
        let frame: CGRect
        let isHeader: Bool
        let isFeatured: Bool
    }

    let scale: TimelineSemanticScale
    let nodeRange: Range<Int>
    let items: [Item]
    let height: CGFloat

    func bottomAligned(minimumHeight: CGFloat) -> Self {
        let padding = max(0, minimumHeight - height)
        guard padding > 0 else { return self }
        return Self(scale: scale, nodeRange: nodeRange, items: items.map {
            Item(id: $0.id, nodeIndex: $0.nodeIndex, assetRange: $0.assetRange,
                 frame: $0.frame.offsetBy(dx: 0, dy: padding), isHeader: $0.isHeader, isFeatured: $0.isFeatured)
        }, height: height + padding)
    }

    /// Measure metadata for the full timeline, then materialize a bounded cell
    /// window. Native scroll geometry must not depend on which cells exist.
    static func build(
        catalog: TimelineSemanticCatalog,
        scale: TimelineSemanticScale,
        focusAssetIndex: Int,
        size: CGSize,
        isPhone: Bool,
        dark: Bool,
        requestedRange: Range<Int>? = nil
    ) -> Self {
        complete(catalog: catalog, scale: scale, size: size, isPhone: isPhone, dark: dark)
            .window(catalog: catalog, focusAssetIndex: focusAssetIndex, size: size,
                    isPhone: isPhone, requestedRange: requestedRange)
    }

    func window(catalog: TimelineSemanticCatalog, focusAssetIndex: Int, size: CGSize,
                isPhone: Bool, requestedRange: Range<Int>? = nil, scenes: ResolvedTimelineScenes? = nil,
                selectItems: ((Range<Int>) -> [Item])? = nil) -> Self
    {
        let count = catalog.count(at: scale)
        guard count > 0, !items.isEmpty else { return self }
        let focus = catalog.index(containing: focusAssetIndex, scale: scale) ?? count - 1
        let radius = scale.isAssets ? 180 : 26
        let requested = requestedRange ?? max(0, focus - radius) ..< min(count, focus + radius + 1)
        let lower = max(0, min(count - 1, requested.lowerBound))
        var range = lower ..< min(count, max(lower + 1, requested.upperBound))
        if scale.isAssets {
            let spacing: CGFloat = scale == .natural ? 8 : 2
            let columns = TimelineGridOrder.timelineColumnCount(
                availableSize: size, minimumLandscapeColumnWidth: isPhone ? 88 : 120, spacing: spacing
            )
            let firstDay = catalog.groups[.day]![catalog.index(containing: range.lowerBound, scale: .day)!]
            let lastDay = catalog.groups[.day]![catalog.index(containing: range.upperBound - 1, scale: .day)!]
            let lowerRows = (firstDay.assets.upperBound - range.lowerBound + columns - 1) / columns
            let upperRows = (lastDay.assets.upperBound - range.upperBound) / columns
            range = max(firstDay.assets.lowerBound, firstDay.assets.upperBound - lowerRows * columns)
                ..< min(lastDay.assets.upperBound, lastDay.assets.upperBound - upperRows * columns)
            // Scene连续展开的原索引可跨日非单调；整月保留可避免原窗口把封面后成员截成半组。
            if let scenes {
                range = scenes.completeWindow(range)
            }
        } else {
            let plans = catalog.mosaicBlocks(at: scale, layout: .resolved(viewportSize: size))
            let blocks = plans.filter { $0.range.overlaps(range) }
            if let first = blocks.first, let last = blocks.last {
                range = first.range.lowerBound ..< last.range.upperBound
            }
        }
        return Self(scale: scale, nodeRange: range, items: selectItems?(range) ?? items.filter {
            $0.isHeader ? $0.assetRange.overlaps(range) : range.contains($0.nodeIndex)
        }, height: height)
    }

    /// Geometry only: no cells, image requests, or decoded images are created.
    /// The collection controller caches this across window shifts.
    static func complete(catalog: TimelineSemanticCatalog, scale: TimelineSemanticScale,
                         size: CGSize, isPhone: Bool, dark: Bool) -> Self
    {
        let count = catalog.count(at: scale)
        guard count > 0, size.width > 0 else {
            return Self(scale: scale, nodeRange: 0 ..< 0, items: [], height: 0)
        }
        let range = 0 ..< count
        var items: [Item] = []
        items.reserveCapacity(count + (scale.isAssets ? catalog.count(at: .day) : 0))
        var y = topPadding
        let assetSpacing: CGFloat = scale == .natural ? 8 : 2
        if scale.isAssets {
            let columns = TimelineGridOrder.timelineColumnCount(
                availableSize: size,
                minimumLandscapeColumnWidth: isPhone ? 88 : 120,
                spacing: assetSpacing
            )
            let baseSide = (size.width - CGFloat(columns - 1) * assetSpacing) / CGFloat(columns)
            let progress: CGFloat = scale == .natural ? 1 : 0
            let inset = TimelineGridMetrics.horizontalInset(
                naturalAspectProgress: progress, isPhone: isPhone, squareInset: 2, isDarkMode: dark
            )
            let side = TimelineGridMetrics.itemWidth(rowWidth: size.width, columns: columns, spacing: assetSpacing, horizontalInset: inset)
            let rowHeight = scale == .square ? side : baseSide
            var lower = range.lowerBound
            while lower < range.upperBound {
                let dayIndex = catalog.index(containing: lower, scale: .day)!
                let day = catalog.groups[.day]![dayIndex]
                let upper = min(range.upperBound, day.assets.upperBound)
                items.append(Item(id: "header:\(day.id)", nodeIndex: lower, assetRange: day.assets,
                                  frame: CGRect(x: 0, y: y, width: size.width, height: 36), isHeader: true, isFeatured: false))
                y += 36
                let slots = TimelineGridOrder.displaySlots(itemCount: upper - lower, columns: columns)
                for rowStart in stride(from: 0, to: slots.count, by: columns) {
                    for column in 0 ..< columns {
                        guard rowStart + column < slots.count,
                              let reverse = slots[rowStart + column] else { continue }
                        let index = upper - 1 - reverse
                        items.append(Item(id: catalog.assets[index].id, nodeIndex: index, assetRange: index ..< index + 1,
                                          frame: CGRect(x: inset + CGFloat(column) * (side + assetSpacing), y: y, width: side, height: rowHeight),
                                          isHeader: false, isFeatured: false))
                    }
                    y += rowHeight + assetSpacing
                }
                lower = upper
            }
        } else {
            let nodes = catalog.groups[scale]!
            let layout = TimelineRangeMosaicLayout.resolved(viewportSize: size)
            let inset = TimelineRangeGridLayout.edgeInset(isPhone: isPhone)
            let spacing = TimelineRangeMosaicPlanner.spacing
            let side = (size.width - inset * 2 - CGFloat(layout.columns - 1) * spacing) / CGFloat(layout.columns)
            let plans = catalog.mosaicBlocks(at: scale, layout: layout)
            for block in plans {
                for placement in block.placements {
                    let index = block.range.lowerBound + placement.itemIndex
                    let frame = CGRect(
                        x: inset + CGFloat(placement.column) * (side + spacing),
                        y: y + CGFloat(placement.row) * (side + spacing),
                        width: CGFloat(placement.columnSpan) * side + CGFloat(placement.columnSpan - 1) * spacing,
                        height: CGFloat(placement.rowSpan) * side + CGFloat(placement.rowSpan - 1) * spacing
                    )
                    items.append(Item(id: nodes[index].id, nodeIndex: index, assetRange: nodes[index].assets,
                                      frame: frame, isHeader: false, isFeatured: placement.isFeatured))
                }
                let rows = block.placements.map { $0.row + $0.rowSpan }.max() ?? 1
                y += CGFloat(rows) * (side + spacing)
            }
            return Self(scale: scale, nodeRange: range, items: items, height: y + bottomPadding - spacing)
        }
        return Self(scale: scale, nodeRange: range, items: items, height: y + bottomPadding - assetSpacing)
    }
}

/// The collection layout and semantic transition use the same displayed
/// header geometry. The header remains in its own day until the next header
/// pushes it above the readable top edge.
nonisolated enum TimelinePinnedDayHeaderGeometry {
    static let fadeDistance: CGFloat = 24
    static let backgroundRevealDistance: CGFloat = 36

    static func activeIndex(frames: [CGRect], headers: [Int], top: CGFloat) -> Int? {
        var low = 0
        var high = headers.count
        while low < high {
            let middle = (low + high) / 2
            if frames[headers[middle]].minY <= top {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low > 0 ? headers[low - 1] : nil
    }

    static func frame(at index: Int, frames: [CGRect], headers: [Int], top: CGFloat) -> CGRect {
        let original = frames[index]
        guard let active = activeIndex(frames: frames, headers: headers, top: top), active == index,
              let position = headers.firstIndex(of: index)
        else { return original }
        let nextY = position + 1 < headers.count ? frames[headers[position + 1]].minY : .greatestFiniteMagnitude
        var displayed = original
        displayed.origin.y = min(max(original.minY, top), nextY - original.height)
        return displayed
    }

    /// Headers at or below the sticky line remain fully visible. Only a title
    /// pushed above that line fades, and the same distance curve reveals it
    /// when reverse scrolling brings it back toward the sticky position.
    static func opacity(at index: Int, frames: [CGRect], headers: [Int], top: CGFloat) -> CGFloat {
        let displayed = frame(at: index, frames: frames, headers: headers, top: top)
        let distanceAboveStickyLine = max(0, top - displayed.minY)
        return min(1, max(0, 1 - distanceAboveStickyLine / fadeDistance))
    }

    /// Compact title backgrounds appear only in the sticky handoff corridor.
    /// An incoming header gains material as it approaches the sticky line;
    /// the outgoing header relinquishes it on the text's distance curve.
    static func backgroundOpacity(
        at index: Int,
        frames: [CGRect],
        headers: [Int],
        top: CGFloat
    ) -> CGFloat {
        let displayed = frame(at: index, frames: frames, headers: headers, top: top)
        let distanceBelowStickyLine = max(0, displayed.minY - top)
        let distanceAboveStickyLine = max(0, top - displayed.minY)
        if distanceBelowStickyLine > 0 {
            return min(1, max(0, 1 - distanceBelowStickyLine / backgroundRevealDistance))
        }
        return min(1, max(0, 1 - distanceAboveStickyLine / fadeDistance))
    }
}

/// Pure gesture state: reversing progress cannot commit a scale until release.
nonisolated struct TimelineSemanticZoomGesture {
    private(set) var coarser: Bool?
    private(set) var progress: CGFloat = 0

    mutating func update(magnification: CGFloat) {
        guard magnification.isFinite, magnification > 0 else { return }
        if coarser == nil {
            if magnification < 0.97 {
                coarser = true
            }
            if magnification > 1.03 {
                coarser = false
            }
        }
        guard let coarser else { return }
        progress = min(1, max(0, coarser ? (1 - magnification) / 0.4 : (magnification - 1) / 0.5))
    }

    func commits(magnification: CGFloat) -> Bool {
        guard let coarser else { return false }
        return coarser ? magnification <= 0.78 : magnification >= 1.28
    }
}
