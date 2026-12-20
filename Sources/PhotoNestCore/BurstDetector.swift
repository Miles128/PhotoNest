import Foundation
import Vision
import ImageIO
import CoreGraphics

/// 连拍/相似照片里的一张：照片本体 + 打分 + 人话依据。
public struct BurstShot: Identifiable, Sendable {
    public let asset: PhotoAsset
    /// 0–1，越高越值得留。
    public let score: Double
    public let detail: String

    public var id: Int64 { asset.id }
}

/// 一组连拍/相似照片：`shots` 按拍摄时间升序，`best` 是建议保留的那张。
public struct BurstGroup: Identifiable, Sendable {
    public let shots: [BurstShot]
    public let best: BurstShot
    /// 组内时间跨度（秒）。
    public let span: TimeInterval

    public var id: Int64 { best.id }

    public var others: [BurstShot] { shots.filter { $0.id != best.id } }
}

/// 分组结果落库的快照：只存照片 id、分数与依据，照片本体和缩略图仍然从索引里现取。
public struct BurstSnapshot: Codable, Sendable {
    public struct Shot: Codable, Sendable {
        public let assetID: Int64
        public let score: Double
        public let detail: String
        /// 这张照片的评分输入指纹，用来判断它的分数依据有没有变。
        public let input: String
    }

    public struct Group: Codable, Sendable {
        public let shots: [Shot]
        public let bestID: Int64
        public let span: Double
    }

    /// 生成时的输入签名。和当前索引算出的签名一致时才复用。
    public let signature: String
    /// 生成时使用的连拍特征距离阈值；老快照没有这项，按失效处理。
    public let featureThreshold: Float?
    /// 生成时索引里的全部照片 id，用来区分「照片被隔离/删除」和「新增了照片」。
    public let assetIDs: [Int64]
    public let groups: [Group]
}

/// 从落库快照还原出来的分组。
public struct BurstRestore: Sendable {
    public let groups: [BurstGroup]
    /// 有照片的评分输入变了（美感/清晰度），只有重算才能反映最新结果。
    public let needsRefresh: Bool
}

/// 按「拍摄时间邻近 + 画面特征相似」把连拍聚组，组内用系统美学分和本地清晰度挑最佳。
/// 只给建议，不碰文件。
public enum BurstDetector {
    /// 相邻两张相隔不超过 3 秒，算「连着拍的」。
    public static let maxGap: TimeInterval = 3
    /// 一组最多跨 15 秒，避免把一次聚会从头串到尾。
    public static let maxSpan: TimeInterval = 15
    /// 一组最多比这么多张，超出的拆到下一组，避免两两比较爆掉。
    public static let maxCluster = 40
    /// 特征向量距离默认阈值：用本机样片校准（同场景 0.29–0.45，不同场景 0.53 以上），
    /// 取更保守的 0.40，可在设置里调整。越小越严格，越不容易把不同场景塞进一组。
    public static let similarityThreshold: Float = CleanupThresholds.standard.burstFeatureDistance

    // MARK: - 落库快照

    /// 单张照片的输入指纹：照片 id、拍摄时间、尺寸、美感分、清晰度与缩略图版本。
    /// 人脸数不参与：它只决定要不要跳过关键点请求，不改变评分结果，
    /// 否则人脸识别进度每写回一批结果就会让整份快照失效。
    private static func inputLine(for asset: PhotoAsset) -> String {
        [
            String(asset.id),
            String(asset.displayDate.timeIntervalSince1970.bitPattern, radix: 16),
            "\(asset.width)x\(asset.height)",
            asset.aestheticScore.map { String($0.bitPattern, radix: 16) } ?? "-",
            asset.imageQuality.map { String($0.sharpness.bitPattern, radix: 16) } ?? "-",
            asset.thumbKey,
        ].joined(separator: ",")
    }

    /// 分组输入签名：算法版本、阈值、照片集合、拍摄时间、缩略图版本与打分相关字段都参与。
    /// 任何一项变了（新增照片、重新分析美感/清晰度、修改阈值）就重新分组，避免复用过期结果。
    public static func signature(for assets: [PhotoAsset],
                                 featureThreshold: Float = BurstDetector.similarityThreshold) -> String {
        var lines: [String] = []
        lines.reserveCapacity(assets.count + 1)
        lines.append("burst-v3|" + thresholdText(featureThreshold))
        for asset in assets.sorted(by: { $0.id < $1.id }) {
            lines.append(inputLine(for: asset))
        }
        return fnv(lines.joined(separator: "\n"))
    }

