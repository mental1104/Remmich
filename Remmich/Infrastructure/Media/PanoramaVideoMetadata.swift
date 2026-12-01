import AVFoundation
import Foundation

/// 原生格式描述的明确投影证据；不以分辨率、相机型号或文件扩展名代替已拼接证明。
nonisolated enum PanoramaVideoMetadata {
    /// descriptions 为唯一视频轨道的格式描述；仅接受单目 360° 等距柱状，拒绝 180° 和立体打包。
    static func kind(in descriptions: [CMFormatDescription]) -> PanoramaVideoKind {
        guard !descriptions.isEmpty else { return .flat }
        let supported = descriptions.allSatisfy { description in
            let projection = CMFormatDescriptionGetExtension(description,
                                                             extensionKey: kCMFormatDescriptionExtension_ProjectionKind) as? String
            let packing = CMFormatDescriptionGetExtension(description,
                                                          extensionKey: kCMFormatDescriptionExtension_ViewPackingKind)
            return projection == kCMFormatDescriptionProjectionKind_Equirectangular as String && packing == nil
        }
        return supported ? .equirectangular : .flat
    }

    /// asset 为带公开 spherical-tag 解析选项的只读原片；返回明确格式证据，超时或取消均不推断全景。
    @concurrent static func inspect(_ asset: AVURLAsset) async -> PanoramaVideoKind {
        await withTaskGroup(of: PanoramaVideoKind.self) { group in
            group.addTask {
                do {
                    let tracks = try await asset.loadTracks(withMediaType: .video)
                    guard tracks.count == 1 else { return .flat }
                    return try await kind(in: tracks[0].load(.formatDescriptions))
                } catch { return .flat }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return .flat
            }
            let result = await group.next() ?? .flat
            group.cancelAll()
            asset.cancelLoading()
            return result
        }
    }
}
