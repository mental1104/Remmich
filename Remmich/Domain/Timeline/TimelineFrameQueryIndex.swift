import CoreGraphics
import Foundation

/// Build once per layout, then inspect only vertically overlapping candidates during scrolling.
/// Prefix maxima keep tall/overlapping scene frames correct even when source order is not geometric.
nonisolated struct TimelineFrameQueryIndex {
    private let frames: [CGRect]
    private let order: [Int]
    private let prefixMaxY: [CGFloat]

    init(frames: [CGRect]) {
        self.frames = frames
        order = frames.indices.filter { !frames[$0].isEmpty && !frames[$0].isInfinite && !frames[$0].isNull }
            .sorted { frames[$0].minY == frames[$1].minY ? $0 < $1 : frames[$0].minY < frames[$1].minY }
        var maxima: [CGFloat] = []
        maxima.reserveCapacity(order.count)
        var maximum = -CGFloat.infinity
        for index in order {
            maximum = max(maximum, frames[index].maxY)
            maxima.append(maximum)
        }
        prefixMaxY = maxima
    }

    func indices(in rect: CGRect) -> [Int] {
        guard !rect.isEmpty, !rect.isNull else { return [] }
        var lower = 0, upper = order.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if prefixMaxY[middle] < rect.minY {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        let start = lower
        upper = order.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if frames[order[middle]].minY <= rect.maxY {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return order[start ..< lower].filter { frames[$0].intersects(rect) }.sorted()
    }
}
