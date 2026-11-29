import CoreGraphics
import Foundation
import Testing
@testable import Remmich

struct TimelineFrameQueryIndexTests {
    @Test func overlappingUnorderedFramesMatchExhaustiveVisibleSet() {
        let frames = [CGRect(x: 0, y: 100, width: 200, height: 300),
                      CGRect(x: 250, y: 0, width: 100, height: 100),
                      CGRect(x: 0, y: 0, width: 100, height: 200),
                      CGRect(x: 0, y: 500, width: 200, height: 100)]
        let index = TimelineFrameQueryIndex(frames: frames)
        for y in stride(from: -100, through: 700, by: 25) {
            let rect = CGRect(x: 0, y: y, width: 200, height: 50)
            #expect(index.indices(in: rect) == frames.indices.filter { frames[$0].intersects(rect) })
        }
        #expect(TimelineFrameQueryIndex(frames: []).indices(in: .zero).isEmpty)
    }
}
