import Foundation
import NaturalLanguage

// MARK: - 候选

/// 一张参与问答的候选照片。`path` 只用于本地展示，绝不会进入发给远端模型的文本。
public struct LibraryCandidate: Sendable {
    public let assetID: Int64
    /// 给大模型看的短编号（P1…P24），比 id 或文件名更适合在回答里引用。
    public var label: String
    public let caption: String?
    public let date: Date?
    /// 「横」「竖」「方」。
    public let orientation: String
    public let labels: [String]
    public let people: [String]
    public let ocr: String?
    public let score: Int
    public let path: String
    public let isFromPhotos: Bool
    /// 逆地理得到的「国家 · 省/州 · 城市」；没有 GPS 或还没反查到时为 nil。
    public let place: String?

    public init(assetID: Int64, label: String, caption: String?, date: Date?,
                orientation: String, labels: [String], people: [String],
                ocr: String?, score: Int, path: String, isFromPhotos: Bool,
                place: String? = nil) {
        self.assetID = assetID
        self.label = label
        self.caption = caption
        self.date = date
        self.orientation = orientation
        self.labels = labels
        self.people = people
        self.ocr = ocr
        self.score = score
        self.path = path
        self.isFromPhotos = isFromPhotos
        self.place = place
    }
}

// MARK: - 检索

/// 纯本地检索：只读索引里已有的字段，不联网、不写库。
/// 5000 张量级按词命中打分，跑一次是毫秒级，够问答链路反复调用。
public enum LibrarySearch {
    /// 候选上限。再多的候选会把提示词撑大，模型也更爱忽略后半段。
    public static let candidateLimit = 24

