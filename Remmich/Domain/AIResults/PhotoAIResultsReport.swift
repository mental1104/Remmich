import Foundation

/// 已保存报告的严格判别联合；来源字符串仅作文本，不解析成请求地址或可执行内容。
nonisolated enum PhotoAIResultsReport: Decodable, Equatable, Sendable {
    case codex(PhotoAIResultsCodexReport)
    case upload(PhotoAIResultsUploadReport)

    var kind: PhotoAIResultsVersionKind {
        switch self { case .codex: .codex; case .upload: .upload }
    }

    private enum CodingKeys: String, CodingKey { case kind }

    /// decoder为已入库report.json投影；只接受服务端当前双kind，并验证同源数值/数组范围。
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(PhotoAIResultsVersionKind.self, forKey: .kind) {
        case .codex:
            let value = try PhotoAIResultsCodexReport(from: decoder)
            try value.plan.validate()
            self = .codex(value)
        case .upload:
            let value = try PhotoAIResultsUploadReport(from: decoder)
            guard value.review.improvements.count <= 6, value.review.regressions.count <= 6 else { throw PhotoAIResultsError.invalidResponse }
            self = .upload(value)
        }
    }
}

/// 当前模型建议报告：同一分析输入的统计与完整软件操作方案；读取不会重新执行render。
nonisolated struct PhotoAIResultsCodexReport: Decodable, Equatable, Sendable {
    let source: String
    let original: PhotoAIResultsHistogram
    let plan: PhotoAIResultsPlan
}

/// 既有上传版本评估；parent显式null表示无父图统计，不能用缺字段代替。
nonisolated struct PhotoAIResultsUploadReport: Decodable, Equatable, Sendable {
    let source: String
    let original: PhotoAIResultsHistogram
    let parent: PhotoAIResultsHistogram?
    let edited: PhotoAIResultsHistogram
    let review: PhotoAIResultsReview
    private enum CodingKeys: String, CodingKey { case source, original, parent, edited, review }

    /// decoder是同一upload报告；parent键必须出现，其他已知字段都使用严格类型读取。
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        source = try values.decode(String.self, forKey: .source)
        original = try values.decode(PhotoAIResultsHistogram.self, forKey: .original)
        parent = try PhotoAIResultsDecoding.nullable(PhotoAIResultsHistogram.self, from: values, key: .parent)
        edited = try values.decode(PhotoAIResultsHistogram.self, forKey: .edited)
        review = try values.decode(PhotoAIResultsReview.self, forKey: .review)
    }
}

/// 服务端8位图像的五项实际直方图统计；schema只限定Number，不发明总和或RAW动态范围承诺。
nonisolated struct PhotoAIResultsHistogram: Decodable, Equatable, Sendable {
    let darkPercent: Double
    let middlePercent: Double
    let brightPercent: Double
    let blackClippedPercent: Double
    let whiteClippedPercent: Double
}

/// 已有方案中的文字诊断和三个软件工作流；所有操作只供阅读，不提交到编辑API。
nonisolated struct PhotoAIResultsPlan: Decodable, Equatable, Sendable {
    let verdict: String
    let score: Int
    let diagnosis: String
    let style: String
    let mask: String
    let curve: String
    let recoverable: String
    let limits: String
    let lightroom: [PhotoAIResultsStep]
    let snapseed: [PhotoAIResultsStep]
    let photomator: [PhotoAIResultsStep]
    let render: PhotoAIResultsRender

    /// 核对实际Zod范围；没有文档依据的额外参数关系不在读取时猜测。
    fileprivate func validate() throws {
        guard (0 ... 10).contains(score), [lightroom, snapseed, photomator].allSatisfy({ (1 ... 9).contains($0.count) }) else { throw PhotoAIResultsError.invalidResponse }
        try render.validate()
    }
}

/// 单步既有建议的工具、变化和检查说明；页面按纯文本呈现。
nonisolated struct PhotoAIResultsStep: Decodable, Equatable, Sendable {
    let tool: String
    let change: String
    let check: String
}

/// 已有渲染参数的完整读取投影；缺regions仅兼容已保存旧报告，显式null仍不合法。
nonisolated struct PhotoAIResultsRender: Decodable, Equatable, Sendable {
    let crop: PhotoAIResultsCrop
    let exposure: Double
    let warmth: Double
    let contrast: Double
    let saturation: Double
    let regions: [PhotoAIResultsRegion]
    private enum CodingKeys: String, CodingKey { case crop, exposure, warmth, contrast, saturation, regions }

    /// decoder为计划的render对象；只有旧regions缺省到空，不对其他字段提供默认值。
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        crop = try values.decode(PhotoAIResultsCrop.self, forKey: .crop)
        exposure = try values.decode(Double.self, forKey: .exposure)
        warmth = try values.decode(Double.self, forKey: .warmth)
        contrast = try values.decode(Double.self, forKey: .contrast)
        saturation = try values.decode(Double.self, forKey: .saturation)
        regions = try values.contains(.regions) ? values.decode([PhotoAIResultsRegion].self, forKey: .regions) : []
    }

    /// 按服务端schema验证参数界限，regions以原分析输入百分比解释，不执行客户端近似渲染。
    fileprivate func validate() throws {
        guard [crop.left, crop.top, crop.right, crop.bottom].allSatisfy({ (0 ... 30).contains($0) }),
              (-1 ... 1).contains(exposure), (-0.15 ... 0.15).contains(warmth), (-0.3 ... 0.3).contains(contrast),
              (0.6 ... 1.4).contains(saturation), regions.count <= 4 else { throw PhotoAIResultsError.invalidResponse }
        for region in regions {
            try region.validate()
        }
    }
}

/// 已保存裁剪的四边百分比；它不是图库无损编辑的像素坐标合同。
nonisolated struct PhotoAIResultsCrop: Decodable, Equatable, Sendable { let left: Double; let top: Double; let right: Double; let bottom: Double }

/// 已存局部处理区域的完整几何和曝光；只读展示，不从target提取命令。
nonisolated struct PhotoAIResultsRegion: Decodable, Equatable, Sendable {
    /// 当前服务端支持的两种区域意图。
    enum Kind: String, Decodable, Sendable { case mask, light }
    /// 当前服务端支持的两种区域形状。
    enum Shape: String, Decodable, Sendable { case ellipse, rectangle }
    let kind: Kind
    let shape: Shape
    let target: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let exposure: Double

    /// 保持Zod数值边界；JS字符串length按UTF16计数，越界区域由服务端原渲染裁边，不额外拒绝x+width。
    fileprivate func validate() throws {
        guard (1 ... 60).contains(target.utf16.count), (0 ... 97).contains(x), (0 ... 97).contains(y),
              (3 ... 100).contains(width), (3 ... 100).contains(height), (-1 ... 1).contains(exposure) else { throw PhotoAIResultsError.invalidResponse }
    }
}

/// 已保存上传评估的优缺点与下一步；不是可批准或自动重试的操作对象。
nonisolated struct PhotoAIResultsReview: Decodable, Equatable, Sendable {
    let verdict: String
    let improvements: [String]
    let regressions: [String]
    let nextStep: String
}
