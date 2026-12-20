import Foundation

/// 自动修图的两条管线：日常照片美化与老照片修复。
public enum EditKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case beautify
    case restore

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .beautify: return "自动美化"
        case .restore: return "老照片修复"
        }
    }

    public var symbol: String {
        switch self {
        case .beautify: return "sparkles"
        case .restore: return "wand.and.rays"
        }
    }

    public var summary: String {
        switch self {
        case .beautify:
            return "自动校正白平衡、曝光与层次；轻微拉直，人像分割后背景轻微虚化，人脸补光与很轻的磨皮。"
        case .restore:
            return "恢复褪色老照片的黑白场与对比，校正偏色，抑制噪点并补一点清晰度。"
        }
    }
}

/// 分析时的可选增强开关。界面上的「自动拉直」「人像增强」对应前两个字段。
public struct EditOptions: Sendable {
    /// 按地平线轻微拉直画面。
    public var straighten: Bool
    /// 主体分离与面部磨皮（只对自动美化生效）。
    public var portrait: Bool
    /// 用系统美学分在几档强度里挑一档，避免越修越丑。
    public var aesthetics: Bool
    /// 如果用户放了外部 Core ML 模型，就用它做细节增强。
    public var coreML: Bool

    public init(straighten: Bool = true, portrait: Bool = true,
                aesthetics: Bool = true, coreML: Bool = false) {
        self.straighten = straighten
        self.portrait = portrait
        self.aesthetics = aesthetics
        self.coreML = coreML
    }
}

/// 一组非破坏式的编辑参数。只写进索引库，原图永远不动。
/// 所有数值都是「已经分析好的具体值」，渲染时不再做任何内容判断，结果可复现。
public struct EditRecipe: Codable, Equatable, Sendable {
    public var kind: EditKind
    /// 整体强度，0.2–1；渲染时把所有参数按比例插值回原始状态。
    public var strength: Double
    /// 曝光补偿（EV）。
    public var exposureEV: Double
    /// 对比度倍率，1 表示不变。
    public var contrast: Double
    /// 饱和度倍率，1 表示不变。
    public var saturation: Double
    /// 自然饱和度，-1...1。
    public var vibrance: Double
    /// 阴影提亮，0...1。
    public var shadowLift: Double
    /// 高光压制，0...1。
    public var highlightRecovery: Double
    /// 降噪强度，0...0.1。
    public var denoise: Double
    /// 锐化强度，0...1。
    public var sharpen: Double
    /// 人脸区域补光强度，0...1。
    public var faceLight: Double
    /// 归一化人脸框 x, y, w, h，每四个一组；原点是左上……统一用 Vision 的左下原点。
    public var faceRects: [Double]
    /// 每个通道的黑场 0...0.25，映射到 0。
    public var blackPoint: [Double]
    /// 每个通道的白场 0.7...1，映射到 1。
    public var whitePoint: [Double]
    /// 每个通道的增益，用来轻微校正偏色。
    public var channelGain: [Double]
    /// 透视校正的四个角（左上、右上、右下、左下，归一化 x/y 共 8 个数）。
    public var corners: [Double]
    /// 按地平线拉直的角度（度，绕画面中心旋转并裁掉边角），0 表示不旋转。
    public var rotationDegrees: Double
    /// 主体提亮强度，0...1。
    public var subjectLight: Double
    /// 背景压暗与轻微降饱和强度，0...1。
    public var backgroundDim: Double
    /// 背景虚化强度，0...1。只在人像分割蒙版外生效，主体保持清晰。
    public var backgroundBlur: Double
    /// 面部磨皮强度，0...1。只在人脸蒙版内生效，保留五官边缘。
    public var skinSmooth: Double
    /// 人脸轮廓：每张脸一组归一化的 x, y（图像坐标，左下原点）。
    /// 比人脸框更贴合脸型，磨皮和补光不会糊到头发上。
    public var faceContours: [[Double]]
    /// 主体蒙版缓存键。蒙版是按内容哈希存的 PNG，配方里只引用它，不存像素。
    public var subjectMaskKey: String
    /// 外部 Core ML 模型的增强强度，0 表示不用。
    public var coreMLStrength: Double
    /// 用到的外部模型名字，只作记录与缓存指纹。
    public var coreMLModel: String
    /// 分析结论，检查器和预览面板直接展示。
    public var notes: [String]

    public init(kind: EditKind) {
        self.kind = kind
        strength = 1
        exposureEV = 0
        contrast = 1
        saturation = 1
        vibrance = 0
        shadowLift = 0
        highlightRecovery = 0
        denoise = 0
        sharpen = 0
        faceLight = 0
        faceRects = []
        blackPoint = [0, 0, 0]
        whitePoint = [1, 1, 1]
        channelGain = [1, 1, 1]
        corners = []
        rotationDegrees = 0
        subjectLight = 0
        backgroundDim = 0
        backgroundBlur = 0
        skinSmooth = 0
        faceContours = []
        subjectMaskKey = ""
        coreMLStrength = 0
        coreMLModel = ""
        notes = []
    }

