import Foundation

/// 照片图库里的一个用户相册快照。相册归属完全由 PhotoKit 派生，每次扫描整体重建。
public struct AlbumSnapshot: Sendable {
    public let collectionID: String
    public let name: String
    /// 该相册里照片的占位路径（`PhotoAsset.photosPath`）。
    public let assetPaths: [String]

    public init(collectionID: String, name: String, assetPaths: [String]) {
        self.collectionID = collectionID
        self.name = name
        self.assetPaths = assetPaths
    }
}

/// 照片的来源。文件系统扫描与系统「照片」图库共用同一张索引表。
public enum MediaSource: String, Codable, Sendable {
    /// 磁盘上的普通文件。
    case file
    /// 系统照片图库（PhotoKit），没有稳定的文件路径。
    case photos
}

/// 一条被管理根目录（用户添加的照片文件夹，可在外接盘上）。
public struct LibraryRoot: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let path: String

    /// 照片图库来源在 roots 表里的占位路径。它不是真实文件路径，文件扫描器会绕过它。
    public static let photosLibraryPath = "photolibrary://Photos"

    public init(id: Int64, path: String) {
        self.id = id
        self.path = path
    }

    /// 这个来源是否来自系统照片图库。
    public var isPhotosLibrary: Bool { path == Self.photosLibraryPath }

    public var name: String {
        if isPhotosLibrary { return "照片图库" }
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? path : last
    }

    public var url: URL { URL(fileURLWithPath: path) }
}

/// 索引里的一张照片。所有字段都来自一次只读扫描，不含缩略图本体。
public struct PhotoAsset: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let path: String
    public let fileName: String
    public let fileSize: Int64
    public let mtime: Date
    public let width: Int
    public let height: Int
    public let takenAt: Date?
    public let camera: String?
    public let lens: String?
    public let iso: Int?
    public let gpsLat: Double?
    public let gpsLon: Double?
    /// 缩略图缓存文件名（去扩展名），= 路径 + 修改时间的哈希。
    public let thumbKey: String
    /// 光圈 f 值，例如 1.8。
    public let fNumber: Double?
    /// 焦距（毫米）。
    public let focalLength: Double?
    /// 0–5 星，由规则或手动设置。手动打分直接改内存里的副本，不必整库重读。
    public var rating: Int
    /// 这条记录来自文件扫描还是系统照片图库。
    public let source: MediaSource
    /// 照片图库里的 localIdentifier；文件来源为 nil。
    public let photoID: String?
    /// 是否在「照片」App 里被标记为收藏。文件来源恒为 false。
    public let favorite: Bool
    /// 这张照片所属的用户相册名。只有照片图库来源可能有值。
    public let albumNames: [String]
    /// OCR 识别出的文字；没有做过识别或图里没有文字时为 nil。
    public let ocrText: String?
    /// 是否已经跑过 OCR（结果为「没有文字」时 ocrText 为 nil，但这里为 true）。
    public let didOCR: Bool
    /// 图像识别得到的中文内容标签，按置信度从高到低。空数组表示没有识别到内容。
    public let visionLabels: [String]
    /// 系统给出的美学分（约 -1 到 1）；nil 表示还没评估过。
    public let aestheticScore: Double?
    /// 识别到的人脸数量；nil 表示还没识别过，0 表示画面里没有人脸。
    public let faceCount: Int?
    /// 是否已经跑过内容识别（用来区分"识别过但没标签"和"还没识别"）。
    public let didClassify: Bool
    /// 本地计算的画面质量；nil 表示还没评估过。
    public let imageQuality: ImageQuality?
    /// 本机模型生成的画面描述；nil 表示还没生成过。
    public let caption: String?

    public init(id: Int64, path: String, fileName: String, fileSize: Int64, mtime: Date,
                width: Int, height: Int, takenAt: Date?, camera: String?, lens: String?,
                iso: Int?, gpsLat: Double?, gpsLon: Double?, thumbKey: String,
                fNumber: Double? = nil, focalLength: Double? = nil, rating: Int = 0,
                source: MediaSource = .file, photoID: String? = nil, favorite: Bool = false,
                albumNames: [String] = [], ocrText: String? = nil, didOCR: Bool = false,
                visionLabels: [String] = [], aestheticScore: Double? = nil,
                faceCount: Int? = nil, didClassify: Bool = false,
                imageQuality: ImageQuality? = nil, caption: String? = nil) {
        self.id = id
        self.path = path
        self.fileName = fileName
        self.fileSize = fileSize
        self.mtime = mtime
        self.width = width
        self.height = height
        self.takenAt = takenAt
        self.camera = camera
        self.lens = lens
        self.iso = iso
        self.gpsLat = gpsLat
        self.gpsLon = gpsLon
        self.thumbKey = thumbKey
        self.fNumber = fNumber
        self.focalLength = focalLength
        self.rating = rating
        self.source = source
        self.photoID = photoID
        self.favorite = favorite
        self.albumNames = albumNames
        self.ocrText = ocrText
        self.didOCR = didOCR
        self.visionLabels = visionLabels
        self.aestheticScore = aestheticScore
        self.faceCount = faceCount
        self.didClassify = didClassify
        self.imageQuality = imageQuality
        self.caption = caption
    }

    /// 照片图库来源的占位路径：给 assets.path 一个唯一且稳定的值，复用现有的去重与增量逻辑。
    public static func photosPath(for identifier: String) -> String {
        "photolibrary://asset/\(identifier)"
    }

    /// 扩展名。照片图库来源没有真实路径，从展示文件名里取。
    public var fileExtension: String {
        (fileName as NSString).pathExtension.lowercased()
    }

    /// 是否来自系统照片图库：这类记录没有可取的文件，位置相关操作要分支。
    public var isFromPhotos: Bool { source == .photos }

    /// 排序与分组用的时间：优先 EXIF 拍摄时间，缺失时退回文件修改时间。
    public var displayDate: Date { takenAt ?? mtime }

    public var fileURL: URL { URL(fileURLWithPath: path) }

    public var pixelText: String { "\(width) × \(height)" }

    public var hasLocation: Bool { gpsLat != nil && gpsLon != nil }

    public var aspectRatio: Double? {
        guard height > 0 else { return nil }
        return Double(width) / Double(height)
    }
}

