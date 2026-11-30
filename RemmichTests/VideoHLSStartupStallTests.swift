import Foundation
import Testing
@testable import Remmich

/// 首帧停滞只允许早期无画面状态；已显示画面、正常进度和非法时钟不触发换源。
@Suite("HLS startup stall admission")
nonisolated struct VideoHLSStartupStallTests {
    @Test(arguments: [0.0, 0.155, 0.49])
    func noFrameNearStartCanRecover(_ position: Double) {
        #expect(VideoPlaybackSession.canRecoverHLSStartupStall(position: position, hasFrame: false))
        #expect(!VideoPlaybackSession.canRecoverHLSStartupStall(position: position, hasFrame: true))
    }

    @Test(arguments: [0.5, 3.0, -1.0, Double.nan, Double.infinity])
    func progressedOrInvalidClockDoesNotRecover(_ position: Double) {
        #expect(!VideoPlaybackSession.canRecoverHLSStartupStall(position: position, hasFrame: false))
    }
}
