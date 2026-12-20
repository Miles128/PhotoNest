import Foundation

/// 标签来源。手动标签在重跑规则时不会被覆盖或删除。
public enum TagSource: String, Codable, Sendable {
    case manual
    case rule
}

/// 规则条件可以作用的字段。
public enum RuleField: String, Codable, CaseIterable, Identifiable, Sendable {
    case path
    case fileName
    case fileExtension
    case camera
    case lens
    case iso
    case aperture
    case focalLength
    case takenAt
    case timeOfDay
    case fileSize
    case width
    case height
    case aspectRatio
    case gps
    case favorite
    case album
    case content
    case faces

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .path: return "路径"
        case .fileName: return "文件名"
        case .fileExtension: return "扩展名"
        case .camera: return "相机"
        case .lens: return "镜头"
        case .iso: return "ISO"
        case .aperture: return "光圈"
        case .focalLength: return "焦距"
        case .takenAt: return "拍摄日期"
        case .timeOfDay: return "拍摄时段"
        case .fileSize: return "文件大小"
        case .width: return "宽度"
        case .height: return "高度"
        case .aspectRatio: return "宽高比"
        case .gps: return "GPS 半径"
        case .favorite: return "收藏"
        case .album: return "相册"
        case .content: return "画面内容"
        case .faces: return "人脸数"
        }
    }

    /// 用文字匹配的字段。
    public var isText: Bool {
        switch self {
        case .path, .fileName, .fileExtension, .camera, .lens, .album, .content: return true
        default: return false
        }
    }

    public var allowsRegex: Bool {
        switch self {
        case .path, .fileName, .camera, .lens, .album, .content: return true
        default: return false
        }
    }

    public var isNumeric: Bool {
        switch self {
        case .iso, .aperture, .focalLength, .fileSize, .width, .height, .aspectRatio, .faces:
            return true
        default: return false
        }
    }

    public var unit: String {
        switch self {
        case .aperture: return "f/"
        case .focalLength: return "mm"
        case .fileSize: return "MB"
        case .width, .height: return "px"
        default: return ""
        }
    }

    public var placeholder: String {
        switch self {
        case .path: return "例如 /Volumes/旅行"
        case .fileName: return "例如 IMG_"
        case .fileExtension: return "jpg, heic"
        case .camera: return "例如 X-T5"
        case .lens: return "例如 35mm"
        case .album: return "例如 旅行"
        case .content: return "例如 海滩、宠物"
        default: return ""
        }
    }
}

