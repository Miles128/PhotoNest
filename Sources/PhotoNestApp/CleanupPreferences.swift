import Foundation
import PhotoNestCore

/// 连拍 / 重复 / 查找相似阈值的唯一读写入口，和设置页共用一套键名。
/// 没保存过的项回落到 `CleanupThresholds.standard`（比早期默认更保守）。
enum CleanupPreferences {
    private enum Keys {
        static let burst = "photonest.cleanup.burstFeatureDistance"
        static let hamming = "photonest.cleanup.duplicateHamming"
        static let gray = "photonest.cleanup.duplicateGrayLimit"
        static let feature = "photonest.cleanup.duplicateFeatureDistance"
        static let similar = "photonest.cleanup.similarSearchDistance"
    }

    static func load() -> CleanupThresholds {
        let defaults = UserDefaults.standard
        let standard = CleanupThresholds.standard
        let thresholds = CleanupThresholds(
            burstFeatureDistance: float(defaults, Keys.burst, fallback: standard.burstFeatureDistance),
            duplicateHamming: int(defaults, Keys.hamming, fallback: standard.duplicateHamming),
            duplicateGrayLimit: double(defaults, Keys.gray, fallback: standard.duplicateGrayLimit),
            duplicateFeatureDistance: float(defaults, Keys.feature, fallback: standard.duplicateFeatureDistance),
            similarSearchDistance: float(defaults, Keys.similar, fallback: standard.similarSearchDistance))
        return thresholds.clamped()
    }

    static func save(_ thresholds: CleanupThresholds) {
        let clamped = thresholds.clamped()
        let defaults = UserDefaults.standard
        defaults.set(Double(clamped.burstFeatureDistance), forKey: Keys.burst)
        defaults.set(clamped.duplicateHamming, forKey: Keys.hamming)
        defaults.set(clamped.duplicateGrayLimit, forKey: Keys.gray)
        defaults.set(Double(clamped.duplicateFeatureDistance), forKey: Keys.feature)
        defaults.set(Double(clamped.similarSearchDistance), forKey: Keys.similar)
    }

    static func reset() {
        let defaults = UserDefaults.standard
        for key in [Keys.burst, Keys.hamming, Keys.gray, Keys.feature, Keys.similar] {
            defaults.removeObject(forKey: key)
        }
    }

    private static func double(_ defaults: UserDefaults, _ key: String, fallback: Double) -> Double {
        guard defaults.object(forKey: key) != nil else { return fallback }
        return defaults.double(forKey: key)
    }

    private static func float(_ defaults: UserDefaults, _ key: String, fallback: Float) -> Float {
        Float(double(defaults, key, fallback: Double(fallback)))
    }

    private static func int(_ defaults: UserDefaults, _ key: String, fallback: Int) -> Int {
        guard defaults.object(forKey: key) != nil else { return fallback }
        return defaults.integer(forKey: key)
    }
}