    /// 阈值写入签名用固定小数，避免浮点尾数让同一阈值算出不同签名。
    private static func thresholdText(_ value: Float) -> String {
        String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value)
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
    public static func snapshot(from groups: [BurstGroup], assets: [PhotoAsset],
                                featureThreshold: Float = BurstDetector.similarityThreshold) -> BurstSnapshot {
        let inputs = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, inputLine(for: $0)) })
        return BurstSnapshot(signature: signature(for: assets, featureThreshold: featureThreshold),
                             featureThreshold: featureThreshold,
                             assetIDs: assets.map(\.id),
                             groups: groups.map { group in
            BurstSnapshot.Group(shots: group.shots.map { shot in
                BurstSnapshot.Shot(assetID: shot.id, score: shot.score, detail: shot.detail,
                                   input: inputs[shot.id] ?? inputLine(for: shot.asset))
            }, bestID: group.best.id, span: group.span)
        })
    }

    /// 从快照还原分组。
    /// 签名一致时整份复用；只是照片少了（隔离/删除）时直接把缺失的镜头去掉，
    /// 只有照片的评分依据变了才标记 `needsRefresh` 让调用方重算。
    public static func restore(from snapshot: BurstSnapshot,
                               assets: [PhotoAsset],
                               featureThreshold: Float = BurstDetector.similarityThreshold) -> BurstRestore? {
        // 老快照没有阈值字段，或阈值已经改过，都不能复用旧分组。
        guard let savedThreshold = snapshot.featureThreshold,
              abs(savedThreshold - featureThreshold) < 0.00005 else { return nil }
        let byID = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        if snapshot.signature == signature(for: assets, featureThreshold: featureThreshold) {
            return BurstRestore(groups: regenerate(snapshot, byID: byID), needsRefresh: false)
        }

        // 有新增照片时分组可能不完整，交给重算；只少了照片才做增量还原。
        let known = Set(snapshot.assetIDs)
        guard assets.allSatisfy({ known.contains($0.id) }) else { return nil }

        var needsRefresh = false
        var groups: [BurstGroup] = []
        groups.reserveCapacity(snapshot.groups.count)
        for payload in snapshot.groups {
            var shots: [BurstShot] = []
            shots.reserveCapacity(payload.shots.count)
            for shot in payload.shots {
                // 已经被隔离或删除的照片直接从组里去掉。
                guard let asset = byID[shot.assetID] else { continue }
                guard inputLine(for: asset) == shot.input else {
                    needsRefresh = true
                    continue
                }
                shots.append(BurstShot(asset: asset, score: shot.score, detail: shot.detail))
            }
            if let group = makeGroup(shots: shots, bestID: payload.bestID) {
                groups.append(group)
            }
        }
        // 快照里本来有分组却一张都没救回来时宁可重算，避免把过期结果当成「没有连拍」。
        guard !groups.isEmpty || snapshot.groups.isEmpty else { return nil }
        return BurstRestore(groups: groups, needsRefresh: needsRefresh)
    }

    /// 按快照重建分组；快照引用的照片必须都在索引里。
    private static func regenerate(_ snapshot: BurstSnapshot,
                                   byID: [Int64: PhotoAsset]) -> [BurstGroup] {
        snapshot.groups.compactMap { payload in
            let shots = payload.shots.compactMap { shot -> BurstShot? in
                guard let asset = byID[shot.assetID] else { return nil }
                return BurstShot(asset: asset, score: shot.score, detail: shot.detail)
            }
            return makeGroup(shots: shots, bestID: payload.bestID)
        }
    }

    /// 用一组镜头重建分组：不足两张就丢弃（不再是连拍候选），最佳那张缺失时按分数补选。
    private static func makeGroup(shots: [BurstShot], bestID: Int64) -> BurstGroup? {
        guard shots.count >= 2,
              let best = shots.first(where: { $0.id == bestID })
                ?? shots.max(by: { $0.score < $1.score }) else { return nil }
        let ordered = shots.sorted { $0.asset.displayDate < $1.asset.displayDate }
        guard let first = ordered.first, let last = ordered.last else { return nil }
        return BurstGroup(shots: ordered,
                          best: best,
                          span: max(0, last.asset.displayDate.timeIntervalSince(first.asset.displayDate)))
    }

    /// 内存里的分组跟着照片集合就地修剪：去掉已不存在的镜头，不足两张的组整组丢弃。
    public static func pruning(_ groups: [BurstGroup], toExistingIDs ids: Set<Int64>) -> [BurstGroup] {
        groups.compactMap { group in
            let shots = group.shots.filter { ids.contains($0.id) }
            return makeGroup(shots: shots, bestID: group.best.id)
        }
    }

    // MARK: - 分组

    /// 一次扫描里只算需要比较的照片：先按时间分簇，簇内才跑特征向量与打分。
    public static func detect(in assets: [PhotoAsset],
                              featureThreshold: Float = BurstDetector.similarityThreshold,
                              onProgress: (Int, Int) -> Void = { _, _ in },
                              shouldStop: () -> Bool = { false }) -> [BurstGroup] {
        let clusters = timeClusters(assets)
        let total = clusters.reduce(0) { $0 + $1.count }
        onProgress(0, total)

        var processed = 0
        var groups: [BurstGroup] = []

        for cluster in clusters {
            if shouldStop() { break }

            var samples: [Sample] = []
            for asset in cluster {
                if shouldStop() { break }
                if let sample = sample(for: asset) { samples.append(sample) }
                processed += 1
                onProgress(processed, total)
            }
            guard samples.count >= 2 else { continue }

            for component in similarComponents(of: samples, threshold: featureThreshold) where component.count >= 2 {
                if let group = makeGroup(from: component) { groups.append(group) }
            }
        }

        return groups.sorted { $0.best.asset.displayDate > $1.best.asset.displayDate }
    }

    // MARK: - 候选数据

    private struct Sample {
        let asset: PhotoAsset
        let print: VNFeaturePrintObservation
        let aesthetic: Double?
        let sharpness: Double?
        /// 闭上的眼睛只数；0 表示没有脸、检测失败或全都睁着。
        let closedEyes: Int
        /// 系统人脸拍摄质量 0–1；nil 表示画面里没有可评估的人脸。
        let faceQuality: Double?
    }

    /// 时间分簇：只处理有像素尺寸的照片。
    private static func timeClusters(_ assets: [PhotoAsset]) -> [[PhotoAsset]] {
        let usable = assets
            .filter { $0.width > 0 && $0.height > 0 }
            .sorted { $0.displayDate < $1.displayDate }

        var clusters: [[PhotoAsset]] = []
        var current: [PhotoAsset] = []
        for asset in usable {
            if let last = current.last,
               asset.displayDate.timeIntervalSince(last.displayDate) <= maxGap,
               asset.displayDate.timeIntervalSince(current[0].displayDate) <= maxSpan {
                current.append(asset)
            } else {
                if current.count >= 2 { clusters.append(current) }
                current = [asset]
            }
            if current.count >= maxCluster {
                clusters.append(current)
                current = []
            }
        }
        if current.count >= 2 { clusters.append(current) }
        return clusters
    }

    private static func sample(for asset: PhotoAsset) -> Sample? {
        guard let image = loadImage(asset, maxPixel: 640),
              let print = featurePrint(image) else { return nil }
        let aesthetics = aestheticsResult(image)
        // 截图、图表这类系统判定为「实用图」的画面不参与连拍选优，它们另有疑似废片入口。
        if aesthetics?.isUtility == true { return nil }
        // 索引里已经确认没有人脸时不用再跑关键点，风景照能省掉一次 Vision 请求。
        let faces = asset.faceCount == 0 ? nil : faceMetrics(in: image)
        return Sample(asset: asset,
                      print: print,
                      aesthetic: asset.aestheticScore ?? aesthetics?.score,
                      sharpness: asset.imageQuality?.sharpness ?? AIEngine.measureQuality(image)?.sharpness,
                      closedEyes: faces?.closedEyes ?? 0,
                      faceQuality: faces?.quality)
    }

    /// 相似度连通分量：A 像 B、B 像 C 时三张算一组，链式连拍不会被拆散。
    private static func similarComponents(of samples: [Sample], threshold: Float) -> [[Sample]] {
        var adjacency = Array(repeating: [Int](), count: samples.count)
        for i in 0..<samples.count {
            for j in (i + 1)..<samples.count {
                guard let value = distance(samples[i].print, samples[j].print),
                      value <= threshold else { continue }
                adjacency[i].append(j)
                adjacency[j].append(i)
            }
        }

        var visited = Array(repeating: false, count: samples.count)
        var components: [[Sample]] = []
        for start in 0..<samples.count where !visited[start] {
            visited[start] = true
            var stack = [start]
            var hits: [Int] = []
            while let index = stack.popLast() {
                hits.append(index)
                for next in adjacency[index] where !visited[next] {
                    visited[next] = true
                    stack.append(next)
                }
            }
            components.append(hits.sorted().map { samples[$0] })
        }
        return components
    }

    private static func makeGroup(from samples: [Sample]) -> BurstGroup? {
        let scored = samples.map { sample in
            (sample: sample,
             score: qualityScore(aesthetic: sample.aesthetic,
                                 sharpness: sample.sharpness,
                                 faceQuality: sample.faceQuality,
                                 closedEyes: sample.closedEyes))
        }

        let shots = scored.map { entry -> BurstShot in
            var parts: [String] = []
            if let aesthetic = entry.sample.aesthetic {
                parts.append(String(format: "美感 %.2f", aesthetic))
            }
            if let sharpness = entry.sample.sharpness {
                parts.append(String(format: "清晰 %.3f", sharpness))
            }
            if let quality = entry.sample.faceQuality {
                parts.append(String(format: "人脸质量 %.2f", quality))
            }
            if entry.sample.closedEyes > 0 {
                parts.append("闭眼 \(entry.sample.closedEyes) 只")
            }
            return BurstShot(asset: entry.sample.asset,
                             score: entry.score,
                             detail: parts.isEmpty ? "没有可用的质量指标" : parts.joined(separator: " · "))
        }

        // 分数接近时优先选闭眼更少的；整组都闭眼也照常出结果，只是闭眼多的排后面。
        guard let bestIndex = scored.indices.max(by: { lhs, rhs in
            let a = scored[lhs]
            let b = scored[rhs]
            if abs(a.score - b.score) > 0.0001 { return a.score < b.score }
            if a.sample.closedEyes != b.sample.closedEyes {
                return a.sample.closedEyes > b.sample.closedEyes
            }
            return pixelCount(a.sample.asset) < pixelCount(b.sample.asset)
        }) else { return nil }
        let best = shots[bestIndex]

        let ordered = shots.sorted { $0.asset.displayDate < $1.asset.displayDate }
        guard let first = ordered.first, let last = ordered.last else { return nil }
        return BurstGroup(shots: ordered,
                          best: best,
                          span: max(0, last.asset.displayDate.timeIntervalSince(first.asset.displayDate)))
    }

    /// 美感、清晰度、人脸质量按 0.60 / 0.25 / 0.15 加权；缺哪项就按剩余权重归一化。
    /// 系统给不出美感分的老系统上只按清晰度；人脸质量只对有人脸的画面参与打分。
    /// 美学分原始范围是 -1…1，负分当 0 处理；人脸质量本身是 0…1。
    /// 闭眼按只数衰减：一只 0.75、两只及以上 0.5。用衰减而不是一票否决，
    /// 这样整组都闭眼时仍能选出相对最好的一张。
    /// 连拍选优与重复照片共用同一套画面质量打分，避免两处权重漂移。
    public static func qualityScore(aesthetic: Double?, sharpness: Double?,
                                    faceQuality: Double? = nil, closedEyes: Int = 0) -> Double {
        var weighted = 0.0
        var totalWeight = 0.0
        if let aesthetic {
            weighted += min(1, max(0, aesthetic)) * 0.60
            totalWeight += 0.60
        }
        if let sharpness {
            weighted += min(1, max(0, (sharpness - 0.03) / 0.09)) * 0.25
            totalWeight += 0.25
        }
        if let faceQuality {
            weighted += min(1, max(0, faceQuality)) * 0.15
            totalWeight += 0.15
        }
        let base = totalWeight > 0 ? weighted / totalWeight : 0

        let penalty: Double
        switch closedEyes {
        case 0: penalty = 1
        case 1: penalty = 0.75
        default: penalty = 0.5
        }
        return base * penalty
    }

    private static func pixelCount(_ asset: PhotoAsset) -> Int {
        asset.width * asset.height
    }

    // MARK: - Vision

    private static func loadImage(_ asset: PhotoAsset, maxPixel: Int) -> CGImage? {
        if !asset.isFromPhotos,
           let source = CGImageSourceCreateWithURL(asset.fileURL as CFURL, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return image
            }
        }

        // 照片图库没有原图路径，退回扫描时缓存的 512px 缩略图。
        let thumbURL = Storage.thumbnailURL(for: asset.thumbKey)
        guard let source = CGImageSourceCreateWithURL(thumbURL as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func featurePrint(_ image: CGImage) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil else { return nil }
        return request.results?.first
    }

    private struct AestheticsResult {
        let score: Double
        /// 系统认为「没有观赏内容」的实用图（截图、图表、文档）。
        let isUtility: Bool
    }

    private static func aestheticsResult(_ image: CGImage) -> AestheticsResult? {
        // 美学评估是 macOS 15 起才有的系统能力；旧系统上当作「无评分」。
        guard #available(macOS 15.0, *) else { return nil }
        let request = VNCalculateImageAestheticsScoresRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observation = request.results?.first else { return nil }
        return AestheticsResult(score: Double(observation.overallScore),
                                isUtility: observation.isUtility)
    }

    private static func distance(_ lhs: VNFeaturePrintObservation,
                                 _ rhs: VNFeaturePrintObservation) -> Float? {
        var value: Float = 0
        do {
            _ = try lhs.computeDistance(&value, to: rhs)
            return value
        } catch {
            return nil
        }
    }

    // MARK: - 人脸

    private struct FaceMetrics {
        let closedEyes: Int
        /// 占画面 3% 以上的人脸的平均拍摄质量；没有可用人脸时为 nil。
        let quality: Double?
    }

    /// 判闭眼的高宽比阈值：睁眼约 0.3–0.5，闭眼约 0.1–0.2，取 0.2 偏向不误判。
    private static let closedEyeRatio = 0.2

    /// 一次解码里同时跑关键点与拍摄质量两个请求：
    /// 闭眼只评估占画面 3% 以上的人脸，小脸的关键点抖动大，宁可不判；
    /// 拍摄质量取这些大脸的平均值，用来在美感与清晰度之外补一维「这张脸拍得好不好」。
    /// 请求失败一律当「没有可用指标」，不参与加权，避免系统报错把好照片压下去。
    private static func faceMetrics(in image: CGImage) -> FaceMetrics? {
        let landmarksRequest = VNDetectFaceLandmarksRequest()
        let qualityRequest = VNDetectFaceCaptureQualityRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([landmarksRequest, qualityRequest])) != nil else { return nil }

        let size = CGSize(width: image.width, height: image.height)
        var closed = 0
        for face in landmarksRequest.results ?? [] {
            // 人脸框是归一化坐标，面积占比可以直接和阈值比。
            let box = face.boundingBox
            guard box.width * box.height >= 0.03, let landmarks = face.landmarks else { continue }
            for region in [landmarks.leftEye, landmarks.rightEye].compactMap({ $0 }) {
                let points = region.pointsInImage(imageSize: size)
                guard let ratio = eyeAspectRatio(points), ratio < closedEyeRatio else { continue }
                closed += 1
            }
        }

        let qualityFaces = qualityRequest.results.flatMap { $0 } ?? []
        let qualities = qualityFaces.compactMap { face -> Double? in
            let box = face.boundingBox
            guard box.width * box.height >= 0.03,
                  let value = face.faceCaptureQuality else { return nil }
            return min(1, max(0, Double(value)))
        }
        let average = qualities.isEmpty
            ? nil
            : qualities.reduce(0, +) / Double(qualities.count)
        return FaceMetrics(closedEyes: closed, quality: average)
    }

    /// 眼睛轮廓点集的包围盒高宽比。
    /// 不用固定点序连线的经典 EAR 公式：Vision 不保证网点顺序，包围盒对顺序不敏感。
    private static func eyeAspectRatio(_ points: [CGPoint]) -> Double? {
        guard points.count >= 4 else { return nil }
        let xs = points.map(\.x)
        let ys = points.map(\.y)
        let width = (xs.max() ?? 0) - (xs.min() ?? 0)
        let height = (ys.max() ?? 0) - (ys.min() ?? 0)
        guard width > 0.5, height > 0 else { return nil }
        return Double(height / width)
    }
}