/// 单个条件。只使用和字段相关的那几个值，其余保持 nil / 空。
public struct RuleCondition: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var field: RuleField
    /// 文字匹配用的内容（扩展名为逗号分隔的列表）。
    public var text: String
    /// 文字匹配是否按正则处理。
    public var usesRegex: Bool
    /// 数值区间 / 拍摄日期区间的上下界（日期存 timeIntervalSince1970）。
    public var minValue: Double?
    public var maxValue: Double?
    /// 一天内的时段（0–23 时），start > end 时跨过午夜。
    public var startHour: Int?
    public var endHour: Int?
    /// GPS 圆心与半径。
    public var latitude: Double?
    public var longitude: Double?
    public var radiusKm: Double?
    /// 布尔条件（目前只有"收藏"）用。
    public var flag: Bool?

    public init(field: RuleField) {
        self.id = UUID()
        self.field = field
        self.text = ""
        self.usesRegex = false
        self.minValue = nil
        self.maxValue = nil
        self.startHour = nil
        self.endHour = nil
        self.latitude = nil
        self.longitude = nil
        self.radiusKm = nil
        self.flag = nil

        switch field {
        case .takenAt:
            self.minValue = Calendar.current.date(from: DateComponents(year: 2000, month: 1, day: 1))?
                .timeIntervalSince1970
            self.maxValue = Date().timeIntervalSince1970
        case .timeOfDay:
            self.startHour = 20
            self.endHour = 5
        case .gps:
            self.radiusKm = 1
        case .favorite:
            self.flag = true
        default:
            break
        }
    }

    /// 条件是否已经填了有效内容。用于跳过空条件，避免它把结果清零。
    public var isConfigured: Bool {
        if field == .favorite { return flag != nil }
        if field.isText {
            return !text.trimmingCharacters(in: .whitespaces).isEmpty
        }
        switch field {
        case .takenAt:
            return minValue != nil || maxValue != nil
        case .timeOfDay:
            return startHour != nil && endHour != nil
        case .gps:
            return latitude != nil && longitude != nil
        default:
            return minValue != nil || maxValue != nil
        }
    }

    /// 规则列表里显示的一行摘要。
    public var summary: String {
        guard isConfigured else { return "\(field.title)：未设置" }
        if field == .favorite {
            return "收藏：\(flag == true ? "是" : "否")"
        }
        if field == .fileExtension {
            return "扩展名：\(text)"
        }
        if field.isText {
            let prefix = usesRegex ? "匹配正则" : "包含"
            return "\(field.title)\(prefix)「\(text)」"
        }
        switch field {
        case .takenAt:
            let from = minValue.map { Fmt.dayText(Date(timeIntervalSince1970: $0)) } ?? "最早"
            let to = maxValue.map { Fmt.dayText(Date(timeIntervalSince1970: $0)) } ?? "最晚"
            return "拍摄日期：\(from) – \(to)"
        case .timeOfDay:
            return String(format: "拍摄时段：%02d:00 – %02d:00", startHour ?? 0, endHour ?? 23)
        case .gps:
            return String(format: "GPS：%.4f, %.4f 半径 %.1f km",
                          latitude ?? 0, longitude ?? 0, radiusKm ?? 1)
        default:
            let min = minValue.map { trimNumber($0) } ?? "不限"
            let max = maxValue.map { trimNumber($0) } ?? "不限"
            return "\(field.title)：\(unitPrefix)\(min) – \(max)"
        }
    }

    private var unitPrefix: String {
        field.unit.isEmpty ? "" : "\(field.unit) "
    }

    private func trimNumber(_ value: Double) -> String {
        value == value.rounded() ? String(format: "%.0f", value) : String(format: "%.1f", value)
    }
}

/// 一条标签规则。条件之间按 matchAll 决定 AND / OR。
public struct PhotoRule: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var enabled: Bool
    /// true = 满足全部条件；false = 满足任一条件。
    public var matchAll: Bool
    public var conditions: [RuleCondition]
    /// 命中后要加的标签（按名称，不存在时自动创建）。
    public var tagNames: [String]
    /// 命中后要写进去的评分，nil 表示不改评分。
    public var rating: Int?

    public init(name: String = "新规则") {
        self.id = UUID().uuidString
        self.name = name
        self.enabled = true
        self.matchAll = true
        self.conditions = []
        self.tagNames = []
        self.rating = nil
    }

    public var actionSummary: String {
        var parts: [String] = []
        if !tagNames.isEmpty { parts.append("加标签：" + tagNames.joined(separator: "、")) }
        if let rating { parts.append("评分 \(rating) 星") }
        return parts.isEmpty ? "还没有动作" : parts.joined(separator: "，")
    }
}

/// 对内存中的照片列表求值，不打数据库。
public enum RuleEngine {
    /// 规则命中的照片 id。enabled 为 false 的规则也能求值，供编辑器预览。
    public static func matchedIDs(for rule: PhotoRule, in assets: [PhotoAsset]) -> Set<Int64> {
        var result = Set<Int64>()
        let active = rule.conditions.filter(\.isConfigured)
        guard !active.isEmpty else { return result }

        for asset in assets where matches(asset: asset, conditions: active, matchAll: rule.matchAll) {
            result.insert(asset.id)
        }
        return result
    }

    public static func matches(asset: PhotoAsset,
                               conditions: [RuleCondition],
                               matchAll: Bool) -> Bool {
        if conditions.isEmpty { return false }
        if matchAll {
            return conditions.allSatisfy { matches(asset: asset, condition: $0) }
        }
        return conditions.contains { matches(asset: asset, condition: $0) }
    }