    public static func search(query: String, assets: [PhotoAsset],
                              peopleByAsset: [Int64: [String]],
                              placesByAsset: [Int64: String] = [:],
                              limit: Int = candidateLimit) -> [LibraryCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = keywords(in: trimmed)
        let range = dateRange(for: trimmed)

        if tokens.isEmpty {
            // 空查询或只有时间词：没有可匹配的词，只按区间过滤（有的话）和时间倒序。
            var list = assets
            if let range { list = list.filter { range.contains($0.displayDate) } }
            let picked = list
                .sorted { $0.displayDate > $1.displayDate }
                .prefix(max(0, limit))
            return labeled(picked.map {
                make($0, score: 0, people: peopleByAsset[$0.id] ?? [],
                     place: placesByAsset[$0.id])
            })
        }

        var scored: [(asset: PhotoAsset, score: Int)] = []
        for asset in assets {
            if let range, !range.contains(asset.displayDate) { continue }
            let score = Self.score(asset: asset, tokens: tokens, fullQuery: trimmed,
                                   people: peopleByAsset[asset.id] ?? [],
                                   place: placesByAsset[asset.id])
            guard score > 0 else { continue }
            scored.append((asset, score))
        }

        // 分数相同的按时间新的在前：同一组描述词里，最近的照片通常更可能是用户要找的。
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.asset.displayDate > rhs.asset.displayDate
        }
        let picked = scored.prefix(max(0, limit))
        return labeled(picked.map {
            make($0.asset, score: $0.score, people: peopleByAsset[$0.asset.id] ?? [],
                 place: placesByAsset[$0.asset.id])
        })
    }

    /// 人物索引：把「人物 id → 照片集合」摊平成「照片 → 人物名」，检索时直接查。
    /// 没命名的人物不参与匹配，避免用空名字把所有照片都算命中。
    public static func peopleIndex(people: [Person],
                                   assetIDs: [Int64: Set<Int64>]) -> [Int64: [String]] {
        var names: [Int64: String] = [:]
        for person in people {
            let name = person.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            names[person.id] = name
        }
        guard !names.isEmpty else { return [:] }

        var out: [Int64: [String]] = [:]
        for (personID, ids) in assetIDs {
            guard let name = names[personID] else { continue }
            for id in ids { out[id, default: []].append(name) }
        }
        return out
    }

    /// 给大模型看的紧凑文本。每行一张，描述截断、总长封顶，
    /// 避免候选一多就把提示词推到几万 token。
    public static func describeCandidates(_ candidates: [LibraryCandidate]) -> String {
        var lines: [String] = []
        var total = 0
        for candidate in candidates {
            var parts: [String] = [candidate.label, dateText(candidate.date), candidate.orientation]
            if let place = candidate.place, !place.isEmpty { parts.append(place) }
            if !candidate.people.isEmpty { parts.append("\(candidate.people.count)人") }
            if let caption = trimmedText(candidate.caption, limit: 60) {
                parts.append(caption)
            }
            if !candidate.labels.isEmpty {
                parts.append("标签: " + candidate.labels.prefix(4).joined(separator: "、"))
            }
            if !candidate.people.isEmpty {
                parts.append("人物: " + anonymized(candidate.people).joined(separator: "、"))
            }
            let line = parts.joined(separator: " | ")
            if total + line.count > 4000 { break }
            lines.append(line)
            total += line.count + 1
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 打分

    private static func score(asset: PhotoAsset, tokens: [String], fullQuery: String,
                              people: [String], place: String?) -> Int {
        var score = 0
        let caption = asset.caption?.lowercased()
        let ocr = asset.ocrText?.lowercased()
        let fileName = asset.fileName.lowercased()
        let albums = asset.albumNames.map { $0.lowercased() }
        let labels = asset.visionLabels.map { $0.lowercased() }
        let peopleText = people.map { $0.lowercased() }
        let placeText = place?.lowercased()

        for token in tokens {
            if caption?.contains(token) == true { score += 3 }
            if ocr?.contains(token) == true { score += 2 }
            if labels.contains(where: { $0.contains(token) }) { score += 2 }
            if peopleText.contains(where: { $0.contains(token) }) { score += 3 }
            if albums.contains(where: { $0.contains(token) }) { score += 1 }
            if fileName.contains(token) { score += 1 }
            if placeText?.contains(token) == true { score += 4 }
        }

        // 整句命中说明这条描述比拆词命中更贴题，给一档额外加权。
        let whole = fullQuery.lowercased()
        if whole.count > 1, caption?.contains(whole) == true { score += 2 }
        else if whole.count > 1, ocr?.contains(whole) == true { score += 2 }
        else if whole.count > 1, placeText?.contains(whole) == true { score += 2 }
        return score
    }

    // MARK: - 分词

    /// 中文走 NLTokenizer 的按词切分，英文按空格与标点。
    /// 去掉单字标点、常见虚词和时间词：时间词只用来筛日期区间，不参与文字匹配。
    private static func keywords(in query: String) -> [String] {
        guard !query.isEmpty else { return [] }
        var tokens: [String] = []
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = query
        tokenizer.enumerateTokens(in: query.startIndex..<query.endIndex) { range, _ in
            let token = String(query[range]).lowercased()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty { tokens.append(token) }
            return true
        }

        let filtered = tokens.filter { token in
            guard token.count > 1 else { return false }
            guard !stopWords.contains(token) else { return false }
            return !timeWords.contains(where: { token.contains($0) })
        }
        return Array(Set(filtered)).sorted()
    }

    /// 这些词几乎每句都有，参与打分只会把无关照片抬上来。
    private static let stopWords: Set<String> = [
        "照片", "图片", "相片", "哪些", "哪几张", "哪张", "帮我", "给我", "所有", "一些",
        "一张", "几张", "这个", "那个", "可以", "一下", "的是", "有没有",
    ]

    private static let timeWords = [
        "今天", "昨天", "前天", "本周", "这周", "上周", "上星期", "这星期",
        "这个月", "本月", "上个月", "上月",
        "今年", "去年", "前年", "春天", "春季", "夏天", "夏季", "秋天", "秋季", "冬天", "冬季",
    ]

    // MARK: - 时间

    /// 时间词只做区间过滤，不做模糊降权：用户说「去年」就是不想看到别的年份。
    private static func dateRange(for query: String, now: Date = Date()) -> ClosedRange<Date>? {
        guard !query.isEmpty else { return nil }
        let calendar = Calendar.current

        if let range = relativeRange(for: query, now: now, calendar: calendar) { return range }

        var yearOffset: Int?
        if query.contains("前年") { yearOffset = -2 }
        else if query.contains("去年") { yearOffset = -1 }
        else if query.contains("今年") { yearOffset = 0 }

        let season: (start: Int, end: Int, endYearShift: Int)?
        if query.contains("春天") || query.contains("春季") { season = (3, 5, 0) }
        else if query.contains("夏天") || query.contains("夏季") { season = (6, 8, 0) }
        else if query.contains("秋天") || query.contains("秋季") { season = (9, 11, 0) }
        else if query.contains("冬天") || query.contains("冬季") { season = (12, 2, 1) }
        else { season = nil }

        let currentYear = calendar.component(.year, from: now)

        if let season {
            var year = currentYear + (yearOffset ?? 0)
            func bounds(_ year: Int) -> ClosedRange<Date>? {
                guard let start = calendar.date(from: DateComponents(year: year, month: season.start, day: 1)),
                      let endMonthStart = calendar.date(from: DateComponents(year: year + season.endYearShift,
                                                                           month: season.end, day: 1)),
                      let end = calendar.date(byAdding: DateComponents(month: 1, day: -1), to: endMonthStart)
                else { return nil }
                return start...end
            }
            var range = bounds(year)
            // 没写年份的「冬天」在年初问时指的是上一个冬天，不能落到还没来的日子上。
            if yearOffset == nil, let current = range, current.lowerBound > now {
                year -= 1
                range = bounds(year)
            }
            return range
        }

        if let yearOffset {
            let year = currentYear + yearOffset
            guard let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1)),
                  let end = calendar.date(from: DateComponents(year: year, month: 12, day: 31))
            else { return nil }
            return start...end
        }
        return nil
    }

    private static func relativeRange(for query: String, now: Date,
                                      calendar: Calendar) -> ClosedRange<Date>? {
        func day(_ offset: Int) -> ClosedRange<Date>? {
            guard let date = calendar.date(byAdding: .day, value: offset, to: now) else { return nil }
            let start = calendar.startOfDay(for: date)
            guard let end = calendar.date(byAdding: DateComponents(day: 1, second: -1), to: start)
            else { return nil }
            return start...end
        }

        if query.contains("今天") { return day(0) }
        if query.contains("昨天") { return day(-1) }
        if query.contains("前天") { return day(-2) }

        if query.contains("上周") || query.contains("上星期") {
            guard let start = calendar.dateInterval(of: .weekOfYear, for: now)?.start,
                  let lastWeek = calendar.date(byAdding: .weekOfYear, value: -1, to: start),
                  let end = calendar.date(byAdding: DateComponents(day: 7, second: -1), to: lastWeek)
            else { return nil }
            return lastWeek...end
        }
        if query.contains("本周") || query.contains("这周") || query.contains("这星期") {
            guard let interval = calendar.dateInterval(of: .weekOfYear, for: now) else { return nil }
            let end = interval.end.addingTimeInterval(-1)
            return interval.start...end
        }

        let monthInterval: (DateInterval?) -> ClosedRange<Date>? = { interval in
            guard let interval else { return nil }
            return interval.start...interval.end.addingTimeInterval(-1)
        }
        if query.contains("上个月") || query.contains("上月") {
            guard let thisMonth = calendar.dateInterval(of: .month, for: now),
                  let lastMonthStart = calendar.date(byAdding: .month, value: -1, to: thisMonth.start)
            else { return nil }
            return monthInterval(calendar.dateInterval(of: .month, for: lastMonthStart))
        }
        if query.contains("这个月") || query.contains("本月") {
            return monthInterval(calendar.dateInterval(of: .month, for: now))
        }
        return nil
    }

    // MARK: - 组装

    private static func make(_ asset: PhotoAsset, score: Int,
                             people: [String], place: String?) -> LibraryCandidate {
        LibraryCandidate(assetID: asset.id,
                         label: "",
                         caption: asset.caption,
                         date: asset.takenAt ?? asset.mtime,
                         orientation: orientation(of: asset),
                         labels: asset.visionLabels,
                         people: people,
                         ocr: asset.ocrText,
                         score: score,
                         path: asset.path,
                         isFromPhotos: asset.isFromPhotos,
                         place: place)
    }

    private static func orientation(of asset: PhotoAsset) -> String {
        guard asset.width > 0, asset.height > 0 else { return "方" }
        if asset.width > asset.height { return "横" }
        if asset.height > asset.width { return "竖" }
        return "方"
    }

    private static func labeled(_ candidates: [LibraryCandidate]) -> [LibraryCandidate] {
        candidates.enumerated().map { index, candidate in
            var copy = candidate
            copy.label = "P\(index + 1)"
            return copy
        }
    }

    private static func trimmedText(_ text: String?, limit: Int) -> String? {
        guard let text else { return nil }
        let line = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }

    /// 人物真名不出本机：发给远端模型时统一换成「人物A、人物B」。
    private static func anonymized(_ names: [String]) -> [String] {
        names.enumerated().map { index, _ in
            let letter = index < 26
                ? String(UnicodeScalar(UInt8(65 + index)))
                : "\(index + 1)"
            return "人物\(letter)"
        }
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static func dateText(_ date: Date?) -> String {
        guard let date else { return "无日期" }
        return dayFormatter.string(from: date)
    }
}