/// 一个标签。颜色是固定调色板的键名，界面侧映射成实际颜色。
public struct PhotoTag: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let name: String
    public let color: String

    public init(id: Int64, name: String, color: String) {
        self.id = id
        self.name = name
        self.color = color
    }

    /// 新标签自动分配的调色板。
    public static let palette = ["blue", "green", "orange", "pink", "purple", "teal", "indigo", "red", "yellow", "gray"]
}

/// 扫描阶段回传给界面的进度。
public struct ScanProgress: Sendable {
    public enum Phase: String, Sendable {
        case enumerating = "枚举文件"
        case indexing = "读取元数据"
        case finished = "完成"
    }

    public var phase: Phase
    public var scanned: Int
    public var total: Int
    public var added: Int
    public var removed: Int

    public init(phase: Phase, scanned: Int = 0, total: Int = 0, added: Int = 0, removed: Int = 0) {
        self.phase = phase
        self.scanned = scanned
        self.total = total
        self.added = added
        self.removed = removed
    }

    public var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, Double(scanned) / Double(total))
    }
}

/// 画面质量的两个原始指标，都由本地灰度梯度算出，数值都在 0–1。
public struct ImageQuality: Hashable, Sendable {
    /// 平均梯度幅度：越高越清晰，模糊图接近 0。
    public let sharpness: Double
    /// 强边缘像素占比：接近 0 说明画面几乎没有细节（纯色、纯背景）。
    public let edgeDensity: Double

    public init(sharpness: Double, edgeDensity: Double) {
        self.sharpness = sharpness
        self.edgeDensity = edgeDensity
    }