    public static func matches(asset: PhotoAsset, condition: RuleCondition) -> Bool {
        guard condition.isConfigured else { return true }

        if condition.field == .fileExtension {
            let wanted = condition.text
                .split(whereSeparator: { $0 == "," || $0 == " " || $0 == "，" })
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                .filter { !$0.isEmpty }
            guard !wanted.isEmpty else { return true }
            return wanted.contains(asset.fileExtension)
        }

        switch condition.field {
        case .path:
            // 照片图库来源的 path 只是占位标识，拿它做路径匹配只会误伤。
            guard !asset.isFromPhotos else { return false }
            return textMatch(asset.path, condition)
        case .album:
            // 归属任一个相册匹配就算命中。
            return asset.albumNames.contains { textMatch($0, condition) }
        case .content:
            // 内容标签来自本地图像识别；画面描述来自本机模型，两个都算「内容」。
            // 还没识别过的照片不参与匹配。
            return asset.visionLabels.contains { textMatch($0, condition) }
                || (asset.caption.map { textMatch($0, condition) } ?? false)
        case .fileName:
            return textMatch(asset.fileName, condition)
        case .camera:
            guard let camera = asset.camera else { return false }
            return textMatch(camera, condition)
        case .lens:
            guard let lens = asset.lens else { return false }
            return textMatch(lens, condition)
        case .iso:
            return inRange(asset.iso.map(Double.init), condition)
        case .aperture:
            return inRange(asset.fNumber, condition)
        case .focalLength:
            return inRange(asset.focalLength, condition)
        case .fileSize:
            return inRange(Double(asset.fileSize) / 1_048_576, condition)
        case .width:
            return inRange(Double(asset.width), condition)
        case .height:
            return inRange(Double(asset.height), condition)
        case .aspectRatio:
            return inRange(asset.aspectRatio, condition)
        case .takenAt:
            let stamp = (asset.takenAt ?? asset.mtime).timeIntervalSince1970
            if let min = condition.minValue, stamp < min { return false }
            if let max = condition.maxValue, stamp > max + 86_399 { return false }
            return true
        case .timeOfDay:
            let hour = Calendar.current.component(.hour, from: asset.takenAt ?? asset.mtime)
            let start = condition.startHour ?? 0
            let end = condition.endHour ?? 23
            return start <= end ? (hour >= start && hour <= end) : (hour >= start || hour <= end)
        case .gps:
            guard let lat = asset.gpsLat, let lon = asset.gpsLon,
                  let centerLat = condition.latitude, let centerLon = condition.longitude
            else { return false }
            let radius = condition.radiusKm ?? 1
            return distanceKm(lat1: lat, lon1: lon, lat2: centerLat, lon2: centerLon) <= radius
        case .favorite:
            return asset.favorite == (condition.flag ?? true)
        case .faces:
            // 还没识别过人脸的相机不参与匹配。
            return inRange(asset.faceCount.map(Double.init), condition)
        default:
            return true
        }
    }

    private static func textMatch(_ haystack: String, _ condition: RuleCondition) -> Bool {
        let needle = condition.text.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return true }
        if condition.usesRegex {
            return haystack.range(of: needle,
                                  options: [.regularExpression, .caseInsensitive]) != nil
        }
        return haystack.localizedCaseInsensitiveContains(needle)
    }

    private static func inRange(_ value: Double?, _ condition: RuleCondition) -> Bool {
        guard condition.minValue != nil || condition.maxValue != nil else { return true }
        guard let value else { return false }
        if let min = condition.minValue, value < min { return false }
        if let max = condition.maxValue, value > max { return false }
        return true
    }

    /// 球面距离（km），对照片场景的几百米到几公里足够精确。
    private static func distanceKm(lat1: Double, lon1: Double,
                                   lat2: Double, lon2: Double) -> Double {
        let radius = 6_371.0
        let dLat = (lat2 - lat1) * .pi / 180
        let dLon = (lon2 - lon1) * .pi / 180
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180) * cos(lat2 * .pi / 180) * sin(dLon / 2) * sin(dLon / 2)
        return radius * 2 * atan2(sqrt(a), sqrt(1 - a))
    }
}
