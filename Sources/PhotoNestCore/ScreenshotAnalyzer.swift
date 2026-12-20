import Foundation

/// 截图的常见类型。一张截图可以同时属于多个类型（比如微信里的快递通知）。
public enum ScreenshotCategory: String, CaseIterable, Identifiable, Sendable {
    case chat
    case express
    case pickup
    case qr
    case verification
    case payment
    case article
    case map
    case other

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .chat: return "聊天记录"
        case .express: return "快递物流"
        case .pickup: return "取件码"
        case .qr: return "二维码"
        case .verification: return "验证码"
        case .payment: return "支付账单"
        case .article: return "网页文章"
        case .map: return "地图出行"
        case .other: return "其他截图"
        }
    }

    public var symbol: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right"
        case .express: return "shippingbox"
        case .pickup: return "shippingbox"
        case .qr: return "qrcode"
        case .verification: return "number.square"
        case .payment: return "creditcard"
        case .article: return "doc.richtext"
        case .map: return "map"
        case .other: return "camera.viewfinder"
        }
    }
}

/// 从截图文字里抽出来的可复制信息类别。
public enum ScreenshotCodeKind: String, CaseIterable, Sendable {
    case pickup
    case tracking
    case qr
    case verification
    case phone
    case amount
    case link

    public var title: String {
        switch self {
        case .pickup: return "取件码"
        case .tracking: return "快递单号"
        case .qr: return "二维码"
        case .verification: return "验证码"
        case .phone: return "手机号"
        case .amount: return "金额"
        case .link: return "链接"
        }
    }

    public var symbol: String {
        switch self {
        case .pickup: return "shippingbox"
        case .tracking: return "shippingbox.fill"
        case .qr: return "qrcode"
        case .verification: return "number.square"
        case .phone: return "phone"
        case .amount: return "yensign.circle"
        case .link: return "link"
        }
    }
}

/// 一条可以点一下复制走的信息。
public struct ScreenshotCode: Identifiable, Hashable, Sendable {
    public let kind: ScreenshotCodeKind
    public let value: String
    /// 界面上的说明文字，比如「顺丰」「取件码」。
    public let label: String

    public var id: String { "\(kind.rawValue)|\(value)" }

    public init(kind: ScreenshotCodeKind, value: String, label: String) {
        self.kind = kind
        self.value = value
        self.label = label
    }
}

/// 一张截图的摘要：分类、标题、提取到的号码，以及识别出的二维码内容。
public struct ScreenshotInfo: Identifiable, Sendable {
    public let asset: PhotoAsset
    public let categories: Set<ScreenshotCategory>
    public let title: String
    public let codes: [ScreenshotCode]
    /// 图里识别到的二维码 / 条形码内容；空数组表示没有或还没扫。
    public let barcodes: [String]

    public var id: Int64 { asset.id }

    public init(asset: PhotoAsset,
                categories: Set<ScreenshotCategory>,
                title: String,
                codes: [ScreenshotCode],
                barcodes: [String] = []) {
        self.asset = asset
        self.categories = categories
        self.title = title
        self.codes = codes
        self.barcodes = barcodes
    }

    /// 分类按固定顺序排，卡片上的小标签不会来回跳。
    public var sortedCategories: [ScreenshotCategory] {
        ScreenshotCategory.allCases.filter { categories.contains($0) }
    }

    public func codes(of kind: ScreenshotCodeKind) -> [ScreenshotCode] {
        codes.filter { $0.kind == kind }
    }
}

/// 用已有的 OCR 结果识别截图类型，并抽出取件码、快递单号、验证码等可以直接复制的信息。
/// 全部在本地计算，只读索引，不加载原图、不联网。
public enum ScreenshotAnalyzer {
    /// 找出所有截图并逐个分析，号码多的排在前面。
    /// `barcodes` 是提前用 Vision 识别出的二维码内容，按资产 id 传入；没有就只按文字分类。
    public static func analyze(in assets: [PhotoAsset],
                               barcodes: [Int64: [String]] = [:]) -> [ScreenshotInfo] {
        assets.compactMap { info(for: $0, barcodes: barcodes[$0.id] ?? []) }.sorted {
            if $0.codes.count != $1.codes.count { return $0.codes.count > $1.codes.count }
            return $0.asset.displayDate > $1.asset.displayDate
        }
    }

