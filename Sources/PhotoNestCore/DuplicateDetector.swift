import Foundation
import CoreGraphics
import ImageIO
import CryptoKit

/// 重复的判定层级，从强到弱。
public enum DuplicateMatch: String, Codable, Sendable {
    /// 文件内容完全相同（SHA-256 一致）。
    case exact
    /// 画面近乎相同（dHash 汉明距离 + 灰度缩略图复核）。
    case similar
    /// 系统整图特征相近（需要先建立相似索引）。
    case scene

    public var title: String {
        switch self {
        case .exact: return "完全重复"
        case .similar: return "画面近乎相同"
        case .scene: return "画面相近"
        }
    }

    public var symbol: String {
        switch self {
        case .exact: return "equal.circle"
        case .similar: return "square.on.square"
        case .scene: return "sparkles"
        }
    }

    fileprivate var rank: Int {
        switch self {
        case .exact: return 3
        case .similar: return 2
        case .scene: return 1
        }
    }
}

/// 去重用的轻量指纹：内容哈希 + dHash 感知哈希 + 16×16 灰度缩略图。
/// `signature` 是来源版本（缩略图键），文件变了就重新提取，没变的下次直接复用索引里的结果。
public struct AssetFingerprint: Sendable, Equatable {
    public let assetID: Int64
    public let signature: String
    public let sha256: String?
    public let dhash: UInt64?
    /// 16×16 灰度缩略图（每格一个字节），用来复核 dHash 命中的候选，挡住版式相似的误判。
    public let gray: [UInt8]

    public init(assetID: Int64, signature: String, sha256: String? = nil,
                dhash: UInt64? = nil, gray: [UInt8] = []) {
        self.assetID = assetID
        self.signature = signature
        self.sha256 = sha256
        self.dhash = dhash
        self.gray = gray
    }
}

/// 重复组里的一张照片：照片本体 + 画面质量分 + 归组原因与评分依据。
public struct DuplicateItem: Identifiable, Sendable {
    public let asset: PhotoAsset
    public let score: Double
    /// 与建议保留那张的关系（完全一致 / 画面近乎相同 / 画面相近）。
    public let reason: String
    /// 评分依据：分辨率、美感、清晰度、大小。
    public let detail: String

    public var id: Int64 { asset.id }
}

/// 一组重复照片：`items` 按拍摄时间升序，`best` 是建议保留的那张。
public struct DuplicateGroup: Identifiable, Sendable {
    public let items: [DuplicateItem]
    public let best: DuplicateItem
    /// 组内最强的一条判定依据。
    public let match: DuplicateMatch

    public var id: Int64 { best.id }

    public var others: [DuplicateItem] { items.filter { $0.id != best.id } }

    /// 清掉其余照片能回收的字节数。
    public var reclaimableBytes: Int64 {
        others.reduce(Int64(0)) { $0 + max(0, $1.asset.fileSize) }
    }
}

/// 分组结果落库的快照：只存照片 id、分数与依据，照片本体和缩略图仍然从索引里现取。
public struct DuplicateSnapshot: Codable, Sendable {
    public struct Shot: Codable, Sendable {
        public let assetID: Int64
        public let score: Double
        public let reason: String
        public let detail: String
        /// 这张照片的评分输入指纹，用来判断它的分数依据有没有变。
        public let input: String
    }

    public struct Group: Codable, Sendable {
        public let shots: [Shot]
        public let bestID: Int64
        public let match: DuplicateMatch
    }

    /// 生成时的输入签名。和当前索引算出的签名一致时才复用。
    public let signature: String
    /// 生成时使用的阈值；老快照没有这项，按失效处理。
    public let thresholds: CleanupThresholds?
    /// 生成时索引里的全部照片 id，用来区分「照片被隔离/删除」和「新增了照片」。
    public let assetIDs: [Int64]
    public let groups: [Group]
}

/// 从落库快照还原出来的分组。
public struct DuplicateRestore: Sendable {
    public let groups: [DuplicateGroup]
    /// 有照片的评分输入变了（美感/清晰度/文件版本），只有重算才能反映最新结果。
    public let needsRefresh: Bool
}