    /// 手工解码：M6.1 新增字段缺省时按「不启用」处理，老记录照样能读出来。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(EditKind.self, forKey: .kind)
        strength = try container.decodeIfPresent(Double.self, forKey: .strength) ?? 1
        exposureEV = try container.decodeIfPresent(Double.self, forKey: .exposureEV) ?? 0
        contrast = try container.decodeIfPresent(Double.self, forKey: .contrast) ?? 1
        saturation = try container.decodeIfPresent(Double.self, forKey: .saturation) ?? 1
        vibrance = try container.decodeIfPresent(Double.self, forKey: .vibrance) ?? 0
        shadowLift = try container.decodeIfPresent(Double.self, forKey: .shadowLift) ?? 0
        highlightRecovery = try container.decodeIfPresent(Double.self, forKey: .highlightRecovery) ?? 0
        denoise = try container.decodeIfPresent(Double.self, forKey: .denoise) ?? 0
        sharpen = try container.decodeIfPresent(Double.self, forKey: .sharpen) ?? 0
        faceLight = try container.decodeIfPresent(Double.self, forKey: .faceLight) ?? 0
        faceRects = try container.decodeIfPresent([Double].self, forKey: .faceRects) ?? []
        blackPoint = try container.decodeIfPresent([Double].self, forKey: .blackPoint) ?? [0, 0, 0]
        whitePoint = try container.decodeIfPresent([Double].self, forKey: .whitePoint) ?? [1, 1, 1]
        channelGain = try container.decodeIfPresent([Double].self, forKey: .channelGain) ?? [1, 1, 1]
        corners = try container.decodeIfPresent([Double].self, forKey: .corners) ?? []
        rotationDegrees = try container.decodeIfPresent(Double.self, forKey: .rotationDegrees) ?? 0
        subjectLight = try container.decodeIfPresent(Double.self, forKey: .subjectLight) ?? 0
        backgroundDim = try container.decodeIfPresent(Double.self, forKey: .backgroundDim) ?? 0
        backgroundBlur = try container.decodeIfPresent(Double.self, forKey: .backgroundBlur) ?? 0
        skinSmooth = try container.decodeIfPresent(Double.self, forKey: .skinSmooth) ?? 0
        faceContours = try container.decodeIfPresent([[Double]].self, forKey: .faceContours) ?? []
        subjectMaskKey = try container.decodeIfPresent(String.self, forKey: .subjectMaskKey) ?? ""
        coreMLStrength = try container.decodeIfPresent(Double.self, forKey: .coreMLStrength) ?? 0
        coreMLModel = try container.decodeIfPresent(String.self, forKey: .coreMLModel) ?? ""
        notes = try container.decodeIfPresent([String].self, forKey: .notes) ?? []
    }

    /// 判断配方是否会产生可见变化，避免给没分析出问题的照片写空记录。
    public var isEffective: Bool {
        let levels = blackPoint.contains { $0 > 0.002 } || whitePoint.contains { $0 < 0.998 }
        let gains = channelGain.contains { abs($0 - 1) > 0.002 }
        return levels || gains
            || abs(exposureEV) > 0.01
            || abs(contrast - 1) > 0.01
            || abs(saturation - 1) > 0.01
            || abs(vibrance) > 0.01
            || shadowLift > 0.01 || highlightRecovery > 0.01
            || denoise > 0.001 || sharpen > 0.01
            || faceLight > 0.01
            || corners.count == 8
            || abs(rotationDegrees) > 0.1
            || subjectLight > 0.01 || backgroundDim > 0.01
            || backgroundBlur > 0.01
            || skinSmooth > 0.01
            || coreMLStrength > 0.01
    }

    /// 渲染缓存的键：同一张缩略图 + 同一组参数才复用结果。
    public var stableKey: String {
        var parts: [String] = [kind.rawValue]
        let scalars = [strength, exposureEV, contrast, saturation, vibrance,
                       shadowLift, highlightRecovery, denoise, sharpen, faceLight,
                       rotationDegrees, subjectLight, backgroundDim, backgroundBlur, skinSmooth]
        parts.append(scalars.map { String(format: "%.3f", $0) }.joined(separator: ","))
        parts.append(blackPoint.map { String(format: "%.3f", $0) }.joined(separator: ","))
        parts.append(whitePoint.map { String(format: "%.3f", $0) }.joined(separator: ","))
        parts.append(channelGain.map { String(format: "%.3f", $0) }.joined(separator: ","))
        parts.append(faceRects.map { String(format: "%.3f", $0) }.joined(separator: ","))
        parts.append(corners.map { String(format: "%.3f", $0) }.joined(separator: ","))
        parts.append(faceContours.flatMap { $0 }.map { String(format: "%.3f", $0) }.joined(separator: ","))
        parts.append(subjectMaskKey)
        parts.append(String(format: "%.3f", coreMLStrength) + "|" + coreMLModel)
        return Storage.hashKey(parts.joined(separator: "|"))
    }
}

/// 批量分析或导出的进度。
public struct EditProgress: Sendable {
    public var done: Int
    public var total: Int
    public var failed: Int

    public init(done: Int = 0, total: Int = 0, failed: Int = 0) {
        self.done = done
        self.total = total
        self.failed = failed
    }

    public var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, Double(done) / Double(total))
    }
}

/// 导出格式。原图不覆盖，只写副本。
public enum EditExportFormat: String, CaseIterable, Identifiable, Sendable {
    case heic
    case jpeg

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .heic: return "HEIC"
        case .jpeg: return "JPEG"
        }
    }

    public var fileExtension: String {
        switch self {
        case .heic: return "heic"
        case .jpeg: return "jpg"
        }
    }
}