    /// 单张分析；不是截图时返回 nil。
    public static func info(for asset: PhotoAsset, barcodes: [String] = []) -> ScreenshotInfo? {
        guard isScreenshot(asset) else { return nil }
        let text = asset.ocrText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let categories = classify(text, barcodes: barcodes)
        var codes = text.isEmpty ? [] : extractCodes(from: text)
        var seen = Set(codes.map(\.value))
        for value in barcodes where seen.insert(value).inserted {
            codes.append(ScreenshotCode(kind: .qr, value: value, label: "二维码"))
        }
        let title = text.isEmpty ? asset.fileName : self.title(from: text)
        return ScreenshotInfo(asset: asset,
                              categories: categories,
                              title: title.isEmpty ? asset.fileName : title,
                              codes: codes,
                              barcodes: barcodes)
    }

    /// 截图判定：文件名 / 常见屏幕分辨率，或「没有相机信息 + OCR 命中多个界面词」。
    /// 后者用来兜住改名过的长截图，普通照片很少同时满足这几个条件。
    public static func isScreenshot(_ asset: PhotoAsset) -> Bool {
        if WasteDetector.isScreenshot(asset) { return true }
        guard asset.camera == nil,
              let text = asset.ocrText, !text.isEmpty,
              let ratio = asset.aspectRatio,
              ratio <= 0.8 || ratio >= 1.2 else { return false }
        var hits = 0
        for hint in uiHints where text.contains(hint) {
            hits += 1
            if hits >= 2 { return true }
        }
        return false
    }

    // MARK: - 分类

    public static func classify(_ text: String, barcodes: [String] = []) -> Set<ScreenshotCategory> {
        var out = Set<ScreenshotCategory>()
        for category in ScreenshotCategory.allCases where category != .other {
            if let strong = strongKeywords[category], strong.contains(where: { text.contains($0) }) {
                out.insert(category)
                continue
            }
            let hits = (keywords[category] ?? []).filter { text.contains($0) }.count
            if hits >= 2 { out.insert(category) }
        }
        // 二维码以图像识别为准：文字里提到「二维码」也算一类，便于筛出来。
        if !barcodes.isEmpty { out.insert(.qr) }
        if out.isEmpty, !text.isEmpty { out.insert(.other) }
        return out
    }

    private static let strongKeywords: [ScreenshotCategory: [String]] = [
        .chat: ["微信", "朋友圈", "公众号", "视频号", "QQ", "短信", "聊天记录"],
        .express: ["快递", "物流", "驿站", "丰巢", "运单"],
        .pickup: ["取件码", "取货码", "提货码", "自提码", "开箱码"],
        .qr: ["二维码", "收款码", "付款码", "条形码", "扫一扫", "小程序码"],
        .verification: ["验证码", "校验码", "动态码"],
        .payment: ["微信支付", "支付宝", "账单", "支付成功", "收款码", "付款码"],
        .article: ["阅读原文"],
        .map: ["导航", "高德地图", "百度地图", "腾讯地图"],
    ]

    private static let keywords: [ScreenshotCategory: [String]] = [
        .chat: ["微信", "朋友圈", "聊天", "群聊", "语音通话", "视频通话", "红包", "转账",
                "服务通知", "订阅号", "公众号", "视频号", "消息免打扰", "拍一拍", "通讯录",
                "短信", "iMessage", "QQ", "撤回", "对方正在输入", "对话", "联系人", "消息"],
        .express: ["快递", "物流", "运单", "包裹", "签收", "派送", "派件", "驿站", "丰巢",
                   "菜鸟", "顺丰", "中通", "圆通", "韵达", "申通", "极兔", "京东物流", "邮政",
                   "发货", "取件"],
        .pickup: ["取件码", "取货码", "提货码", "自提码", "开箱码"],
        .qr: ["二维码", "扫码", "收款码", "付款码", "条形码", "条码", "小程序码"],
        .verification: ["验证码", "校验码", "动态码", "动态密码", "安全码", "确认码"],
        .payment: ["支付", "付款", "收款", "账单", "订单", "余额", "退款", "已支付",
                   "待付款", "交易", "发票", "元"],
        .article: ["阅读", "点赞", "评论", "分享", "收藏", "关注", "转载", "原文", "http"],
        .map: ["导航", "路线", "地图", "公里", "到达", "出发", "步行", "驾车", "打车"],
    ]

    /// 截图界面常见的文字。命中两个以上才认作截图，避免把带文字的普通照片算进来。
    private static let uiHints = [
        "返回", "发送", "取消", "完成", "搜索", "确定", "设置", "相册", "微信", "朋友圈",
        "消息", "通讯录", "发现", "公众号", "订阅号", "服务通知", "扫一扫", "收付款",
        "账单", "订单", "取件码", "验证码", "阅读原文", "点赞", "评论", "分享", "收藏",
        "关注", "导航", "路线", "无线局域网", "蜂窝网络", "电量",
    ]