    /// 从索引里存的 "sharpness,edgeDensity" 解析。
    public init?(payload: String) {
        let parts = payload.split(separator: ",")
        guard parts.count == 2,
              let sharpness = Double(parts[0]),
              let edgeDensity = Double(parts[1]) else { return nil }
        self.init(sharpness: sharpness, edgeDensity: edgeDensity)
    }

    public var payload: String {
        String(format: "%.4f,%.4f", locale: Locale(identifier: "en_US_POSIX"),
               sharpness, edgeDensity)
    }
}

/// 支持的图片扩展名。默认只索引静态图片，视频留到后续里程碑。
public enum SupportedMedia {
    public static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "webp", "gif", "bmp",
    ]

    public static var contentTypeDescription: String { "JPEG / PNG / HEIC / TIFF / WebP / GIF" }
}

// MARK: - AI 分析

/// 后台 AI 分析的类型。结果统一写进 `asset_ai` 表，按 kind 隔离。
public enum AIKind: String, CaseIterable, Sendable {
    case ocr
    case classify
    case aesthetics
    case faces
    case quality
    case featurePrint
    case caption

    public var title: String {
        switch self {
        case .ocr: return "识别文字"
        case .classify: return "识别内容"
        case .aesthetics: return "评估美感"
        case .faces: return "识别人脸"
        case .quality: return "评估清晰度"
        case .featurePrint: return "提取相似特征"
        case .caption: return "生成描述"
        }
    }

    /// 引擎版本。识别参数变化时加一，旧版本结果会在下次运行时被重算。
    /// 这里是纯常量：人脸特征来源（系统整图特征 / 本机模型）装拆时由上层显式作废结果，
    /// 避免在取版本号时顺带扫描、编译模型目录。
    public var version: Int {
        switch self {
        case .ocr: return 1
        case .classify: return 2
        case .aesthetics: return 1
        case .faces: return 4
        case .quality: return 1
        case .featurePrint: return 1
        case .caption: return 1
        }
    }
}

/// 一条写回索引的 AI 分析结果。
public struct AIResult: Sendable {
    public let assetID: Int64
    public let kind: AIKind
    /// `kind == .ocr` 时是纯文本（可能为空串，表示图里确实没有文字）。
    public let payload: String
    /// `kind == .faces` 时附带的逐脸特征，用于人物聚类；其他 kind 为空。
    public let faces: [FacePrint]
    /// `kind == .featurePrint` 时的整图特征向量，用于相似照片检索；其他 kind 为空。
    public let featureVector: [Float]

    public init(assetID: Int64, kind: AIKind, payload: String,
                faces: [FacePrint] = [], featureVector: [Float] = []) {
        self.assetID = assetID
        self.kind = kind
        self.payload = payload
        self.faces = faces
        self.featureVector = featureVector
    }
}

/// 人脸特征的来源：系统整图特征（按画面相似）或外部人脸模型（按身份相似）。
public enum FaceDescriptor: String, Sendable {
    case scene
    case face
}

/// 一张人脸的本地特征：归一化人脸框、拍摄质量、系统特征向量与界面用的小头像缓存键。
public struct FacePrint: Sendable {
    public let box: CGRect
    public let quality: Double
    public let vector: [Float]
    public let faceKey: String
    public let descriptor: FaceDescriptor

    public init(box: CGRect, quality: Double, vector: [Float], faceKey: String,
                descriptor: FaceDescriptor) {
        self.box = box
        self.quality = quality
        self.vector = vector
        self.faceKey = faceKey
        self.descriptor = descriptor
    }
}

/// 索引里的一行人脸记录，供人物聚类使用。
public struct FaceRecord: Sendable {
    public let id: Int64
    public let assetID: Int64
    public let quality: Double
    public let vector: [Float]
    public let faceKey: String
    public let personID: Int64?
    public let descriptor: FaceDescriptor