/// 全库查重：内容哈希（SHA-256）→ 画面感知哈希（dHash + 灰度复核）→ 系统整图特征。
/// 三层用并查集合并，只给建议，不碰文件。
public enum DuplicateDetector {
    /// 画面指纹差异、灰度复核与整图特征阈值统一来自 `CleanupThresholds`，可在设置里修改。
    public static let defaultThresholds = CleanupThresholds.standard
    /// 灰度标准差下限：纯色、近乎纯色的画面 dHash 全一样，不参与画面近似合并。
    static let grayDeviationFloor = 6.0
    static let graySide = 16
    /// 画面相近的第三层只在同一拍摄时段内比较，避免全库两两比较。
    static let sceneMaxGap: TimeInterval = 30 * 60
    static let sceneMaxSpan: TimeInterval = 3 * 60 * 60
    static let sceneMaxCluster = 80

    // MARK: - 落库快照

    /// 单张照片的输入指纹：照片 id、拍摄时间、尺寸、美感分、清晰度、文件信息与缩略图版本。
    /// 评分、选择建议和归组都要用到这些值，任一变化都会让快照失效。
    static func inputLine(for asset: PhotoAsset) -> String {
        [
            String(asset.id),
            String(asset.displayDate.timeIntervalSince1970.bitPattern, radix: 16),
            "\(asset.width)x\(asset.height)",
            asset.aestheticScore.map { String($0.bitPattern, radix: 16) } ?? "-",
            asset.imageQuality.map { String($0.sharpness.bitPattern, radix: 16) } ?? "-",
            String(asset.fileSize),
            asset.thumbKey,
            asset.source.rawValue,
            asset.fileName,
            asset.camera ?? "-",
        ].joined(separator: ",")
    }

