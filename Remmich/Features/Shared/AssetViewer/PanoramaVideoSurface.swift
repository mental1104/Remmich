import AVFoundation
import MetalKit
import SwiftUI

/// 全景只消费同一 AVPlayerItem 的解码输出；不创建第二个播放器，音频仍由原会话负责。
struct PanoramaVideoSurface: UIViewRepresentable {
    let session: VideoPlaybackSession
    let viewport: PanoramaViewport
    let isPlaying: Bool
    var captureRequest: URL?
    let readyForDisplayChanged: (Bool) -> Void

    /// 创建主线程渲染协调器；context 由 SwiftUI 管理，协调器不拥有播放会话。
    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, ready: readyForDisplayChanged)
    }

    /// context 绑定本次视图的协调器；返回黑色 Metal 视口，失败进入可见播放器错误状态。
    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.backgroundColor = .black
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        #if DEBUG
            view.framebufferOnly = false // 显式验收可读回实际绘制视口；Release 保持仅帧缓冲用途。
        #endif
        view.preferredFramesPerSecond = 30
        view.enableSetNeedsDisplay = true
        view.delegate = context.coordinator
        context.coordinator.configure(view)
        return view
    }

    /// 方向变化时即使暂停也重画最后一帧；view/context 只引用当前会话，不随旋转重置方向。
    func updateUIView(_ view: MTKView, context: Context) {
        _ = captureRequest
        _ = viewport // 建立 SwiftUI 对方向值的观察，暂停时同样进入 updateUIView。
        context.coordinator.ready = readyForDisplayChanged
        context.coordinator.updatePlayback(view, isPlaying: isPlaying)
        view.setNeedsDisplay()
    }

    /// SwiftUI 移除 view 时停止刷新并释放缓存，coordinator 不再发出就绪回调。
    static func dismantleUIView(_ view: MTKView, coordinator: Coordinator) {
        view.isPaused = true
        view.delegate = nil
        coordinator.invalidate()
    }

    /// 主线程 Metal 管线；仅缓存最后解码帧，GPU 完成后才确认首帧，避免以时钟冒充画面。
    @MainActor final class Coordinator: NSObject, MTKViewDelegate, AVPlayerItemOutputPullDelegate {
        private weak var session: VideoPlaybackSession?
        var ready: (Bool) -> Void
        private var queue: (any MTLCommandQueue)?
        private var pipeline: (any MTLRenderPipelineState)?
        private var cache: CVMetalTextureCache?
        private var lastFrame: CVPixelBuffer?
        private weak var lastOutput: AVPlayerItemVideoOutput?
        private var displayedItem: AVPlayerItem?
        private var valid = true
        private let inFlight = DispatchSemaphore(value: 3)
        private weak var renderView: MTKView?
        private var sampleDeadline: CFTimeInterval = 0

        /// session 为现有播放器会话；ready 仅在 GPU 成功绘制当前 item 后于主线程调用。
        init(session: VideoPlaybackSession, ready: @escaping (Bool) -> Void) {
            self.session = session
            self.ready = ready
        }

        /// view 提供系统 Metal 设备与像素格式；编译内置投影着色器，失败通知会话而非黑屏成功。
        func configure(_ view: MTKView) {
            renderView = view
            do {
                guard let device = view.device else { throw PanoramaRenderError.unavailable }
                queue = device.makeCommandQueue()
                let library = try device.makeLibrary(source: Self.shader, options: nil)
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: "panoramaVertex")
                descriptor.fragmentFunction = library.makeFunction(name: "panoramaFragment")
                descriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
                pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
                guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess,
                      queue != nil else { throw PanoramaRenderError.unavailable }
            } catch { session?.panoramaRenderingFailed() }
        }

        /// view 为当前画布；size 变化只触发重画，观看方向存于 session。
        func mtkView(_ view: MTKView, drawableSizeWillChange _: CGSize) {
            view.setNeedsDisplay()
        }

        /// view/isPlaying 来自当前会话；暂停 seek 后短暂等待新采样，最多刷新一秒，不改变播放器播放意图。
        func updatePlayback(_ view: MTKView, isPlaying: Bool) {
            view.isPaused = session?.isClosed != false || (!isPlaying && sampleDeadline <= CACurrentMediaTime())
        }

        /// sender 为请求过通知的解码输出；只将可发送的对象身份带回主线程，唤醒新帧绘制。
        nonisolated func outputMediaDataWillChange(_ sender: AVPlayerItemOutput) {
            let identity = ObjectIdentifier(sender)
            Task { @MainActor [weak self] in
                guard let self, valid, session?.isClosed == false,
                      lastOutput.map({ ObjectIdentifier($0) }) == identity else { return }
                sampleDeadline = CACurrentMediaTime() + 1
                renderView?.isPaused = false
                renderView?.setNeedsDisplay()
            }
        }

        /// output 的采样序列因 seek 失效；重新申请一次数据就绪通知，保留旧帧直到新帧可用。
        nonisolated func outputSequenceWasFlushed(_ output: AVPlayerItemOutput) {
            let identity = ObjectIdentifier(output)
            Task { @MainActor [weak self] in
                guard let self, valid, lastOutput.map({ ObjectIdentifier($0) }) == identity else { return }
                lastOutput?.requestNotificationOfMediaDataChange(withAdvanceInterval: 0)
            }
        }

        /// view 为本次刷新目标；从播放时钟取帧并投影到画布，暂停时复用 lastFrame。
        func draw(in view: MTKView) {
            guard valid, let session, !session.isClosed, let item = session.player.currentItem,
                  let output = session.panoramaVideoOutput, let cache, let pipeline, let queue else { return }
            if lastOutput !== output {
                if lastOutput?.delegate === self {
                    lastOutput?.setDelegate(nil, queue: nil)
                }
                lastFrame = session.panoramaLastFrame
                displayedItem = nil
                lastOutput = output
                output.setDelegate(self, queue: .main)
            }
            let time = output.itemTime(forHostTime: CACurrentMediaTime())
            if output.hasNewPixelBuffer(forItemTime: time),
               let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil)
            {
                lastFrame = buffer
                session.retainPanoramaFrame(buffer, from: output)
                sampleDeadline = 0
                if !session.isPlaybackIntended {
                    view.isPaused = true
                }
            } else if sampleDeadline > 0, CACurrentMediaTime() >= sampleDeadline {
                sampleDeadline = 0
                if !session.isPlaybackIntended {
                    view.isPaused = true
                }
            }
            guard let frame = lastFrame, view.drawableSize.width > 0, view.drawableSize.height > 0,
                  let descriptor = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                  let command = queue.makeCommandBuffer(),
                  inFlight.wait(timeout: .now()) == .success else { return }
            var submitted = false
            defer {
                if !submitted {
                    inFlight.signal()
                }
            }
            var wrapped: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, frame, nil, .bgra8Unorm,
                                                            CVPixelBufferGetWidth(frame), CVPixelBufferGetHeight(frame), 0, &wrapped) == kCVReturnSuccess,
                let wrapped, let texture = CVMetalTextureGetTexture(wrapped),
                let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else { return }
            let viewport = session.panoramaViewport
            var uniforms = SIMD4<Float>(viewport.yaw, viewport.pitch,
                                        viewport.fieldOfView, Float(view.drawableSize.width / view.drawableSize.height))
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            #if DEBUG
                let captureURL = session.panoramaCaptureURL
                let shouldCapture = captureURL != nil && captureURL != session.panoramaCapturedURL
                let rowBytes = ((drawable.texture.width * 4 + 255) / 256) * 256
                let captureBuffer = shouldCapture ? view.device?.makeBuffer(length: rowBytes * drawable.texture.height, options: .storageModeShared) : nil
                if let captureBuffer, let blit = command.makeBlitCommandEncoder() {
                    blit.copy(from: drawable.texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                              sourceSize: MTLSize(width: drawable.texture.width, height: drawable.texture.height, depth: 1),
                              to: captureBuffer, destinationOffset: 0, destinationBytesPerRow: rowBytes,
                              destinationBytesPerImage: rowBytes * drawable.texture.height)
                    blit.endEncoding()
                }
                let captureSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)
            #else
                let captureBuffer: (any MTLBuffer)? = nil
            #endif
            command.present(drawable)
            // Core Video 的包装与像素缓冲必须存活至 GPU 完成；每个命令独立保留，不能仅靠 lastFrame。
            let retention = FrameRetention(frame: frame, texture: wrapped, captureBuffer: captureBuffer)
            let generation = session.generation
            let inFlight = inFlight
            command.addCompletedHandler { [weak self, weak session] buffer in
                inFlight.signal()
                withExtendedLifetime(retention) {}
                guard buffer.status == .completed else { return }
                #if DEBUG
                    if let captureBuffer = retention.captureBuffer, let captureURL {
                        let bytes = Data(bytes: captureBuffer.contents(), count: captureBuffer.length)
                        Task { @MainActor [weak session] in
                            guard let session, !session.isClosed, session.generation == generation,
                                  session.player.currentItem === item, session.panoramaCaptureURL == captureURL,
                                  let provider = CGDataProvider(data: bytes as CFData),
                                  let image = CGImage(width: Int(captureSize.width), height: Int(captureSize.height),
                                                      bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                                                      space: CGColorSpaceCreateDeviceRGB(),
                                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
                                                          .union(.byteOrder32Little), provider: provider, decode: nil,
                                                      shouldInterpolate: false, intent: .defaultIntent),
                                  let data = UIImage(cgImage: image).pngData() else { return }
                            do {
                                try data.write(to: captureURL, options: .atomic)
                                session.panoramaCaptureCompleted(captureURL)
                            } catch { /* 私人截图写入失败不改变生产播放状态，由验收超时报告。 */ }
                        }
                    }
                #endif
                Task { @MainActor [weak self, weak session] in
                    guard let self, valid, let session, !session.isClosed,
                          session.generation == generation, session.player.currentItem === item,
                          displayedItem !== item else { return }
                    if case .failed = session.phase {
                        return
                    }
                    displayedItem = item
                    session.noteDisplayReady(true, item: item)
                    ready(true)
                }
            }
            submitted = true
            command.commit()
        }

        /// 视图已移除后撤销回调与帧引用；进行中的 GPU 命令自行保留它们所需的资源。
        func invalidate() {
            if lastOutput?.delegate === self {
                lastOutput?.setDelegate(nil, queue: nil)
            }
            renderView = nil
            valid = false; lastFrame = nil; displayedItem = nil; session = nil
        }

        /// 同一解码纹理连续过渡透视与小行星的立体投影，不重建播放器或请求另一份视频。
        private static let shader = """
        #include <metal_stdlib>
        using namespace metal;
        struct Vertex { float4 position [[position]]; float2 uv; };
        // 满屏三角形覆盖视口；UV 在片元阶段插值，无需建立可见球体网格。
        vertex Vertex panoramaVertex(uint id [[vertex_id]]) {
            float2 p = float2((id << 1) & 2, id & 2);
            return { float4(p * 2.0 - 1.0, 0, 1), p };
        }
        // v 是经度、纬度、缩放角度和画幅比；超过 100 度连续进入立体投影。
        fragment float4 panoramaFragment(Vertex in [[stage_in]], texture2d<float> image [[texture(0)]],
                                         constant float4 &v [[buffer(0)]]) {
            float2 p = in.uv * 2.0 - 1.0;
            float fov = clamp(v.z, 35.0, 240.0);
            float tangent = tan(min(fov, 100.0) * M_PI_F / 360.0);
            float3 perspective = normalize(float3(p.x * v.w * tangent, p.y * tangent, 1.0));
            float scale = mix(0.7, 2.5, clamp((fov - 100.0) / 140.0, 0.0, 1.0));
            float2 q = float2(p.x * v.w, p.y) * scale / min(v.w, 1.0);
            float radius2 = dot(q, q);
            // Inverse stereographic projection: ground at the center and sky around the planet.
            float3 planet = float3(2.0 * q.x, radius2 - 1.0, 2.0 * q.y) / (radius2 + 1.0);
            float blend = smoothstep(100.0, 160.0, fov);
            float3 ray = normalize(mix(perspective, planet, blend));
            float3 pitched = float3(ray.x, ray.y * cos(v.y) + ray.z * sin(v.y),
                                   ray.z * cos(v.y) - ray.y * sin(v.y));
            float3 r = float3(pitched.x * cos(v.x) + pitched.z * sin(v.x), pitched.y,
                             pitched.z * cos(v.x) - pitched.x * sin(v.x));
            float2 uv = float2(atan2(r.x, r.z) / (2.0 * M_PI_F) + 0.5,
                               acos(clamp(r.y, -1.0, 1.0)) / M_PI_F);
            constexpr sampler s(filter::linear, s_address::repeat, t_address::clamp_to_edge);
            return float4(image.sample(s, uv).rgb, 1);
        }
        """
    }
}

/// 不跨线程修改的 GPU 资源保留袋；仅让 Core Video 引用活到命令完成。
private final nonisolated class FrameRetention: @unchecked Sendable {
    let frame: CVPixelBuffer
    let texture: CVMetalTexture
    let captureBuffer: (any MTLBuffer)?
    /// frame/texture 属于同一已解码画面，captureBuffer 是可选的 GPU 读回目标；构造后只读。
    init(frame: CVPixelBuffer, texture: CVMetalTexture, captureBuffer: (any MTLBuffer)?) {
        self.frame = frame; self.texture = texture; self.captureBuffer = captureBuffer
    }
}

/// Metal 设备或纹理缓存不可用；由会话映射为可见的不支持状态。
private enum PanoramaRenderError: Error { case unavailable }