    public init(id: Int64, assetID: Int64, quality: Double,
                vector: [Float], faceKey: String, personID: Int64?,
                descriptor: FaceDescriptor) {
        self.id = id
        self.assetID = assetID
        self.quality = quality
        self.vector = vector
        self.faceKey = faceKey
        self.personID = personID
        self.descriptor = descriptor
    }
}

/// 一个聚类出来的人物。name 为空表示还没命名。
public struct Person: Identifiable, Sendable {
    public let id: Int64
    public let name: String
    public let faceCount: Int
    public let coverFaceKey: String?

    public init(id: Int64, name: String, faceCount: Int, coverFaceKey: String?) {
        self.id = id
        self.name = name
        self.faceCount = faceCount
        self.coverFaceKey = coverFaceKey
    }
}

/// 待做 AI 分析的照片，只需要引擎实际用到的字段。
public struct AIPendingAsset: Sendable {
    public let id: Int64
    public let path: String
    public let thumbKey: String
    public let isFromPhotos: Bool
    /// 照片图库来源的 localIdentifier；文件来源为空。
    public let photoID: String?

    public init(id: Int64, path: String, thumbKey: String, isFromPhotos: Bool,
                photoID: String? = nil) {
        self.id = id
        self.path = path
        self.thumbKey = thumbKey
        self.isFromPhotos = isFromPhotos
        self.photoID = photoID
    }
}

/// AI 分析进度，回传给界面显示。
public struct AIProgress: Sendable {
    public var kind: AIKind
    public var scanned: Int
    public var total: Int
    public var failed: Int

    public init(kind: AIKind, scanned: Int = 0, total: Int = 0, failed: Int = 0) {
        self.kind = kind
        self.scanned = scanned
        self.total = total
        self.failed = failed
    }

    public var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, Double(scanned) / Double(total))
    }
}

// MARK: - 隔离区

/// 一条隔离记录：文件的原始位置与隔离区位置。
public struct QuarantineEntry: Sendable {
    public let assetID: Int64
    public let batch: String
    public let originalPath: String
    public let quarantinePath: String
    public let fileSize: Int64
    public let movedAt: Date

    public init(assetID: Int64, batch: String, originalPath: String,
                quarantinePath: String, fileSize: Int64, movedAt: Date) {
        self.assetID = assetID
        self.batch = batch
        self.originalPath = originalPath
        self.quarantinePath = quarantinePath
        self.fileSize = fileSize
        self.movedAt = movedAt
    }
}

/// 最近一批隔离的概况，用于「还原上一批」。
public struct QuarantineSummary: Sendable {
    public let batch: String
    public let count: Int
    public let bytes: Int64
    public let movedAt: Date

    public init(batch: String, count: Int, bytes: Int64, movedAt: Date) {
        self.batch = batch
        self.count = count
        self.bytes = bytes
        self.movedAt = movedAt
    }
}

// MARK: - 智能相册

/// 智能相册的查询条件。全部对内存里的索引求值，不生成复杂 SQL；
/// 旧版本存档缺字段时按默认值解码，保证相册不会因为加字段而失效。
public struct SmartAlbumQuery: Codable, Hashable, Sendable {
    /// 关键词，匹配文件名、路径、相机、镜头、识别文字与内容标签。
    public var search: String
    /// 必须同时具备这些标签。
    public var tagIDs: [Int64]
    /// 命中任意一个人物即可。
    public var personIDs: [Int64]
    /// 最低星级，0 表示不限。
    public var minimumRating: Int
    /// 最低美感分；nil 表示不限。
    public var minimumAesthetic: Double?
    /// 只看记录了 GPS 的照片。
    public var hasGPS: Bool
    /// 只看照片图库里标了收藏的。
    public var favoritesOnly: Bool
    /// 相册名，空串表示不限。
    public var albumName: String

