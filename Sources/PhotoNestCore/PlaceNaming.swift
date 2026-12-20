import Foundation

/// 把逆地理结果拼成可分组、可搜索的地名。
/// 层级从大到小：国家 · 省/州 · 城市；缺少城市时退回下级行政区，重复项只保留一次。
public enum PlaceNaming {
    public static func compose(country: String?,
                               administrativeArea: String?,
                               subAdministrativeArea: String?,
                               locality: String?) -> String? {
        var parts: [String] = []

        func append(_ raw: String?) {
            guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return }
            let duplicated = parts.contains {
                $0.compare(value, options: .caseInsensitive) == .orderedSame
            }
            guard !duplicated else { return }
            parts.append(value)
        }

        append(country)
        append(administrativeArea)
        // 有城市名时不再塞县/区级行政区，避免分组被切得太碎；没有城市时用它兜底。
        if locality?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            append(subAdministrativeArea)
        }
        append(locality)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
