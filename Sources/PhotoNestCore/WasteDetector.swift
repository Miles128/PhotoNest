import Foundation

/// 疑似废片的判据类别。每一条判据都能用一句话讲清，界面逐条列给用户看。
public enum WasteKind: String, CaseIterable, Identifiable, Sendable {
    case screenshot
    case tiny
    case textShot
    case lowInfo
    case blur
    case plain

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .screenshot: return "截图"
        case .tiny: return "极小图"
        case .textShot: return "文字截图"
        case .lowInfo: return "低信息"
        case .blur: return "模糊"
        case .plain: return "纯色"
        }
    }

    public var symbol: String {
        switch self {
        case .screenshot: return "camera.viewfinder"
        case .tiny: return "arrow.down.right.and.arrow.up.left"
        case .textShot: return "doc.text.magnifyingglass"
        case .lowInfo: return "circle.dashed"
        case .blur: return "wind"
        case .plain: return "paintpalette"
        }
    }
}

/// 一张候选废片：照片本体 + 命中的判据 + 人话原因。
public struct WasteCandidate: Identifiable, Sendable {
    public let asset: PhotoAsset
    public let kinds: Set<WasteKind>
    public let reasons: [String]

    public var id: Int64 { asset.id }
}

/// 用可解释的本地规则找疑似废片。只给建议，不做任何文件操作。
public enum WasteDetector {
    /// 命中越多越靠前；同分时小文件优先，清理收益更直观。
    public static func detect(in assets: [PhotoAsset]) -> [WasteCandidate] {
        assets.compactMap { candidate(for: $0) }.sorted {
            if $0.kinds.count != $1.kinds.count { return $0.kinds.count > $1.kinds.count }
            if $0.asset.fileSize != $1.asset.fileSize { return $0.asset.fileSize < $1.asset.fileSize }
            return $0.asset.displayDate > $1.asset.displayDate
        }
    }

    /// 截图判据：文件名像截屏，或分辨率正好是常见屏幕尺寸。
    /// 「截图信息」面板复用这里，避免两处阈值漂移。
    public static func isScreenshot(_ asset: PhotoAsset) -> Bool {
        let lower = asset.fileName.lowercased()
        let nameHit = screenshotNameHints.contains { lower.contains($0) }
        let sizeHit = screenshotResolutions.contains(PixelPair(width: asset.width, height: asset.height))
        return nameHit || sizeHit
    }

    public static func candidate(for asset: PhotoAsset) -> WasteCandidate? {
        var kinds = Set<WasteKind>()
        var reasons: [String] = []

        // 1. 截图：文件名像截屏，或分辨率正好是常见屏幕尺寸。
        let lower = asset.fileName.lowercased()
        let nameHit = screenshotNameHints.contains { lower.contains($0) }
        let sizeHit = screenshotResolutions.contains(PixelPair(width: asset.width, height: asset.height))
        if nameHit || sizeHit {
            kinds.insert(.screenshot)
            if nameHit { reasons.append("文件名像截图") }
            if sizeHit { reasons.append("\(asset.pixelText) 是常见屏幕分辨率") }
        }

        // 2. 极小图：长边不到 400px，或文件不到 50KB。
        //    照片图库的记录 fileSize 可能为 0，不能当成"空文件"处理。
        if asset.fileSize > 0, asset.fileSize < 50_000 {
            kinds.insert(.tiny)
            reasons.append("文件只有 \(Fmt.bytes(asset.fileSize))")
        }
        if asset.width > 0, asset.height > 0, max(asset.width, asset.height) < 400 {
            kinds.insert(.tiny)
            reasons.append("长边只有 \(max(asset.width, asset.height))px")
        }

        // 3. 文字截图：认出大段文字，同时认不出画面内容。
        let textLength = asset.ocrText?.count ?? 0
        if textLength >= 200, asset.didClassify, asset.visionLabels.isEmpty {
            kinds.insert(.textShot)
            reasons.append("认出 \(textLength) 字文字，认不出画面内容")
        }

        // 4. 低信息：识别过但没有内容标签、没有文字、美学分也很低的小图。
        let hasText = !(asset.ocrText?.isEmpty ?? true)
        if asset.didClassify, asset.visionLabels.isEmpty, !hasText,
           let score = asset.aestheticScore, score < 0.2,
           asset.fileSize > 0, asset.fileSize < 1_500_000 {
            kinds.insert(.lowInfo)
            reasons.append(String(format: "认不出内容，美学分 %.2f", score))
        }

        // 5. 模糊 / 纯色：来自本地清晰度评估（平均梯度与边缘占比）。
        //    阈值用样片校准过：正常照片清晰度约 0.07–0.10，重度模糊约 0.03–0.05。
        if let quality = asset.imageQuality {
            if quality.edgeDensity < 0.005, quality.sharpness < 0.005 {
                kinds.insert(.plain)
                reasons.append(String(format: "几乎没有边缘细节（边缘占比 %.2f%%）",
                                      quality.edgeDensity * 100))
            } else if quality.sharpness < 0.055 {
                kinds.insert(.blur)
                reasons.append(String(format: "画面偏模糊（清晰度 %.3f，正常约 0.07 以上）",
                                      quality.sharpness))
            }
        }

        guard !kinds.isEmpty else { return nil }
        return WasteCandidate(asset: asset, kinds: kinds, reasons: reasons)
    }

    // MARK: - 判据数据

    private struct PixelPair: Hashable {
        let width: Int
        let height: Int
    }

    private static let screenshotNameHints = ["截屏", "截图", "屏幕快照", "screenshot", "screen shot", "screen_capture"]

    /// 常见屏幕分辨率（手机与 Mac），横竖都算。刻意不收相机常见的 4:3、3:2 尺寸。
    private static let screenshotResolutions: Set<PixelPair> = {
        let sizes: [(Int, Int)] = [
            // iPhone
            (750, 1334), (828, 1792), (1080, 1920), (1080, 2340), (1080, 2400),
            (1125, 2436), (1170, 2532), (1179, 2556), (1242, 2208), (1242, 2688),
            (1284, 2778), (1290, 2796), (1320, 2868), (1440, 2560), (1440, 3200),
            // Mac 内置屏与外接屏
            (1280, 800), (1440, 900), (1512, 982), (1680, 1050), (1728, 1117),
            (1920, 1080), (1920, 1200), (2560, 1440), (2560, 1600), (2560, 1664),
            (2880, 1800), (3024, 1964), (3456, 2234), (3840, 2160), (5120, 2880),
        ]
        var set = Set<PixelPair>()
        for (width, height) in sizes {
            set.insert(PixelPair(width: width, height: height))
            set.insert(PixelPair(width: height, height: width))
        }
        return set
    }()
}
