import Foundation

/// 连拍、重复照片与查找相似共用的相似判定阈值。
/// 所有数值都表示「允许的差异」：**越小越严格**，越不容易把两张照片判成同一组；
/// 越大越宽松，容易并组但误判风险也更高。默认值按真实库的距离分布收得较紧，宁可少并组也不误判。
public struct CleanupThresholds: Equatable, Sendable, Codable {
    /// 连拍：FeaturePrint 特征距离上限（与 Vision computeDistance 同量纲的欧氏距离 L2）。
    public var burstFeatureDistance: Float
    /// 重复：dHash 64 位汉明距离上限。
    public var duplicateHamming: Int
    /// 重复：16×16 灰度缩略图平均绝对差上限（0–255）。
    public var duplicateGrayLimit: Double
    /// 重复：第三层整图特征欧氏距离（L2）上限，需要先建立相似索引。
    public var duplicateFeatureDistance: Float
    /// 查找相似：整图特征欧氏距离（L2）上限。
    public var similarSearchDistance: Float

    public static let burstRange: ClosedRange<Double> = 0.08...0.60
    public static let hammingRange: ClosedRange<Int> = 0...12
    public static let grayRange: ClosedRange<Double> = 2...48
    public static let featureRange: ClosedRange<Double> = 0.02...0.60
    public static let similarRange: ClosedRange<Double> = 0.05...0.60

    /// 推荐默认：实测真实库里不同场景的同日照片多在 0.16 以上，dHash 4 位以上也很少是同一张；
    /// 这里收紧到保守值，优先避免把不相干的照片并成一组。
    public static let standard = CleanupThresholds(
        burstFeatureDistance: 0.30,
        duplicateHamming: 3,
        duplicateGrayLimit: 12,
        duplicateFeatureDistance: 0.12,
        similarSearchDistance: 0.30)

    /// 严格：只合并几乎一样的画面。
    public static let strict = CleanupThresholds(
        burstFeatureDistance: 0.20,
        duplicateHamming: 1,
        duplicateGrayLimit: 6,
        duplicateFeatureDistance: 0.05,
        similarSearchDistance: 0.20)

    /// 宽松：早期偏松的设置，误判风险高，只在确认需要更多候选时使用。
    public static let relaxed = CleanupThresholds(
        burstFeatureDistance: 0.45,
        duplicateHamming: 6,
        duplicateGrayLimit: 24,
        duplicateFeatureDistance: 0.25,
        similarSearchDistance: 0.45)

    public init(burstFeatureDistance: Float = 0.30,
                duplicateHamming: Int = 3,
                duplicateGrayLimit: Double = 12,
                duplicateFeatureDistance: Float = 0.12,
                similarSearchDistance: Float = 0.30) {
        self.burstFeatureDistance = burstFeatureDistance
        self.duplicateHamming = duplicateHamming
        self.duplicateGrayLimit = duplicateGrayLimit
        self.duplicateFeatureDistance = duplicateFeatureDistance
        self.similarSearchDistance = similarSearchDistance
    }

    /// 把越界值钳回可用范围：设置页、偏好读取与引擎入口共用同一套边界。
    public func clamped() -> CleanupThresholds {
        func clamp(_ value: Float, _ range: ClosedRange<Double>) -> Float {
            Float(min(max(Double(value), range.lowerBound), range.upperBound))
        }
        return CleanupThresholds(
            burstFeatureDistance: clamp(burstFeatureDistance, Self.burstRange),
            duplicateHamming: min(max(duplicateHamming, Self.hammingRange.lowerBound),
                                  Self.hammingRange.upperBound),
            duplicateGrayLimit: min(max(duplicateGrayLimit, Self.grayRange.lowerBound),
                                    Self.grayRange.upperBound),
            duplicateFeatureDistance: clamp(duplicateFeatureDistance, Self.featureRange),
            similarSearchDistance: clamp(similarSearchDistance, Self.similarRange))
    }

    /// 浮点阈值比较：偏好设置读写经过 UserDefaults / JSON 往返，留一点容差。
    public func matches(_ other: CleanupThresholds) -> Bool {
        duplicateHamming == other.duplicateHamming
            && abs(Double(burstFeatureDistance - other.burstFeatureDistance)) < 0.00005
            && abs(duplicateGrayLimit - other.duplicateGrayLimit) < 0.00005
            && abs(Double(duplicateFeatureDistance - other.duplicateFeatureDistance)) < 0.00005
            && abs(Double(similarSearchDistance - other.similarSearchDistance)) < 0.00005
    }
}