    /// 分组输入签名：算法版本、阈值、照片集合与全部相关字段都参与。
    public static func signature(for assets: [PhotoAsset],
                                 thresholds: CleanupThresholds = DuplicateDetector.defaultThresholds) -> String {
        let settings = thresholds.clamped()
        var lines: [String] = []
        lines.reserveCapacity(assets.count + 1)
        let hamming = String(format: "%d", locale: Locale(identifier: "en_US_POSIX"),
                             settings.duplicateHamming)
        let gray = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"),
                          settings.duplicateGrayLimit)
        let scene = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"),
                           settings.duplicateFeatureDistance)
        // v3：整图特征距离从均方根改为欧氏 L2，旧分组快照必须失效重算。
        lines.append("dup-v3|\(hamming)|\(gray)|\(scene)")
        for asset in assets.sorted(by: { $0.id < $1.id }) {
            lines.append(inputLine(for: asset))
        }
        return fnv(lines.joined(separator: "\n"))
    }

    /// FNV-1a：跨进程稳定的短哈希，用来判断快照是否还对应现在的索引。
    private static func fnv(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    /// 把当前分组打包成可落库的快照。
    public static func snapshot(from groups: [DuplicateGroup], assets: [PhotoAsset],
                                thresholds: CleanupThresholds = DuplicateDetector.defaultThresholds) -> DuplicateSnapshot {
        let inputs = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, inputLine(for: $0)) })
        let settings = thresholds.clamped()
        return DuplicateSnapshot(signature: signature(for: assets, thresholds: settings),
                                 thresholds: settings,
                                 assetIDs: assets.map(\.id),
                                 groups: groups.map { group in
            DuplicateSnapshot.Group(shots: group.items.map { item in
                DuplicateSnapshot.Shot(assetID: item.id, score: item.score,
                                       reason: item.reason, detail: item.detail,
                                       input: inputs[item.id] ?? inputLine(for: item.asset))
            }, bestID: group.best.id, match: group.match)
        })
    }

    /// 从快照还原分组。
    /// 签名一致时整份复用；只是照片少了（隔离/删除）时把缺失镜头去掉，不足两张的组丢弃；
    /// 只有照片的评分依据变了才标记 `needsRefresh` 让调用方重算。
    public static func restore(from snapshot: DuplicateSnapshot,
                               assets: [PhotoAsset],
                               thresholds: CleanupThresholds = DuplicateDetector.defaultThresholds) -> DuplicateRestore? {
        let settings = thresholds.clamped()
        guard let saved = snapshot.thresholds, saved.matches(settings) else { return nil }
        let byID = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        if snapshot.signature == signature(for: assets, thresholds: settings) {
            return DuplicateRestore(groups: regenerate(snapshot, byID: byID), needsRefresh: false)
        }

        // 有新增照片时分组可能不完整，交给重算；只少了照片才做增量还原。
        let known = Set(snapshot.assetIDs)
        guard assets.allSatisfy({ known.contains($0.id) }) else { return nil }

        var needsRefresh = false
        var groups: [DuplicateGroup] = []
        groups.reserveCapacity(snapshot.groups.count)
        for payload in snapshot.groups {
            var items: [DuplicateItem] = []
            items.reserveCapacity(payload.shots.count)
            for shot in payload.shots {
                guard let asset = byID[shot.assetID] else { continue }
                guard inputLine(for: asset) == shot.input else {
                    needsRefresh = true
                    continue
                }
                items.append(DuplicateItem(asset: asset, score: shot.score,
                                           reason: shot.reason, detail: shot.detail))
            }
            if let group = makeGroup(items: items, bestID: payload.bestID, match: payload.match) {
                groups.append(group)
            }
        }
        return DuplicateRestore(groups: groups, needsRefresh: needsRefresh)
    }

    private static func regenerate(_ snapshot: DuplicateSnapshot,
                                   byID: [Int64: PhotoAsset]) -> [DuplicateGroup] {
        snapshot.groups.compactMap { payload in
            let items = payload.shots.compactMap { shot -> DuplicateItem? in
                guard let asset = byID[shot.assetID] else { return nil }
                return DuplicateItem(asset: asset, score: shot.score,
                                     reason: shot.reason, detail: shot.detail)
            }
            return makeGroup(items: items, bestID: payload.bestID, match: payload.match)
        }
    }

    private static func makeGroup(items: [DuplicateItem], bestID: Int64,
                                  match: DuplicateMatch) -> DuplicateGroup? {
        guard items.count >= 2,
              let best = items.first(where: { $0.id == bestID })
                ?? items.max(by: { $0.score < $1.score }) else { return nil }
        let ordered = items.sorted { $0.asset.displayDate < $1.asset.displayDate }
        return DuplicateGroup(items: ordered, best: best, match: match)
    }

    // MARK: - 检测入口

    /// 先补齐/复用指纹，再按三层规则分组。只读原图与缩略图，不改动任何照片文件。
    /// 中断时已提取的指纹已通过 `onFingerprints` 落库，下次接着算。
    public static func detect(in assets: [PhotoAsset],
                              thresholds: CleanupThresholds = DuplicateDetector.defaultThresholds,
                              fingerprints: inout [Int64: AssetFingerprint],
                              featureVectors: [Int64: [Float]] = [:],
                              onProgress: (Int, Int) -> Void = { _, _ in },
                              onFingerprints: ([AssetFingerprint]) -> Void = { _ in },
                              shouldStop: () -> Bool = { false }) -> [DuplicateGroup] {
        let settings = thresholds.clamped()
        prepareFingerprints(assets: assets, fingerprints: &fingerprints,
                            onProgress: onProgress, onFingerprints: onFingerprints,
                            shouldStop: shouldStop)
        if shouldStop() { return [] }
        return group(assets: assets, thresholds: settings,
                     fingerprints: fingerprints, featureVectors: featureVectors)
    }

    // MARK: - 指纹提取

    private static func prepareFingerprints(assets: [PhotoAsset],
                                            fingerprints: inout [Int64: AssetFingerprint],
                                            onProgress: (Int, Int) -> Void,
                                            onFingerprints: ([AssetFingerprint]) -> Void,
                                            shouldStop: () -> Bool) {
        // 完全重复只可能出现在同大小的本地文件之间：大小只出现一次的文件不必读盘哈希。
        var sizeCounts: [Int64: Int] = [:]
        for asset in assets where !asset.isFromPhotos && asset.fileSize > 0 {
            sizeCounts[asset.fileSize, default: 0] += 1
        }
        let shaCandidates = Set(assets.filter { asset in
            !asset.isFromPhotos && asset.fileSize > 0 && (sizeCounts[asset.fileSize] ?? 0) > 1
        }.map(\.id))

        func needsHash(_ asset: PhotoAsset) -> Bool {
            guard shaCandidates.contains(asset.id) else { return false }
            guard let existing = fingerprints[asset.id],
                  existing.signature == asset.thumbKey else { return true }
            return existing.sha256 == nil
        }

        let pendingVisual = assets.filter { asset in
            guard let existing = fingerprints[asset.id] else { return true }
            return existing.signature != asset.thumbKey
                || existing.gray.count != graySide * graySide
                || existing.dhash == nil
        }
        let hashTargets = assets.filter { needsHash($0) }
        let total = pendingVisual.count + hashTargets.count
        onProgress(0, total)
        guard total > 0 else { return }

        var processed = 0
        var batch: [AssetFingerprint] = []
        batch.reserveCapacity(32)
        func flush() {
            guard !batch.isEmpty else { return }
            onFingerprints(batch)
            batch.removeAll(keepingCapacity: true)
        }

        for asset in pendingVisual {
            if shouldStop() { break }
            autoreleasepool {
                guard let image = loadThumbnail(for: asset),
                      let hash = dHash(in: image),
                      let gray = graySignature(in: image) else { return }
                let keptSha: String? = {
                    guard let existing = fingerprints[asset.id],
                          existing.signature == asset.thumbKey else { return nil }
                    return existing.sha256
                }()
                let fingerprint = AssetFingerprint(assetID: asset.id, signature: asset.thumbKey,
                                                   sha256: keptSha, dhash: hash, gray: gray)
                fingerprints[asset.id] = fingerprint
                batch.append(fingerprint)
            }
            processed += 1
            if batch.count >= 32 { flush() }
            onProgress(processed, total)
        }
        flush()
        if shouldStop() { return }

        // 第二步：同大小的本地文件算 SHA-256，结果并回已有指纹。
        for asset in hashTargets {
            if shouldStop() { break }
            defer {
                processed += 1
                onProgress(processed, total)
            }
            guard let existing = fingerprints[asset.id],
                  existing.signature == asset.thumbKey,
                  existing.sha256 == nil else { continue }
            guard let digest = sha256(ofFileAt: asset.fileURL) else { continue }
            let updated = AssetFingerprint(assetID: asset.id, signature: existing.signature,
                                           sha256: digest, dhash: existing.dhash, gray: existing.gray)
            fingerprints[asset.id] = updated
            batch.append(updated)
            if batch.count >= 32 { flush() }
        }
        flush()
    }

    /// 指纹从索引缓存的 512px 缩略图算：所有来源都有图，也不重读大原图。
    static func loadThumbnail(for asset: PhotoAsset) -> CGImage? {
        let thumbURL = Storage.thumbnailURL(for: asset.thumbKey)
        if let source = CGImageSourceCreateWithURL(thumbURL as CFURL, nil) {
            if let image = CGImageSourceCreateImageAtIndex(source, 0, nil) { return image }
        }
        guard !asset.isFromPhotos,
              let source = CGImageSourceCreateWithURL(asset.fileURL as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 256,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// 9×8 灰度图上比较每行相邻像素，得到 64 位 dHash。
    public static func dHash(in image: CGImage) -> UInt64? {
        guard let pixels = grayscale(in: image, width: 9, height: 8), pixels.count == 72 else {
            return nil
        }
        var hash: UInt64 = 0
        var bit = 0
        for row in 0..<8 {
            let base = row * 9
            for column in 0..<8 {
                if pixels[base + column] > pixels[base + column + 1] {
                    hash |= UInt64(1) << UInt64(bit)
                }
                bit += 1
            }
        }
        return hash
    }

    /// 16×16 灰度缩略图：先画到 32×32，再按 2×2 取平均，缩小时更稳。
    public static func graySignature(in image: CGImage) -> [UInt8]? {
        let fineSide = graySide * 2
        guard let fine = grayscale(in: image, width: fineSide, height: fineSide),
              fine.count == fineSide * fineSide else { return nil }
        var out = [UInt8](repeating: 0, count: graySide * graySide)
        for y in 0..<graySide {
            for x in 0..<graySide {
                var sum = 0
                for dy in 0..<2 {
                    for dx in 0..<2 {
                        sum += Int(fine[(y * 2 + dy) * fineSide + (x * 2 + dx)])
                    }
                }
                out[y * graySide + x] = UInt8((sum + 2) / 4)
            }
        }
        return out
    }

    private static func grayscale(in image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress,
                  let context = CGContext(data: base, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .high
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? pixels : nil
    }

    /// 分块读文件算 SHA-256，整个文件不一次性进内存。
    public static func sha256(ofFileAt url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 1 << 20)
            } catch {
                return nil
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 分组

    /// 汉明距离。
    public static func hammingDistance(_ lhs: UInt64, _ rhs: UInt64) -> Int {
        (lhs ^ rhs).nonzeroBitCount
    }

    /// 两张灰度缩略图的平均绝对差（0–255）。
    public static func grayDistance(_ lhs: [UInt8], _ rhs: [UInt8]) -> Double {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return .greatestFiniteMagnitude }
        var sum = 0
        for index in lhs.indices {
            sum += abs(Int(lhs[index]) - Int(rhs[index]))
        }
        return Double(sum) / Double(lhs.count)
    }

    /// 灰度有足够起伏才参与画面近似合并，纯色画面不能靠 dHash 撞在一起。
    public static func isInformative(_ gray: [UInt8]) -> Bool {
        guard gray.count == graySide * graySide else { return false }
        let mean = Double(gray.reduce(0) { $0 + Int($1) }) / Double(gray.count)
        var variance = 0.0
        for value in gray {
            let delta = Double(value) - mean
            variance += delta * delta
        }
        return (variance / Double(gray.count)).squareRoot() >= grayDeviationFloor
    }

    /// 系统整图特征的欧氏距离（L2），与 Vision 的 `computeDistance(_:to:)` 同量纲。
    /// 之前误用逐维均方根（L2 / √768），数值被缩小约 27 倍，导致毫不相干的照片也被并成一组。
    public static func sceneDistance(_ lhs: [Float], _ rhs: [Float]) -> Float {
        let dims = min(lhs.count, rhs.count)
        guard dims > 0 else { return .greatestFiniteMagnitude }
        var sum = 0.0
        for index in 0..<dims {
            let delta = Double(lhs[index] - rhs[index])
            sum += delta * delta
        }
        return Float(sum.squareRoot())
    }

    /// 纯分组：输入已经提取好的指纹与特征，输出至少两张一组的重复照片。
    public static func group(assets: [PhotoAsset],
                             thresholds: CleanupThresholds = DuplicateDetector.defaultThresholds,
                             fingerprints: [Int64: AssetFingerprint],
                             featureVectors: [Int64: [Float]] = [:]) -> [DuplicateGroup] {
        guard assets.count >= 2 else { return [] }
        let settings = thresholds.clamped()
        let limit = min(max(settings.duplicateHamming, 0), 64)
        let grayLimit = settings.duplicateGrayLimit
        let sceneLimit = settings.duplicateFeatureDistance
        let byID = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })

        // 只用和当前文件版本匹配的指纹；扫描后还没重算的旧指纹不参与。
        var valid: [Int64: AssetFingerprint] = [:]
        valid.reserveCapacity(assets.count)
        for asset in assets {
            guard let fingerprint = fingerprints[asset.id],
                  fingerprint.signature == asset.thumbKey else { continue }
            valid[asset.id] = fingerprint
        }

        var union = UnionFind()
        var edges: [(Int64, Int64, DuplicateMatch)] = []
        var touched = Set<Int64>()
        func connect(_ lhs: Int64, _ rhs: Int64, _ match: DuplicateMatch) {
            edges.append((lhs, rhs, match))
            touched.insert(lhs)
            touched.insert(rhs)
            union.union(lhs, rhs)
        }

        // 第一层：内容完全相同（SHA-256）。
        var byHash: [String: [Int64]] = [:]
        for asset in assets {
            guard let digest = valid[asset.id]?.sha256 else { continue }
            byHash[digest, default: []].append(asset.id)
        }
        for ids in byHash.values where ids.count >= 2 {
            let first = ids[0]
            for id in ids.dropFirst() { connect(first, id, .exact) }
        }

        // 截图版式雷同但内容不同，不参与画面近似；完全重复仍由上面的内容哈希兜住。
        let visual = assets.filter { !WasteDetector.isScreenshot($0) }
        let usable: [(asset: PhotoAsset, fingerprint: AssetFingerprint, hash: UInt64)] =
            visual.compactMap { asset in
                guard let fingerprint = valid[asset.id],
                      let hash = fingerprint.dhash,
                      fingerprint.gray.count == graySide * graySide,
                      isInformative(fingerprint.gray) else { return nil }
                return (asset, fingerprint, hash)
            }

        // 第二层：dHash 汉明距离。用鸽巢分桶：把 64 位切成 阈值+1 段，
        // 差异不超过阈值时至少有一段完全相同，只比较同段相同的候选，避免全库 O(n²)。
        let fingerprintByID = Dictionary(uniqueKeysWithValues: usable.map { ($0.asset.id, $0.fingerprint) })
        func verifiedDistance(_ lhs: Int64, _ rhs: Int64) -> Int? {
            guard let a = fingerprintByID[lhs], let b = fingerprintByID[rhs],
                  let hashA = a.dhash, let hashB = b.dhash else { return nil }
            let distance = hammingDistance(hashA, hashB)
            guard distance <= limit else { return nil }
            guard grayDistance(a.gray, b.gray) <= grayLimit else { return nil }
            return distance
        }

        func pairKey(_ lhs: Int64, _ rhs: Int64) -> DuplicatePairKey {
            DuplicatePairKey(low: min(lhs, rhs), high: max(lhs, rhs))
        }

        if limit < 64, usable.count >= 2 {
            let bandCount = limit + 1
            let baseWidth = 64 / bandCount
            let extra = 64 % bandCount
            var offsets: [Int] = []
            var masks: [UInt64] = []
            var cursor = 0
            for band in 0..<bandCount {
                let width = baseWidth + (band < extra ? 1 : 0)
                offsets.append(cursor)
                masks.append(width == 64 ? UInt64.max : ((UInt64(1) << UInt64(width)) - 1))
                cursor += width
            }
            var buckets: [DuplicateBandKey: [Int]] = [:]
            for (index, entry) in usable.enumerated() {
                for band in 0..<bandCount {
                    let value = (entry.hash >> UInt64(offsets[band])) & masks[band]
                    buckets[DuplicateBandKey(band: band, value: value), default: []].append(index)
                }
            }
            var seenPairs = Set<DuplicatePairKey>()
            for list in buckets.values where list.count >= 2 {
                for i in 0..<(list.count - 1) {
                    let a = usable[list[i]].asset.id
                    for j in (i + 1)..<list.count {
                        let b = usable[list[j]].asset.id
                        guard seenPairs.insert(pairKey(a, b)).inserted else { continue }
                        guard verifiedDistance(a, b) != nil else { continue }
                        connect(a, b, .similar)
                    }
                }
            }
        } else if usable.count >= 2 {
            for i in 0..<(usable.count - 1) {
                let a = usable[i].asset.id
                for j in (i + 1)..<usable.count {
                    let b = usable[j].asset.id
                    guard verifiedDistance(a, b) != nil else { continue }
                    connect(a, b, .similar)
                }
            }
        }

        // 第三层：系统整图特征相近。只在同一拍摄时段内比较，且跳过已经连上的照片。
        let sceneAssets = visual.filter { featureVectors[$0.id] != nil }
        for cluster in timeClusters(sceneAssets) where cluster.count >= 2 {
            for i in 0..<(cluster.count - 1) {
                let left = cluster[i]
                guard let leftVector = featureVectors[left.id] else { continue }
                for j in (i + 1)..<cluster.count {
                    let right = cluster[j]
                    guard let rightVector = featureVectors[right.id],
                          leftVector.count == rightVector.count else { continue }
                    if union.find(left.id) == union.find(right.id) { continue }
                    guard sceneDistance(leftVector, rightVector) <= sceneLimit else { continue }
                    connect(left.id, right.id, .scene)
                }
            }
        }

        guard !touched.isEmpty else { return [] }

        // 每个连通分量取最强的一条判定依据作为组标题。
        var groupMatch: [Int64: DuplicateMatch] = [:]
        for edge in edges {
            let root = union.find(edge.0)
            if let existing = groupMatch[root], existing.rank >= edge.2.rank { continue }
            groupMatch[root] = edge.2
        }

        var components: [Int64: [Int64]] = [:]
        for id in touched {
            components[union.find(id), default: []].append(id)
        }

        var groups: [DuplicateGroup] = []
        for (root, ids) in components where ids.count >= 2 {
            let members = ids.compactMap { byID[$0] }
            guard members.count >= 2 else { continue }
            let scored = members.map { ($0, qualityScore($0)) }
            var bestAsset = scored[0].0
            var bestScore = scored[0].1
            for (asset, score) in scored.dropFirst() where isPreferred(asset, score, over: bestAsset, bestScore) {
                bestAsset = asset
                bestScore = score
            }
            let match = groupMatch[root] ?? .scene
            let items = scored.map { asset, score -> DuplicateItem in
                let relation = relationText(for: asset, best: bestAsset, match: match,
                                            fingerprints: valid,
                                            featureVectors: featureVectors, thresholds: settings)
                return DuplicateItem(asset: asset, score: score,
                                     reason: asset.id == bestAsset.id ? "建议保留" : relation,
                                     detail: detailText(for: asset))
            }.sorted { $0.asset.displayDate < $1.asset.displayDate }
            guard let bestItem = items.first(where: { $0.id == bestAsset.id }) else { continue }
            groups.append(DuplicateGroup(items: items, best: bestItem, match: match))
        }

        return groups.sorted { lhs, rhs in
            if lhs.reclaimableBytes != rhs.reclaimableBytes {
                return lhs.reclaimableBytes > rhs.reclaimableBytes
            }
            return lhs.best.asset.displayDate > rhs.best.asset.displayDate
        }
    }

    /// 画面质量加权分：复用连拍选优的同一套权重（缺哪项按剩余权重归一化）。
    static func qualityScore(_ asset: PhotoAsset) -> Double {
        BurstDetector.qualityScore(aesthetic: asset.aestheticScore,
                                   sharpness: asset.imageQuality?.sharpness)
    }

    /// 保留建议的排序：分辨率 > 相机信息 > 画面质量 > 照片图库来源 > 文件大小 > 先入索引。
    /// 同分辨率下优先留照片图库里的那份：默认勾选其余项时，隔离本地副本可还原，
    /// 而删除图库照片不可逆，这样的建议更安全。
    private static func isPreferred(_ lhs: PhotoAsset, _ lhsScore: Double,
                                    over rhs: PhotoAsset, _ rhsScore: Double) -> Bool {
        let lhsPixels = lhs.width * lhs.height
        let rhsPixels = rhs.width * rhs.height
        if lhsPixels != rhsPixels { return lhsPixels > rhsPixels }
        let lhsCamera = !(lhs.camera ?? "").isEmpty
        let rhsCamera = !(rhs.camera ?? "").isEmpty
        if lhsCamera != rhsCamera { return lhsCamera }
        if abs(lhsScore - rhsScore) > 0.0001 { return lhsScore > rhsScore }
        if lhs.isFromPhotos != rhs.isFromPhotos { return lhs.isFromPhotos }
        if lhs.fileSize != rhs.fileSize { return lhs.fileSize > rhs.fileSize }
        return lhs.id < rhs.id
    }

    private static func relationText(for asset: PhotoAsset, best: PhotoAsset, match: DuplicateMatch,
                                     fingerprints: [Int64: AssetFingerprint],
                                     featureVectors: [Int64: [Float]],
                                     thresholds: CleanupThresholds) -> String {
        let own = fingerprints[asset.id]
        let keeper = fingerprints[best.id]
        if let shaA = own?.sha256, let shaB = keeper?.sha256, shaA == shaB {
            return "内容完全一致"
        }
        let limit = min(max(thresholds.duplicateHamming, 0), 64)
        if let hashA = own?.dhash, let hashB = keeper?.dhash,
           let grayA = own?.gray, let grayB = keeper?.gray {
            let distance = hammingDistance(hashA, hashB)
            if distance <= limit,
               isInformative(grayA), isInformative(grayB),
               grayDistance(grayA, grayB) <= thresholds.duplicateGrayLimit {
                return "画面近乎相同 · 差异 \(distance)/64"
            }
        }
        if let vectorA = featureVectors[asset.id], let vectorB = featureVectors[best.id] {
            let distance = sceneDistance(vectorA, vectorB)
            if distance <= thresholds.duplicateFeatureDistance {
                return String(format: "画面相近 · 特征距离 %.2f", distance)
            }
        }
        return match == .exact ? "内容完全一致" : (match == .similar ? "画面近乎相同" : "同组相近画面")
    }

    private static func detailText(for asset: PhotoAsset) -> String {
        var parts: [String] = []
        if asset.width > 0, asset.height > 0 {
            parts.append("\(asset.width)×\(asset.height)")
        }
        if let aesthetic = asset.aestheticScore {
            parts.append(String(format: "美感 %.2f", aesthetic))
        }
        if let sharpness = asset.imageQuality?.sharpness {
            parts.append(String(format: "清晰 %.3f", sharpness))
        }
        if asset.isFromPhotos {
            parts.append("照片图库")
        }
        if asset.fileSize > 0 {
            parts.append(Fmt.bytes(asset.fileSize))
        }
        return parts.isEmpty ? "没有可用的质量指标" : parts.joined(separator: " · ")
    }

    /// 第三层的时间分簇：相邻不超过 30 分钟、整簇跨度不超过 3 小时。
    private static func timeClusters(_ assets: [PhotoAsset]) -> [[PhotoAsset]] {
        let sorted = assets.sorted { $0.displayDate < $1.displayDate }
        var clusters: [[PhotoAsset]] = []
        var current: [PhotoAsset] = []
        for asset in sorted {
            if let last = current.last,
               asset.displayDate.timeIntervalSince(last.displayDate) <= sceneMaxGap,
               asset.displayDate.timeIntervalSince(current[0].displayDate) <= sceneMaxSpan {
                current.append(asset)
            } else {
                if current.count >= 2 { clusters.append(current) }
                current = [asset]
            }
            if current.count >= sceneMaxCluster {
                clusters.append(current)
                current = []
            }
        }
        if current.count >= 2 { clusters.append(current) }
        return clusters
    }
}

private struct DuplicateBandKey: Hashable {
    let band: Int
    let value: UInt64
}

private struct DuplicatePairKey: Hashable {
    let low: Int64
    let high: Int64
}

/// 并查集：按照片 id 把三层判定连成连通分量。
private struct UnionFind {
    private var parent: [Int64: Int64] = [:]

    mutating func find(_ id: Int64) -> Int64 {
        var root = id
        while let next = parent[root], next != root { root = next }
        var cursor = id
        while cursor != root {
            let next = parent[cursor] ?? root
            parent[cursor] = root
            cursor = next
        }
        parent[id] = root
        return root
    }

    mutating func union(_ lhs: Int64, _ rhs: Int64) {
        let a = find(lhs)
        let b = find(rhs)
        if a != b { parent[b] = a }
    }
}