    // MARK: - 标题

    private static func title(from text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let meaningful = lines.filter { !isNoise($0) }
        let candidate = meaningful.first { $0.count >= 4 && $0.count <= 30 }
            ?? meaningful.first
            ?? lines.first
            ?? ""
        return String(candidate.prefix(36))
    }

    private static let noiseRegex = try! NSRegularExpression(
        pattern: #"^[\d\s:：.,%¥￥+\-–—/()（）\[\]【】|·•*#]+$"#)

    private static let statusWords: Set<String> = [
        "中国移动", "中国联通", "中国电信", "无SIM卡", "无 SIM 卡",
        "5G", "4G", "Wi-Fi", "WIFI", "蓝牙", "电池", "上午", "下午",
    ]

    private static func isNoise(_ line: String) -> Bool {
        if line.count < 2 { return true }
        if statusWords.contains(line) { return true }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        return noiseRegex.firstMatch(in: line, range: range) != nil
    }

    // MARK: - 号码提取

    public static func extractCodes(from text: String) -> [ScreenshotCode] {
        var codes: [ScreenshotCode] = []
        var seen = Set<String>()

        func add(_ kind: ScreenshotCodeKind, _ value: String, label: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let key = "\(kind.rawValue)|\(trimmed)"
            guard seen.insert(key).inserted else { return }
            codes.append(ScreenshotCode(kind: kind, value: trimmed, label: label))
        }

        let condensed = text.replacingOccurrences(of: " ", with: "")
        let lines = condensed.components(separatedBy: .newlines).filter { !$0.isEmpty }

        for (index, line) in lines.enumerated() {
            // 取件码：优先读关键词后面的号码，关键词单独一行时再看下一行。
            if pickupTriggers.contains(where: line.contains) {
                if let value = firstGroup(pickupValueRegex, in: line) {
                    add(.pickup, value, label: "取件码")
                } else if index + 1 < lines.count,
                          let value = firstGroup(pickupBareRegex, in: lines[index + 1]) {
                    add(.pickup, value, label: "取件码")
                }
            }
            if ["驿站", "丰巢", "快递柜"].contains(where: line.contains),
               let value = firstGroup(pickupLooseRegex, in: line) {
                add(.pickup, value, label: "取件码")
            }

            // 运单号：只认「运单号 / 快递单号」这类明确说法，避免把订单号当成快递单号。
            if trackingTriggers.contains(where: line.contains) {
                if let value = firstGroup(trackingContextRegex, in: line) {
                    add(.tracking, value.uppercased(), label: carrierLabel(value))
                } else if index + 1 < lines.count,
                          let value = firstGroup(trackingBareRegex, in: lines[index + 1]) {
                    add(.tracking, value.uppercased(), label: carrierLabel(value))
                }
            }

            // 验证码：带「尾号 / 已发送 / ****」的提示语不算，避免把手机号尾号当成验证码。
            if verificationTriggers.contains(where: line.contains),
               !verificationBlocklist.contains(where: line.contains) {
                if let value = firstGroup(verificationValueRegex, in: line) {
                    add(.verification, value, label: "验证码")
                } else if index + 1 < lines.count,
                          let value = firstGroup(verificationBareRegex, in: lines[index + 1]) {
                    add(.verification, value, label: "验证码")
                }
            }
        }

        // 常见快递公司的单号前缀本身就够明确，整段扫一遍。
        for value in allMatches(trackingPrefixRegex, in: condensed) {
            add(.tracking, value.uppercased(), label: carrierLabel(value))
        }
        for value in allMatches(trackingEMSRegex, in: condensed) {
            add(.tracking, value.uppercased(), label: "邮政")
        }

        for value in allMatches(phoneRegex, in: condensed) {
            add(.phone, value, label: "手机号")
        }
        for value in allMatches(amountYenRegex, in: condensed) {
            add(.amount, "¥\(value)", label: "金额")
        }
        for value in allMatches(amountYuanRegex, in: condensed) {
            add(.amount, "¥\(value)", label: "金额")
        }
        for value in allMatches(linkRegex, in: condensed) {
            add(.link, value, label: "链接")
        }

        // 同类信息留几个就够用，避免一张长截图把卡片撑爆。
        let limits: [ScreenshotCodeKind: Int] = [
            .pickup: 4, .tracking: 4, .verification: 3, .phone: 2, .amount: 3, .link: 3,
        ]
        var output: [ScreenshotCode] = []
        for kind in ScreenshotCodeKind.allCases {
            output.append(contentsOf: codes.filter { $0.kind == kind }.prefix(limits[kind] ?? 3))
        }
        return output
    }

    /// 单号前缀能直接看出是哪家快递。
    private static func carrierLabel(_ code: String) -> String {
        let upper = code.uppercased()
        if upper.hasPrefix("SF") { return "顺丰" }
        if upper.hasPrefix("JD") { return "京东" }
        if upper.hasPrefix("JT") { return "极兔" }
        if upper.hasPrefix("YT") { return "圆通" }
        if upper.hasSuffix("CN"), upper.count >= 10 { return "邮政" }
        return "运单号"
    }

    private static let pickupTriggers = ["取件码", "取货码", "提货码", "自提码", "开箱码", "取件号"]
    private static let trackingTriggers = ["运单号", "快递单号", "物流单号", "运单编号", "物流编号", "快递号码"]
    private static let verificationTriggers = ["验证码", "校验码", "动态码", "动态密码", "安全码", "确认码"]
    private static let verificationBlocklist = ["尾号", "发送至", "已发送", "手机", "****"]

    private static let pickupValueRegex = try! NSRegularExpression(
        pattern: #"(?:取件码|取货码|提货码|自提码|开箱码|取件号)[^0-9A-Za-z]{0,10}([0-9A-Za-z]{1,4}(?:-[0-9A-Za-z]{1,4}){1,3}|[0-9A-Za-z]{4,10})"#,
        options: [.caseInsensitive])
    private static let pickupBareRegex = try! NSRegularExpression(
        pattern: #"^([0-9A-Za-z]{1,4}(?:-[0-9A-Za-z]{1,4}){1,3}|[0-9A-Za-z]{4,10})$"#)
    private static let pickupLooseRegex = try! NSRegularExpression(
        pattern: #"([0-9]{1,3}-[0-9]{1,2}-[0-9]{2,5})"#)

    private static let verificationValueRegex = try! NSRegularExpression(
        pattern: #"(?:验证码|校验码|动态码|动态密码|安全码|确认码)[^0-9A-Za-z]{0,10}([0-9]{4,8}|[A-Za-z0-9]{4,8})"#,
        options: [.caseInsensitive])
    private static let verificationBareRegex = try! NSRegularExpression(
        pattern: #"^([0-9]{4,8}|[A-Za-z0-9]{4,8})$"#)

    private static let trackingContextRegex = try! NSRegularExpression(
        pattern: #"(?:运单号|快递单号|物流单号|运单编号|物流编号|快递号码)[^0-9A-Za-z]{0,10}([0-9A-Za-z]{8,24})"#,
        options: [.caseInsensitive])
    private static let trackingBareRegex = try! NSRegularExpression(
        pattern: #"^([0-9A-Za-z]{8,24})$"#)
    /// 中文紧贴单号时没有 `\b` 词边界（ICU 把汉字当 word 字符），改用 ASCII 字母数字边界。
    private static let trackingPrefixRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])(?:SF|JD|JT|YT)\d{10,16}(?![0-9A-Za-z])"#, options: [.caseInsensitive])
    private static let trackingEMSRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])[A-Z]{2}\d{9}CN(?![0-9A-Za-z])"#, options: [.caseInsensitive])

    private static let phoneRegex = try! NSRegularExpression(
        pattern: #"(?<!\d)1[3-9]\d{9}(?!\d)"#)
    /// 金额支持千分位（¥1,299.00 / 1,299元），并禁止从一长串数字尾部截取。
    private static let amountYenRegex = try! NSRegularExpression(
        pattern: #"[¥￥]\s?((?:\d{1,3}(?:,\d{3})+|\d{1,7})(?:\.\d{1,2})?)(?!\d)"#)
    private static let amountYuanRegex = try! NSRegularExpression(
        pattern: #"(?<![\d,])((?:\d{1,3}(?:,\d{3})+|\d{1,7})(?:\.\d{1,2})?)\s?元"#)
    private static let linkRegex = try! NSRegularExpression(
        pattern: #"(https?://[^\s，。；、）)\]】]+)"#, options: [.caseInsensitive])

    // MARK: - 正则辅助

    private static func firstGroup(_ regex: NSRegularExpression, in text: String) -> String? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let value = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[value])
    }

    private static func allMatches(_ regex: NSRegularExpression, in text: String) -> [String] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            let target = match.numberOfRanges > 1 ? match.range(at: 1) : match.range
            guard let value = Range(target, in: text) else { return nil }
            return String(text[value])
        }
    }
}
