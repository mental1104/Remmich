import AVFoundation
import MetalKit
import Testing
import UIKit
@testable import Remmich

/// 在真实设备/模拟器应用宿主中生成 MP4，再以 AVPlayer 解码并用实际 Metal 管线绘制。
@MainActor struct PanoramaRenderTests {
    /// 断言首帧来自 GPU、时钟推进、暂停后拖拽/缩放像素变化，且重新布局保留方向。
    @Test func decodedPerspectiveChangesWhilePaused() async throws {
        let directory = URL.documentsDirectory.appending(path: "panorama-synthetic-acceptance", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: UUID().uuidString + ".mp4")
        try await makeMovie(at: url)
        let session = VideoPlaybackSession(assetID: "synthetic-panorama")
        session.installPanoramaFixture(url)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 600, height: 400), device: MTLCreateSystemDefaultDevice())
        let coordinator = PanoramaVideoSurface.Coordinator(session: session, ready: { _ in })
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = false
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.delegate = coordinator
        coordinator.configure(view)
        controller.view.addSubview(view)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { session.close(); coordinator.invalidate(); window.isHidden = true }
        await session.play()
        for _ in 0 ..< 150 {
            view.draw()
            if session.hasDisplayedVideoFrame, session.player.currentTime().seconds > 0.5 {
                break
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(session.hasDisplayedVideoFrame)
        #expect(session.player.currentTime().seconds > 0.5)
        let originalItem = session.player.currentItem
        session.pause()
        let pausedAt = session.player.currentTime().seconds
        let forward = try await capture("forward", session: session, view: view, directory: directory)
        session.panoramaViewport = session.panoramaViewport.dragged(x: 0.23, y: -0.08)
        let turned = try await capture("turned-paused", session: session, view: view, directory: directory)
        session.panoramaViewport = session.panoramaViewport.zoomed(scale: 1.8)
        let zoomed = try await capture("zoomed-paused", session: session, view: view, directory: directory)
        #expect(forward != turned)
        #expect(turned != zoomed)
        #expect(abs(session.player.currentTime().seconds - pausedAt) < 0.1)
        let direction = session.panoramaViewport
        view.frame.size = CGSize(width: 400, height: 600)
        view.layoutIfNeeded()
        let portrait = try await capture("portrait-paused", session: session, view: view, directory: directory)
        let portraitImage = try #require(UIImage(data: portrait))
        #expect(portraitImage.size.height > portraitImage.size.width)
        #expect(session.panoramaViewport == direction)
        // 暂停时即使 SwiftUI 重建 Metal 宿主，也必须能从同会话最后一帧重新绘制。
        coordinator.invalidate()
        let remounted = PanoramaVideoSurface.Coordinator(session: session, ready: { _ in })
        defer { remounted.invalidate() }
        view.delegate = remounted
        remounted.configure(view)
        let restored = try await capture("remounted-paused", session: session, view: view, directory: directory)
        #expect(restored == portrait)
        let beforeSeek = session.panoramaLastFrame
        await session.seek(to: 1.5)
        for _ in 0 ..< 100 {
            view.draw()
            if session.panoramaLastFrame !== beforeSeek {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let seeked = try await capture("seek-paused", session: session, view: view, directory: directory)
        #expect(seeked != restored)
        #expect(abs(session.player.currentTime().seconds - 1.5) < 0.1)
        #expect(!session.isPlaybackIntended)
        #expect(session.player.currentItem === originalItem)
        #expect(session.player.currentItem?.outputs.count == 1)
    }

    /// name 仅为固定合成截图名；session/view 是本测试的原生播放器和实际画布。
    /// 返回 PNG 字节，超时会抛错而不能把黑屏或未绘制当作成功。
    private func capture(_ name: String, session: VideoPlaybackSession, view: MTKView, directory: URL) async throws -> Data {
        let url = directory.appending(path: name + ".png")
        session.panoramaCaptureURL = url
        for _ in 0 ..< 100 {
            view.draw()
            if session.panoramaCapturedURL == url {
                return try Data(contentsOf: url)
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw URLError(.timedOut)
    }

    /// url 为新建的合成 MP4；写入 120 帧带经纬度色彩变化的图案，无用户数据与网络访问。
    private func makeMovie(at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
                                                                           AVVideoWidthKey: 640, AVVideoHeightKey: 320])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 320,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let pool = try #require(adaptor.pixelBufferPool)
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        for index in 0 ..< 120 {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, ContinuousClock.now < deadline else { throw URLError(.cannotWriteToFile) }
                try await Task.sleep(for: .milliseconds(2))
            }
            try Task.checkCancellation()
            var value: CVPixelBuffer?
            #expect(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &value) == kCVReturnSuccess)
            let buffer = try #require(value)
            CVPixelBufferLockBaseAddress(buffer, [])
            let bytes = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0 ..< 320 {
                for x in 0 ..< 640 {
                    let offset = y * stride + x * 4
                    bytes[offset] = UInt8((x / 3 + index) % 256)
                    bytes[offset + 1] = UInt8(y * 255 / 319)
                    bytes[offset + 2] = UInt8(x * 255 / 639)
                    bytes[offset + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            #expect(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }
}