    public init(search: String = "", tagIDs: [Int64] = [], personIDs: [Int64] = [],
                minimumRating: Int = 0, minimumAesthetic: Double? = nil,
                hasGPS: Bool = false, favoritesOnly: Bool = false, albumName: String = "") {
        self.search = search
        self.tagIDs = tagIDs
        self.personIDs = personIDs
        self.minimumRating = minimumRating
        self.minimumAesthetic = minimumAesthetic
        self.hasGPS = hasGPS
        self.favoritesOnly = favoritesOnly
        self.albumName = albumName
    }

    private enum CodingKeys: String, CodingKey {
        case search, tagIDs, personIDs, minimumRating, minimumAesthetic, hasGPS, favoritesOnly, albumName
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = SmartAlbumQuery()
        search = try container.decodeIfPresent(String.self, forKey: .search) ?? fallback.search
        tagIDs = try container.decodeIfPresent([Int64].self, forKey: .tagIDs) ?? fallback.tagIDs
        personIDs = try container.decodeIfPresent([Int64].self, forKey: .personIDs) ?? fallback.personIDs
        minimumRating = try container.decodeIfPresent(Int.self, forKey: .minimumRating) ?? fallback.minimumRating
        minimumAesthetic = try container.decodeIfPresent(Double.self, forKey: .minimumAesthetic)
        hasGPS = try container.decodeIfPresent(Bool.self, forKey: .hasGPS) ?? fallback.hasGPS
        favoritesOnly = try container.decodeIfPresent(Bool.self, forKey: .favoritesOnly) ?? fallback.favoritesOnly
        albumName = try container.decodeIfPresent(String.self, forKey: .albumName) ?? fallback.albumName
    }
}

/// 一条保存下来的智能相册。
public struct SmartAlbum: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let name: String
    public let query: SmartAlbumQuery

    public init(id: Int64, name: String, query: SmartAlbumQuery) {
        self.id = id
        self.name = name
        self.query = query
    }
}

/// 智能相册的求值：条件之间取交集，全部在内存里算完。
public enum SmartAlbumEvaluator {
    public static func matchedIDs(for query: SmartAlbumQuery,
                                  in assets: [PhotoAsset],
                                  tagAssignments: [Int64: Set<Int64>],
                                  personAssetIDs: [Int64: Set<Int64>]) -> Set<Int64> {
        let needle = query.search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var personAssets: Set<Int64>?
        if !query.personIDs.isEmpty {
            var union = Set<Int64>()
            for personID in query.personIDs {
                if let ids = personAssetIDs[personID] { union.formUnion(ids) }
            }
            personAssets = union
        }

        var out = Set<Int64>()
        for asset in assets {
            if !needle.isEmpty {
                let hit = asset.fileName.lowercased().contains(needle)
                    || asset.path.lowercased().contains(needle)
                    || (asset.camera?.lowercased().contains(needle) ?? false)
                    || (asset.lens?.lowercased().contains(needle) ?? false)
                    || (asset.ocrText?.lowercased().contains(needle) ?? false)
                    || (asset.caption?.lowercased().contains(needle) ?? false)
                    || asset.visionLabels.contains { $0.lowercased().contains(needle) }
                    || asset.albumNames.contains { $0.lowercased().contains(needle) }
                guard hit else { continue }
            }
            if query.minimumRating > 0, asset.rating < query.minimumRating { continue }
            if let minimum = query.minimumAesthetic,
               (asset.aestheticScore ?? -1) < minimum { continue }
            if query.hasGPS, !asset.hasLocation { continue }
            if query.favoritesOnly, !asset.favorite { continue }
            if !query.albumName.isEmpty, !asset.albumNames.contains(query.albumName) { continue }
            if !query.tagIDs.isEmpty {
                let owned = tagAssignments[asset.id] ?? []
                guard query.tagIDs.allSatisfy({ owned.contains($0) }) else { continue }
            }
            if let personAssets, !personAssets.contains(asset.id) { continue }
            out.insert(asset.id)
        }
        return out
    }
}
