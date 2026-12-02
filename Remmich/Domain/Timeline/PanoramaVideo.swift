import Foundation

/// 视频展示策略；原始 INSV 必须经服务端验证、拼接，不能作为等距柱状原片直接解码。
nonisolated enum PanoramaVideoKind: Equatable, Sendable {
    case flat
    case equirectangular
    case insta360

    /// projection 为服务端投影元数据，filename 为详情文件名；不使用宽高比猜测全景。
    /// 返回展示路径，未知投影保持普通视频，INSV 扩展名优先于已拼接标记。
    static func resolve(projection: String?, filename: String?) -> Self {
        if filename.map({ ($0 as NSString).pathExtension.lowercased() == "insv" }) == true {
            return .insta360
        }
        switch projection?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "equirectangular": return .equirectangular
        default: return .flat
        }
    }
}

/// 会话持有的观看方向和垂直视场角；尺寸变化仅更新投影宽高比，不重置方向。
nonisolated struct PanoramaViewport: Equatable, Sendable {
    var yaw: Float = 0
    var pitch: Float = 0
    var fieldOfView: Float = 75

    /// 平移量以视口尺寸归一化；返回受极点限制并绕经度循环的方向。
    func dragged(x: Double, y: Double) -> Self {
        var result = self
        result.yaw = (yaw - Float(x) * .pi * 2).remainder(dividingBy: .pi * 2)
        result.pitch = min(1.48, max(-1.48, pitch + Float(y) * .pi))
        return result
    }

    var isLittlePlanet: Bool {
        fieldOfView >= 160
    }

    /// Same action for the accessible control and device acceptance; retain longitude and center the ground.
    func toggledProjection() -> Self {
        var result = self
        result.fieldOfView = isLittlePlanet ? 75 : 190
        result.pitch = 0
        return result
    }

    /// scale 为相对双指缩放倍率；35–100 度为透视，继续缩小连续过渡至小行星。
    func zoomed(scale: Double) -> Self {
        guard scale.isFinite, scale > 0 else { return self }
        var result = self
        result.fieldOfView = min(240, max(35, fieldOfView / Float(scale)))
        return result
    }
}
