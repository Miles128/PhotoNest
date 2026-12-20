import Observation
import SwiftUI
import AppKit
import CoreLocation
import ImageIO
import os
import PhotoNestCore

enum PhotoSort: String, CaseIterable, Identifiable {
    case date, dateAscending, name, size, sizeAscending, aesthetic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .date: return "最新优先"
        case .dateAscending: return "最早优先"
        case .name: return "按文件名"
        case .size: return "从大到小"
        case .sizeAscending: return "从小到大"
        case .aesthetic: return "美感优先"
        }
    }
}

struct PhotoSection: Identifiable {
    let id: String
    let title: String
    let assets: [PhotoAsset]
}

/// 网格的分组方式。排序控制组内顺序，分组只负责切段；
/// `none` 把所有照片合并成一张连续网格，不做任何时间分段。
enum PhotoGrouping: String, CaseIterable, Identifiable {
    case none, date, month, category, size, location, camera, source

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "合并显示"
        case .date: return "按日期"
        case .month: return "按月份"
        case .category: return "按分类"
        case .size: return "按大小"
        case .location: return "按地区"
        case .camera: return "按相机"
        case .source: return "按来源"
        }
    }
}

/// 网格密度：紧凑 / 超紧凑是两档预设；捏合可连续调整目标缩略图宽度（pt），列数由可用宽度均分。
enum GridDensity: String, CaseIterable, Identifiable {
    case compact, ultraCompact

    var id: String { rawValue }

    var title: String {
        switch self {
        case .compact: return "紧凑"
        case .ultraCompact: return "超紧凑"
        }
    }

    var itemWidth: CGFloat {
        switch self {
        case .compact: return 98
        case .ultraCompact: return 82
        }
    }

    static let itemWidthRange: ClosedRange<CGFloat> = 56...280

    static func clampItemWidth(_ value: CGFloat) -> CGFloat {
        min(max(value, itemWidthRange.lowerBound), itemWidthRange.upperBound)
    }

    /// 缩略图越大间距略宽，保持紧凑但不会贴在一起。
    static func spacing(forItemWidth width: CGFloat) -> CGFloat {
        min(3, max(1, width / 60))
    }

    /// 超出范围时的阻尼宽度，和相册大图捏合一样越拉越沉，松手回弹。
    static func rubberBandItemWidth(_ raw: CGFloat) -> CGFloat {
        let lower = itemWidthRange.lowerBound
        let upper = itemWidthRange.upperBound
        if raw < lower {
            let overshoot = lower - raw
            return lower - (overshoot * 0.35) / (1 + overshoot * 0.02)
        }
        if raw > upper {
            let overshoot = raw - upper
            return upper + (overshoot * 0.3) / (1 + overshoot * 0.01)
        }
        return raw
    }
}

/// 连拍分组的进度，界面只用来显示「正在比较第几张」。
struct BurstProgress: Equatable {
    var done: Int
    var total: Int

    var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
}

@MainActor
@Observable
final class AppState {
    /// 影响网格结果的全部筛选条件；和缓存结果一起比对，条件没变就不重算。
    private struct VisibleKey: Equatable {
        var revision: Int
        var search: String
        var sort: PhotoSort
        var minimumRating: Int
        var smartAlbumID: Int64?
        var tagID: Int64?
        var album: String?
        var personID: Int64?
        /// 相似筛选的命中集合；漏掉它会让「查找相似」之后仍显示旧网格。
        var similarIDs: Set<Int64>?
    }

    /// 分组结果的缓存键：可见结果、分组方式或地区名数量变了才重建分段。
    private struct SectionsKey: Equatable {
        var visible: VisibleKey
        var grouping: PhotoGrouping
        var regionCount: Int
    }

    @ObservationIgnored private var dataRevision = 0
    @ObservationIgnored private var visibleKey: VisibleKey?
    @ObservationIgnored private var visibleCache: [PhotoAsset] = []
    @ObservationIgnored private var sectionsKey: SectionsKey?
    @ObservationIgnored private var sectionsCache: [PhotoSection] = []
    @ObservationIgnored private var smartCountCache: [Int64: (revision: Int, count: Int)] = [:]
    @ObservationIgnored private var derivedAnalysisGeneration = 0
    /// 增量刷新队列：把期间累积的数据域合并到下一轮加载，避免窄域刷新覆盖掉在途的全量刷新。
    @ObservationIgnored private var pendingReloadDomains: ReloadDomain = []
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    /// 派生分析的当前任务；连续多次 reload 只保留最后一次，避免重复全库计算。
    @ObservationIgnored private var derivedTask: Task<Void, Never>?
    /// 截图二维码的内容缓存，键是资产 id；缩略图换过（重新扫描）就重扫。
    @ObservationIgnored private var barcodeCache: [Int64: [String]] = [:]
    @ObservationIgnored private var barcodeCacheKeys: [Int64: String] = [:]

    /// 照片集合或派生数据变了（重新载入、打星、加标签、相似结果等），让缓存失效。
    func invalidateVisible() {
        dataRevision &+= 1
    }

    /// 只在内存副本里同步星级，避免整库重读；供打星与审片调用。
    func applyRatingInMemory(_ rating: Int, ids: Set<Int64>) {
        for index in assets.indices where ids.contains(assets[index].id) {
            assets[index].rating = rating
        }
    }

    private(set) var roots: [LibraryRoot] = []
    private(set) var assets: [PhotoAsset] = []
    var tags: [PhotoTag] = []
    var tagCounts: [Int64: Int] = [:]
    var tagAssignments: [Int64: Set<Int64>] = [:]
    /// 自动聚类出来的人物，按脸数从多到少。
    var people: [Person] = []
    /// 人物 id → 照片 id 集合，用来在网格里筛选。
    var personAssetIDs: [Int64: Set<Int64>] = [:]
    var isClusteringPeople = false
    var rules: [PhotoRule] = []
    /// 保存下来的智能相册，筛选条件在内存里求值。
    var smartAlbums: [SmartAlbum] = []
    /// 当前选中的智能相册；和标签、相册、人物、相似结果互斥。
    var selectedSmartAlbumID: Int64? {
        didSet {
            if selectedSmartAlbumID != nil {
                selectedTagID = nil
                selectedAlbum = nil
                selectedPersonID = nil
                clearSimilar()
            }
        }
    }
    /// 网格的最低星级筛选，0 表示不限。
    var minimumRating = 0
    var isSmartAlbumEditorPresented = false
    /// 正在编辑的智能相册；nil 表示新建。
    var editingSmartAlbum: SmartAlbum?
    /// 「查找相似」的命中集合；nil 表示没有在做相似筛选。
    var similarAssetIDs: Set<Int64>?
    var similarSourceID: Int64?
    var similarSourceName: String?
    var selectedPersonID: Int64? {
        didSet {
            if selectedPersonID != nil {
                selectedTagID = nil
                selectedAlbum = nil
                selectedSmartAlbumID = nil
                clearSimilar()
            }
        }
    }
    var selectedTagID: Int64? {
        didSet {
            if selectedTagID != nil {
                selectedAlbum = nil
                selectedPersonID = nil
                selectedSmartAlbumID = nil
                clearSimilar()
            }
        }
    }
    var selectedAlbum: String? {
        didSet {
            if selectedAlbum != nil {
                selectedTagID = nil
                selectedPersonID = nil
                selectedSmartAlbumID = nil
                clearSimilar()
            }
        }
    }
    var isRuleEditorPresented = false
    /// 网格里的多选集合。单选、连选、框选都写这里。
    var selection: Set<PhotoAsset.ID> = []
    /// 正在全屏预览大图的照片。
    var previewAsset: PhotoAsset?
    /// 右侧信息面板是否显示；未选中照片时自动隐藏。
    var isInspectorShown = true
    /// 网格目标缩略图宽度：捏合 / 滚轮连续调节，菜单预设会直接写入这里。
    var gridItemWidth: CGFloat = GridDensity.compact.itemWidth
    static let gridItemWidthKey = "photonest.gridItemWidth"
    var stickySectionHeaders = true
    /// 已经应用过的编辑配方，键是照片 id。
    private(set) var edits: [Int64: EditRecipe] = [:]
    /// 本次批量分析还没应用的配方。
    var pendingRecipes: [Int64: EditRecipe] = [:]
    var isBatchEditPresented = false
    var batchKind: EditKind = .beautify
    /// 批量编辑的「自动拉直」开关。
    var batchStraighten = true
    /// 批量编辑的「人像增强」开关：主体分离 + 人脸磨皮。
    var batchPortrait = true
    /// 批量编辑的「外部模型」开关：只在用户自己放了 Core ML 模型时可用。
    var batchCoreML = false
    /// 当前可用的外部 Core ML 模型名；nil 表示没放模型。
    private(set) var coreMLModelName: String?
    /// 当前可用的人脸特征模型名；nil 表示没放模型，人物按系统整图特征分组。
    var faceModelName: String?
    /// 正在一键美化的照片 id，用来在单张按钮上显示进度。
    var beautifyingAssets: Set<Int64> = []
    var isAnalyzingEdits = false
    var editProgress: EditProgress?
    var exportProgress: EditProgress?
    /// 完成类提示（批量应用、导出结果），和错误提示分开。
    var notice: String?
    var search = "" {
        didSet {
            // 输入地名时确保还没反查过的 GPS 分桶在后台补齐，地名一到结果会自动刷新。
            if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                startRegionGeocodingIfNeeded()
            }
        }
    }
    var sort: PhotoSort = .date
    /// 网格分组方式，默认合并显示；切到按地区时确保地名反查已启动。
    var grouping: PhotoGrouping = .none {
        didSet {
            if grouping == .location { startRegionGeocodingIfNeeded() }
        }
    }
    /// 多选模式：打开后单击即加选/取消，不用按住 ⌘。
    var isMultiSelectMode = false
    /// 经纬度分桶（0.1°）对应的地区名，逆地理结果缓存在 UserDefaults。
    private(set) var regionNames: [String: String] = [:]
    var isScanning = false
    var progress: ScanProgress?
    /// OCR 等后台分析的状态。
    var isAnalyzing = false
    var aiProgress: AIProgress?
    /// 还没做过文字识别的照片数。
    private(set) var ocrPendingCount = 0
    /// 还没做过内容识别的照片数。
    private(set) var classifyPendingCount = 0
    /// 还没做过美感评估的照片数。
    private(set) var aestheticPendingCount = 0
    /// 还没识别过人脸的照片数。
    private(set) var facePendingCount = 0
    /// 还没评估过清晰度的照片数。
    private(set) var qualityPendingCount = 0
    /// 还没提取过整图特征（相似检索用）的照片数。
    private(set) var featurePendingCount = 0
    /// 还没生成画面描述的照片数。只有本机跑着模型服务时才值得跑。
    private(set) var captionPendingCount = 0
    /// 疑似废片候选（判据全部在本地计算，只给建议）。
    private(set) var wasteCandidates: [WasteCandidate] = []
    /// 已识别的截图及其可复制信息（取件码、快递单号、验证码等）。
    private(set) var screenshotInfos: [ScreenshotInfo] = []
    /// 「问照片库」面板是否打开。
    var isAssistantPresented = false
    /// 统一设置面板是否打开。
    var isSettingsPresented = false
    /// 设置面板打开时落在哪一页：AI 与问答 / 清理与相似阈值。
    var settingsSection: SettingsSection = .assistant
    /// 问答链路的阶段性提示，面板上显示模型正在做什么。
    private(set) var assistantStage: String?
    /// 连拍/相似照片分组；结果会落库，输入没变时下次打开直接复用。
    var burstGroups: [BurstGroup] = []
    /// 分组进度；nil 表示没在分组。
    var burstProgress: BurstProgress?
    /// 全库重复照片分组；结果会落库，输入没变时下次打开直接复用。
    var duplicateGroups: [DuplicateGroup] = []
    /// 重复照片分组进度；nil 表示没在计算。
    var duplicateProgress: BurstProgress?
    /// 连拍、重复照片与查找相似共用的阈值；启动时从偏好设置读，设置页保存后立即生效。
    var cleanupThresholds = CleanupPreferences.load()
    /// 最近一批隔离，用于「还原上一批」。
    var quarantineSummary: QuarantineSummary?
    /// 清理中心当前页签；nil 表示面板未打开。
    var organizeTab: OrganizeCenterTab?
    /// 「相似与重复」页签内部当前看的是连拍还是重复。
    var similarityMode: SimilarityMode = .burst
    /// 人物管理弹窗是否打开（从侧栏「管理人物」或菜单进入）。
    var isPeopleManagerPresented = false
    /// 问答是否已经保存过配置；没配置时菜单里不显示「问照片库」。
    var assistantConfigured = AssistantPreferences.hasSavedConfiguration()
    /// 照片图库的授权状态，用来提示"受限访问"。
    private(set) var photosAccess: PhotosAccess = PhotosScanner.authorizationStatus()
    /// 已扫描到的相册名，规则编辑器用。
    private(set) var albumNames: [String] = []
    /// 每个相册里的照片数，侧栏展示用。
    private(set) var albumCounts: [String: Int] = [:]
    var errorMessage: String?

    /// 写入网格缩略图宽度，钳到可用范围并记住，下次启动恢复。
    func setGridItemWidth(_ width: CGFloat) {
        let clamped = GridDensity.clampItemWidth(width)
        guard abs(clamped - gridItemWidth) > 0.001 else { return }
        gridItemWidth = clamped
        UserDefaults.standard.set(Double(clamped), forKey: Self.gridItemWidthKey)
    }

    func setGridDensity(_ density: GridDensity) {
        setGridItemWidth(density.itemWidth)
    }

    /// 打开清理中心：有废片优先看废片，其次截图，最后落到相似与重复。
    func openCleanup() {
        if !wasteCandidates.isEmpty {
            organizeTab = .waste
        } else if !screenshotInfos.isEmpty {
            organizeTab = .screenshots
        } else {
            organizeTab = .similarity
        }
    }

    @ObservationIgnored let library: PhotoLibrary?
    @ObservationIgnored var scanTask: Task<Void, Never>?
    @ObservationIgnored var scanStop: AIStopSignal?
    @ObservationIgnored var aiTask: Task<Void, Never>?
    @ObservationIgnored var aiStop: AIStopSignal?
    @ObservationIgnored var selectionAnchor: PhotoAsset.ID?
    @ObservationIgnored var editTask: Task<Void, Never>?
    @ObservationIgnored var editGeneration = 0
    @ObservationIgnored var exportTask: Task<Void, Never>?
    @ObservationIgnored var burstTask: Task<Void, Never>?
    @ObservationIgnored var burstStop: AIStopSignal?
    /// 当前内存里这组结果对应的输入签名，用来判断照片或分析结果变化后是否要重算。
    @ObservationIgnored var burstSignature: String?
    @ObservationIgnored var duplicateTask: Task<Void, Never>?
    @ObservationIgnored var duplicateStop: AIStopSignal?
    /// 当前内存里重复照片分组对应的输入签名。
    @ObservationIgnored var duplicateSignature: String?
    /// 相似照片检索的请求代号：新请求或清除筛选后，旧后台结果自动作废。
    @ObservationIgnored var similarGeneration = 0
    @ObservationIgnored private var geocodeTask: Task<Void, Never>?
    /// 反查失败的分桶与失败时间：短时间内不反复重试，避免触发系统限流。
    @ObservationIgnored private var geocodeFailures: [String: Date] = [:]
    /// 图库照片的删除确认框是否显示。删除 iCloud 照片不可逆，必须单独确认。
    var isPhotosDeleteConfirmationPresented = false
    /// 本次确认框对应的图库照片快照：确认时删除这些，不随之后的改选漂移。
    var pendingPhotosDeletion: [PhotoAsset] = []
    /// 删除流程进行中，防止连按删除键并发执行。
    @ObservationIgnored var isDeletingSelection = false
    /// 确认框弹出前的本地隔离结果，确认或取消后一起提示。
    @ObservationIgnored var pendingDeletionNote = ""
    /// v2 起地名包含「国家 · 省/州 · 城市」层级；旧缓存只有单个城市名，直接重新反查一次。
    private static let regionCacheKey = "photonest.regionNames.v2"
    /// 上一次人脸分析所用的特征来源（系统整图特征 / 具体本机模型名），用来判断是否需要整库重算。
    /// 必须记模型名而不只是 scene/face：换用另一个人脸模型时特征空间也变了，同样要作废旧结果。
    private static let faceEngineModelKey = "photonest.faceEngineModel"
    static let log = Logger(subsystem: "com.photonest.app", category: "appstate")

    init() {
        do {
            library = try PhotoLibrary()
        } catch {
            library = nil
            errorMessage = error.localizedDescription
        }
        regionNames = UserDefaults.standard.dictionary(forKey: Self.regionCacheKey) as? [String: String] ?? [:]
        if let savedWidth = UserDefaults.standard.object(forKey: Self.gridItemWidthKey) as? Double {
            gridItemWidth = GridDensity.clampItemWidth(CGFloat(savedWidth))
        }
        reload()
        // 探测外部模型可能要扫描甚至编译 Models 目录，放到后台，避免首屏卡顿。
        Task.detached(priority: .utility) {
            let coreML = CoreMLEnhancer.shared.availableModelName()
            let face = CoreMLEnhancer.shared.faceEmbedderName
            await MainActor.run {
                self.coreMLModelName = coreML
                self.faceModelName = face
                // 装了模型就默认启用；它是可选的重活，用户可以在批量界面关掉。
                self.batchCoreML = coreML != nil
                self.syncFaceEngineMode()
            }
        }
    }

    /// 记住当前人脸特征来源；来源变了（装上/撤掉/换成另一个本机模型）就作废旧人脸结果，
    /// 让待识别数量立即反映，并在下次分析时按新特征重算。
    func syncFaceEngineMode() {
        let model = faceModelName ?? "scene"
        let stored = UserDefaults.standard.string(forKey: Self.faceEngineModelKey)
        guard stored != model else { return }
        UserDefaults.standard.set(model, forKey: Self.faceEngineModelKey)
        // 首次记录时现有结果本来就是按当前来源算的，不必重复作废。
        guard stored != nil, let library else { return }
        library.invalidateFaceAIResults()
        facePendingCount = library.pendingAICount(kind: .faces)
        reload()
    }

    // MARK: - 派生数据

    var selectedAsset: PhotoAsset? {
        // 优先用加选时的锚点，这样连续点选时检查器不会来回跳。
        if let anchor = selectionAnchor, selection.contains(anchor),
           let hit = assets.first(where: { $0.id == anchor }) {
            return hit
        }
        return assets.first { selection.contains($0.id) }
    }

    /// 当前选中的照片，按网格里的可见顺序排列。
    var selectedAssets: [PhotoAsset] {
        guard !selection.isEmpty else { return [] }
        return visibleAssets.filter { selection.contains($0.id) }
    }

    func isSelected(_ asset: PhotoAsset) -> Bool {
        selection.contains(asset.id)
    }

    var selectedTag: PhotoTag? {
        guard let selectedTagID else { return nil }
        return tags.first { $0.id == selectedTagID }
    }

    var selectedPerson: Person? {
        guard let selectedPersonID else { return nil }
        return people.first { $0.id == selectedPersonID }
    }

    var selectedSmartAlbum: SmartAlbum? {
        guard let selectedSmartAlbumID else { return nil }
        return smartAlbums.first { $0.id == selectedSmartAlbumID }
    }

    /// 某个智能相册当前命中的照片数，侧栏直接显示。
    func smartAlbumCount(_ album: SmartAlbum) -> Int {
        if let hit = smartCountCache[album.id], hit.revision == dataRevision {
            return hit.count
        }
        let count = SmartAlbumEvaluator.matchedIDs(for: album.query, in: assets,
                                                   tagAssignments: tagAssignments,
                                                   personAssetIDs: personAssetIDs).count
        smartCountCache[album.id] = (dataRevision, count)
        return count
    }

    var totalBytes: Int64 {
        assets.reduce(0) { $0 + $1.fileSize }
    }

    /// 网格、计数和筛选条共用一个缓存：筛选条件没变时直接复用上次结果，避免每次渲染都全库筛排。
    var visibleAssets: [PhotoAsset] {
        let key = currentVisibleKey()
        if key == visibleKey { return visibleCache }
        let list = computeVisibleAssets()
        visibleKey = key
        visibleCache = list
        return list
    }

    private func currentVisibleKey() -> VisibleKey {
        VisibleKey(revision: dataRevision,
                   search: search,
                   sort: sort,
                   minimumRating: minimumRating,
                   smartAlbumID: selectedSmartAlbumID,
                   tagID: selectedTagID,
                   album: selectedAlbum,
                   personID: selectedPersonID,
                   similarIDs: similarAssetIDs)
    }

    private func computeVisibleAssets() -> [PhotoAsset] {
        var list = assets
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // 先把所有筛选条件算成常量，最后只做一次过滤：10 万张时连续 6 次 filter
        // 会产生 6 份临时数组，单次过滤只多一份。
        let smartIDs = selectedSmartAlbum.map {
            SmartAlbumEvaluator.matchedIDs(for: $0.query, in: assets,
                                           tagAssignments: tagAssignments,
                                           personAssetIDs: personAssetIDs)
        }
        let ratingFloor = minimumRating
        let tagID = selectedTagID
        let album = selectedAlbum
        let personIDs = selectedPersonID.flatMap { personAssetIDs[$0] }
        let similar = similarAssetIDs
        let filtered = !needle.isEmpty || ratingFloor > 0 || smartIDs != nil
            || tagID != nil || album != nil || personIDs != nil || similar != nil

        if filtered {
            list = list.filter { asset in
                if !needle.isEmpty {
                    let hit = asset.fileName.lowercased().contains(needle)
                        || asset.path.lowercased().contains(needle)
                        || (asset.camera?.lowercased().contains(needle) ?? false)
                        || (asset.lens?.lowercased().contains(needle) ?? false)
                        || (asset.ocrText?.lowercased().contains(needle) ?? false)
                        || (asset.caption?.lowercased().contains(needle) ?? false)
                        || asset.visionLabels.contains { $0.lowercased().contains(needle) }
                        || asset.albumNames.contains { $0.lowercased().contains(needle) }
                        || (placeName(for: asset)?.lowercased().contains(needle) ?? false)
                    if !hit { return false }
                }
                if ratingFloor > 0, asset.rating < ratingFloor { return false }
                if let smartIDs, !smartIDs.contains(asset.id) { return false }
                if let similar, !similar.contains(asset.id) { return false }
                if let tagID, tagAssignments[asset.id]?.contains(tagID) != true { return false }
                if let album, !asset.albumNames.contains(album) { return false }
                if let personIDs, !personIDs.contains(asset.id) { return false }
                return true
            }
        }

        switch sort {
        case .date:
            list.sort { $0.displayDate > $1.displayDate }
        case .dateAscending:
            list.sort { $0.displayDate < $1.displayDate }
        case .name:
            list.sort { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
        case .size:
            list.sort {
                if $0.fileSize != $1.fileSize { return $0.fileSize > $1.fileSize }
                return $0.displayDate > $1.displayDate
            }
        case .sizeAscending:
            list.sort {
                // 大小未知（照片图库还没补到元数据，fileSize 为 0）始终沉到最后。
                let lhs = $0.fileSize > 0 ? $0.fileSize : Int64.max
                let rhs = $1.fileSize > 0 ? $1.fileSize : Int64.max
                if lhs != rhs { return lhs < rhs }
                return $0.displayDate > $1.displayDate
            }
        case .aesthetic:
            list.sort {
                let lhs = $0.aestheticScore ?? -1
                let rhs = $1.aestheticScore ?? -1
                if lhs != rhs { return lhs > rhs }
                return $0.displayDate > $1.displayDate
            }
        }
        return list
    }

    var sections: [PhotoSection] {
        let key = SectionsKey(visible: currentVisibleKey(), grouping: grouping,
                              regionCount: regionNames.count)
        if key == sectionsKey { return sectionsCache }
        let list = visibleAssets
        let result: [PhotoSection]
        switch grouping {
        case .none:
            result = [PhotoSection(id: "all", title: "全部照片", assets: list)]
        case .date:
            result = daySections(list)
        case .month:
            result = monthSections(list)
        case .category:
            result = labelSections(list, unknownTitle: "未识别分类") { asset in
                asset.visionLabels.first ?? "未识别分类"
            }
        case .size:
            result = sizeSections(list)
        case .location:
            result = locationSections(list)
        case .camera:
            result = labelSections(list, unknownTitle: "未知相机") { asset in
                guard let camera = asset.camera, !camera.isEmpty else { return "未知相机" }
                return camera
            }
        case .source:
            result = labelSections(list, unknownTitle: "其他位置") { asset in
                self.sourceTitle(for: asset)
            }
        }
        sectionsKey = key
        sectionsCache = result
        return result
    }

    /// 按天分段：组内仍按当前排序，最早优先时日期从旧到新。
    private func daySections(_ list: [PhotoAsset]) -> [PhotoSection] {
        var buckets: [String: [PhotoAsset]] = [:]
        for asset in list {
            buckets[Fmt.dayKey(asset.displayDate), default: []].append(asset)
        }
        let ascending = sort == .dateAscending
        return buckets.keys.sorted { ascending ? $0 < $1 : $0 > $1 }.compactMap { key in
            guard let items = buckets[key], let first = items.first else { return nil }
            return PhotoSection(id: key, title: Fmt.dayTitle(first.displayDate), assets: items)
        }
    }

    /// 按月份分段，类似 iPhone 照片的「月」视图。
    private func monthSections(_ list: [PhotoAsset]) -> [PhotoSection] {
        var buckets: [String: [PhotoAsset]] = [:]
        for asset in list {
            buckets[Fmt.monthKey(asset.displayDate), default: []].append(asset)
        }
        let ascending = sort == .dateAscending
        return buckets.keys.sorted { ascending ? $0 < $1 : $0 > $1 }.compactMap { key in
            guard let items = buckets[key], let first = items.first else { return nil }
            return PhotoSection(id: key, title: Fmt.monthTitle(first.displayDate), assets: items)
        }
    }

    /// 按文件大小分段：大图在前，未知大小沉到最后。
    private func sizeSections(_ list: [PhotoAsset]) -> [PhotoSection] {
        var buckets: [String: [PhotoAsset]] = [:]
        for asset in list {
            buckets[Self.sizeBucketTitle(for: asset), default: []].append(asset)
        }
        let known = sort == .sizeAscending ? Array(Self.sizeBucketOrder.reversed()) : Self.sizeBucketOrder
        return (known + ["大小未知"]).compactMap { title in
            guard let items = buckets[title], !items.isEmpty else { return nil }
            return PhotoSection(id: title, title: title, assets: items)
        }
    }

    private static let sizeBucketOrder = ["20 MB 以上", "5–20 MB", "1–5 MB", "500 KB–1 MB", "500 KB 以下"]

    private static func sizeBucketTitle(for asset: PhotoAsset) -> String {
        let size = asset.fileSize
        guard size > 0 else { return "大小未知" }
        if size >= 20_000_000 { return "20 MB 以上" }
        if size >= 5_000_000 { return "5–20 MB" }
        if size >= 1_000_000 { return "1–5 MB" }
        if size >= 500_000 { return "500 KB–1 MB" }
        return "500 KB 以下"
    }

    private func locationSections(_ list: [PhotoAsset]) -> [PhotoSection] {
        var buckets: [String: [PhotoAsset]] = [:]
        for asset in list {
            buckets[regionTitle(for: asset), default: []].append(asset)
        }
        return makeSections(buckets, unknownTitle: "未记录地点")
    }

    private func labelSections(_ list: [PhotoAsset], unknownTitle: String,
                               label: (PhotoAsset) -> String) -> [PhotoSection] {
        var buckets: [String: [PhotoAsset]] = [:]
        for asset in list {
            buckets[label(asset), default: []].append(asset)
        }
        return makeSections(buckets, unknownTitle: unknownTitle)
    }

    /// 分类分段：张数多的在前，未知/未识别的沉到最后。
    private func makeSections(_ buckets: [String: [PhotoAsset]],
                              unknownTitle: String) -> [PhotoSection] {
        buckets.keys.sorted { lhs, rhs in
            if (lhs == unknownTitle) != (rhs == unknownTitle) { return rhs == unknownTitle }
            let lhsCount = buckets[lhs]?.count ?? 0
            let rhsCount = buckets[rhs]?.count ?? 0
            if lhsCount != rhsCount { return lhsCount > rhsCount }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
        .map { PhotoSection(id: $0, title: $0, assets: buckets[$0] ?? []) }
    }

    /// 照片已反查到的地名；没有 GPS 或还没查到时为 nil。
    func placeName(for asset: PhotoAsset) -> String? {
        guard let lat = asset.gpsLat, let lon = asset.gpsLon else { return nil }
        return regionNames[Self.coordinateKey(lat: lat, lon: lon)]
    }

    /// 问答检索用的「照片 id → 地名」表，未反查到的照片不参与地名匹配。
    var placeNamesByAsset: [Int64: String] {
        var result: [Int64: String] = [:]
        for asset in assets {
            if let name = placeName(for: asset) { result[asset.id] = name }
        }
        return result
    }

    private func regionTitle(for asset: PhotoAsset) -> String {
        guard let lat = asset.gpsLat, let lon = asset.gpsLon else { return "未记录地点" }
        return placeName(for: asset) ?? Self.coordinateTitle(lat: lat, lon: lon)
    }

    /// 照片属于哪个来源：照片图库，或路径最长的那个根目录。
    private func sourceTitle(for asset: PhotoAsset) -> String {
        if asset.isFromPhotos { return "照片图库" }
        let match = roots
            .filter { asset.path.hasPrefix($0.path + "/") }
            .max { $0.path.count < $1.path.count }
        return match?.name ?? "其他位置"
    }

    private static func coordinateKey(lat: Double, lon: Double) -> String {
        String(format: "%.1f,%.1f", locale: Locale(identifier: "en_US_POSIX"), lat, lon)
    }

    private static func coordinateTitle(lat: Double, lon: Double) -> String {
        String(format: "%.1f°, %.1f°", locale: Locale(identifier: "en_US_POSIX"), lat, lon)
    }

    // MARK: - 地区名

    /// 逆地理只补还没名字的经纬度分桶，边查边写回缓存；有频率限制，每桶间隔 300ms。
    func startRegionGeocodingIfNeeded() {
        guard geocodeTask == nil else { return }
        let now = Date()
        let pending = Set(assets.compactMap { asset -> String? in
            guard let lat = asset.gpsLat, let lon = asset.gpsLon else { return nil }
            let key = Self.coordinateKey(lat: lat, lon: lon)
            guard regionNames[key] == nil else { return nil }
            // 刚失败过的分桶先晾一会儿，连续输入搜索词时不反复撞限流。
            if let failedAt = geocodeFailures[key], now.timeIntervalSince(failedAt) < 300 { return nil }
            return key
        })
        guard !pending.isEmpty else { return }

        geocodeTask = Task { [weak self] in
            var resolved: [String: String] = [:]
            for key in pending.sorted() {
                if Task.isCancelled { break }
                guard let self else { break }
                let parts = key.split(separator: ",")
                guard parts.count == 2,
                      let lat = Double(parts[0]), let lon = Double(parts[1]) else { continue }
                if let name = await Self.regionName(lat: lat, lon: lon) {
                    resolved[key] = name
                    self.geocodeFailures[key] = nil
                    // 边查边写回，搜索和分组不用等整库全部查完才生效。
                    if resolved.count >= 4 {
                        self.saveResolvedRegionNames(resolved)
                        resolved.removeAll(keepingCapacity: true)
                    }
                } else {
                    self.geocodeFailures[key] = Date()
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            guard let self else { return }
            self.saveResolvedRegionNames(resolved)
            self.geocodeTask = nil
        }
    }

    private func saveResolvedRegionNames(_ resolved: [String: String]) {
        guard !resolved.isEmpty else { return }
        regionNames.merge(resolved) { _, new in new }
        // 这份地名缓存跨目录共用并写进 UserDefaults；超过上限时只保留当前库用到的坐标，
        // 避免长年切换目录后无限增长。
        if regionNames.count > 1000 {
            let needed = Set(assets.compactMap { asset -> String? in
                guard let lat = asset.gpsLat, let lon = asset.gpsLon else { return nil }
                return Self.coordinateKey(lat: lat, lon: lon)
            })
            regionNames = regionNames.filter { needed.contains($0.key) }
        }
        UserDefaults.standard.set(regionNames, forKey: Self.regionCacheKey)
        // 地名会影响搜索结果与「按地区」分组，已算出的可见结果缓存要作废。
        invalidateVisible()
    }

    private nonisolated static func regionName(lat: Double, lon: Double) async -> String? {
        let geocoder = CLGeocoder()
        let location = CLLocation(latitude: lat, longitude: lon)
        return await withCheckedContinuation { continuation in
            geocoder.reverseGeocodeLocation(location) { placemarks, _ in
                let name = placemarks?.first.flatMap { mark in
                    PlaceNaming.compose(country: mark.country,
                                        administrativeArea: mark.administrativeArea,
                                        subAdministrativeArea: mark.subAdministrativeArea,
                                        locality: mark.locality)
                }
                continuation.resume(returning: name)
            }
        }
    }

    // MARK: - 动作

    /// 索引快照的数据域：只重读被改动的部分，避免编辑/打标等操作触发整库重载。
    struct ReloadDomain: OptionSet, Sendable {
        let rawValue: Int

        static let roots = ReloadDomain(rawValue: 1 << 0)
        static let assets = ReloadDomain(rawValue: 1 << 1)
        static let tags = ReloadDomain(rawValue: 1 << 2)
        static let people = ReloadDomain(rawValue: 1 << 3)
        static let rules = ReloadDomain(rawValue: 1 << 4)
        static let smartAlbums = ReloadDomain(rawValue: 1 << 5)
        static let edits = ReloadDomain(rawValue: 1 << 6)

        static let all: ReloadDomain = [.roots, .assets, .tags, .people, .rules, .smartAlbums, .edits]
    }

    /// 一次索引快照。数据库读取全部放后台线程，主线程只负责把结果写回状态。
    /// 未请求的域保持 nil，apply 时不会覆盖对应状态。
    private struct LibrarySnapshot: Sendable {
        let domains: ReloadDomain
        var roots: [LibraryRoot]? = nil
        var assets: [PhotoAsset]? = nil
        var tags: [PhotoTag]? = nil
        var tagCounts: [Int64: Int]? = nil
        var tagAssignments: [Int64: Set<Int64>]? = nil
        var people: [Person]? = nil
        var personAssetIDs: [Int64: Set<Int64>]? = nil
        var rules: [PhotoRule]? = nil
        var smartAlbums: [SmartAlbum]? = nil
        var edits: [Int64: EditRecipe]? = nil
        var albumNames: [String]? = nil
        var pending: [AIKind: Int]? = nil
        var quarantineSummary: QuarantineSummary? = nil
        var burstSnapshot: BurstSnapshot? = nil
        var duplicateSnapshot: DuplicateSnapshot? = nil

        init(domains: ReloadDomain) {
            self.domains = domains
        }

        static func load(from library: PhotoLibrary, domains: ReloadDomain) -> LibrarySnapshot {
            var snapshot = LibrarySnapshot(domains: domains)
            if domains.contains(.roots) {
                snapshot.roots = library.roots()
            }
            if domains.contains(.assets) {
                snapshot.assets = library.assets()
                snapshot.albumNames = library.albumNames()
                snapshot.pending = library.pendingAICounts()
                snapshot.quarantineSummary = library.latestQuarantineSummary()
                snapshot.burstSnapshot = library.burstSnapshot()
                snapshot.duplicateSnapshot = library.duplicateSnapshot()
            }
            if domains.contains(.tags) {
                snapshot.tags = library.tags()
                snapshot.tagCounts = library.tagCounts()
                snapshot.tagAssignments = library.tagAssignments()
            }
            if domains.contains(.people) {
                snapshot.people = library.people()
                snapshot.personAssetIDs = library.personAssetIDs()
            }
            if domains.contains(.rules) {
                snapshot.rules = library.rules()
            }
            if domains.contains(.smartAlbums) {
                snapshot.smartAlbums = library.smartAlbums()
            }
            if domains.contains(.edits) {
                snapshot.edits = library.edits()
            }
            return snapshot
        }
    }

    /// 异步重载索引，可按数据域增量刷新；连续请求会把数据域合并进下一轮加载，
    /// 保证窄域刷新不会丢弃尚未应用的全量刷新。
    func reload(_ domains: ReloadDomain = .all) {
        guard library != nil, !domains.isEmpty else { return }
        pendingReloadDomains.formUnion(domains)
        invalidateVisible()
        guard reloadTask == nil else { return }
        reloadTask = Task { [weak self] in
            guard let self else { return }
            await self.runReloadLoop()
        }
    }

    private func runReloadLoop() async {
        defer { reloadTask = nil }
        while !pendingReloadDomains.isEmpty {
            guard let library else { return }
            let domains = pendingReloadDomains
            pendingReloadDomains = []
            let snapshot = await Task.detached(priority: .userInitiated) {
                LibrarySnapshot.load(from: library, domains: domains)
            }.value
            guard !Task.isCancelled else { return }
            apply(snapshot, library: library)
        }
    }

    private func apply(_ snapshot: LibrarySnapshot, library: PhotoLibrary) {
        invalidateVisible()
        let domains = snapshot.domains
        photosAccess = PhotosScanner.authorizationStatus()
        if domains.contains(.roots) {
            roots = snapshot.roots ?? []
        }
        if domains.contains(.tags) {
            tags = snapshot.tags ?? []
            tagCounts = snapshot.tagCounts ?? [:]
            tagAssignments = snapshot.tagAssignments ?? [:]
            if let selectedTagID, !tags.contains(where: { $0.id == selectedTagID }) {
                self.selectedTagID = nil
            }
        }
        if domains.contains(.people) {
            people = snapshot.people ?? []
            personAssetIDs = snapshot.personAssetIDs ?? [:]
            if let selectedPersonID, !people.contains(where: { $0.id == selectedPersonID }) {
                self.selectedPersonID = nil
            }
        }
        if domains.contains(.rules) {
            rules = snapshot.rules ?? []
        }
        if domains.contains(.smartAlbums) {
            smartAlbums = snapshot.smartAlbums ?? []
            if let selectedSmartAlbumID, !smartAlbums.contains(where: { $0.id == selectedSmartAlbumID }) {
                self.selectedSmartAlbumID = nil
            }
        }
        if domains.contains(.edits) {
            edits = snapshot.edits ?? [:]
        }
        if domains.contains(.assets) {
            applyAssets(snapshot, library: library)
        }
    }

    private func applyAssets(_ snapshot: LibrarySnapshot, library: PhotoLibrary) {
        assets = snapshot.assets ?? []
        albumNames = snapshot.albumNames ?? []
        var counts: [String: Int] = [:]
        for asset in assets {
            for name in asset.albumNames { counts[name, default: 0] += 1 }
        }
        albumCounts = counts
        let pending = snapshot.pending ?? [:]
        ocrPendingCount = pending[.ocr] ?? 0
        classifyPendingCount = pending[.classify] ?? 0
        aestheticPendingCount = pending[.aesthetics] ?? 0
        facePendingCount = pending[.faces] ?? 0
        qualityPendingCount = pending[.quality] ?? 0
        featurePendingCount = pending[.featurePrint] ?? 0
        captionPendingCount = pending[.caption] ?? 0
        scheduleDerivedAnalysis()
        quarantineSummary = snapshot.quarantineSummary
        // 照片集合或打分输入变了，内存里的分组就对不上索引了：
        // 仅当落库快照确认剩余照片的评分输入全都没变（纯删除/隔离）才复用修剪结果；
        // 任一剩余照片的美感/清晰度/文件版本变了就整体作废重算，避免旧分数配新签名长期驻留。
        let featureThreshold = cleanupThresholds.burstFeatureDistance
        if !burstGroups.isEmpty,
           BurstDetector.signature(for: assets, featureThreshold: featureThreshold) != burstSignature {
            var reused = false
            if let snapshot = snapshot.burstSnapshot,
               let restored = BurstDetector.restore(from: snapshot, assets: assets,
                                                     featureThreshold: featureThreshold),
               !restored.needsRefresh {
                burstGroups = restored.groups
                let refreshed = BurstDetector.snapshot(from: restored.groups, assets: assets,
                                                       featureThreshold: featureThreshold)
                burstSignature = refreshed.signature
                if refreshed.signature != snapshot.signature || refreshed.groups.count != snapshot.groups.count {
                    if !library.saveBurstSnapshot(refreshed) {
                        Self.log.error("保存修剪后的连拍分组快照失败")
                    }
                }
                reused = true
            }
            if !reused {
                burstGroups = []
                burstSignature = nil
                // 面板正开着时重新分组，不让用户盯着空列表。
                if organizeTab == .similarity, similarityMode == .burst,
                   !isScanning, !isAnalyzing {
                    startBurstDetection()
                }
            }
        }
        // 重复照片同一套逻辑：照片集合或评分输入变了才失效；只有删除/隔离时修剪快照复用。
        let thresholds = cleanupThresholds
        if !duplicateGroups.isEmpty,
           DuplicateDetector.signature(for: assets, thresholds: thresholds) != duplicateSignature {
            var reused = false
            if let snapshot = snapshot.duplicateSnapshot,
               let restored = DuplicateDetector.restore(from: snapshot, assets: assets,
                                                        thresholds: thresholds),
               !restored.needsRefresh {
                duplicateGroups = restored.groups
                let refreshed = DuplicateDetector.snapshot(from: restored.groups, assets: assets,
                                                           thresholds: thresholds)
                duplicateSignature = refreshed.signature
                if refreshed.signature != snapshot.signature || refreshed.groups.count != snapshot.groups.count {
                    if !library.saveDuplicateSnapshot(refreshed) {
                        Self.log.error("保存修剪后的重复照片分组快照失败")
                    }
                }
                reused = true
            }
            if !reused {
                duplicateGroups = []
                duplicateSignature = nil
                if organizeTab == .similarity, similarityMode == .duplicate,
                   !isScanning, !isAnalyzing {
                    startDuplicateDetection()
                }
            }
        }
        if let selectedAlbum, !albumNames.contains(selectedAlbum) {
            self.selectedAlbum = nil
        }
        if !selection.isEmpty {
            let alive = Set(assets.map(\.id))
            selection = selection.intersection(alive)
            if let anchor = selectionAnchor, !selection.contains(anchor) {
                selectionAnchor = nil
            }
        }
        // 后台补齐 GPS 地名：分组和搜索都要用，首次反查后写进缓存，下次启动直接命中。
        startRegionGeocodingIfNeeded()
    }

    /// 废片、截图分类与截图里的二维码都是全库纯计算，放到后台跑；用代数丢弃已经过期的结果。
    /// 先发布纯文字分类，再异步补上二维码，避免二维码识别拖慢侧栏和列表。
    private func scheduleDerivedAnalysis() {
        derivedAnalysisGeneration &+= 1
        let generation = derivedAnalysisGeneration
        let snapshot = assets
        let cachedBarcodes = barcodeCache
        let cachedKeys = barcodeCacheKeys
        // 打星、AI 回写等动作会连续触发 reload：先短暂去抖，再放弃已被取代的任务。
        derivedTask?.cancel()
        derivedTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            let waste = WasteDetector.detect(in: snapshot)
            let baseScreenshots = ScreenshotAnalyzer.analyze(in: snapshot)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard generation == self.derivedAnalysisGeneration else { return }
                self.wasteCandidates = waste
                self.screenshotInfos = baseScreenshots
            }

            // 只扫截图：普通照片数量太大，逐张跑 Vision 码识别不划算。
            let screenshotAssets = snapshot.filter { ScreenshotAnalyzer.isScreenshot($0) }
            guard !screenshotAssets.isEmpty else { return }
            var barcodes: [Int64: [String]] = [:]
            var keys: [Int64: String] = [:]
            for asset in screenshotAssets {
                if Task.isCancelled { return }
                if cachedKeys[asset.id] == asset.thumbKey, let hit = cachedBarcodes[asset.id] {
                    barcodes[asset.id] = hit
                } else {
                    barcodes[asset.id] = Self.barcodePayloads(for: asset)
                }
                keys[asset.id] = asset.thumbKey
            }

            let screenshots = ScreenshotAnalyzer.analyze(in: snapshot, barcodes: barcodes)
            let scannedBarcodes = barcodes
            let scannedKeys = keys
            await MainActor.run {
                guard generation == self.derivedAnalysisGeneration else { return }
                self.barcodeCache = scannedBarcodes
                self.barcodeCacheKeys = scannedKeys
                self.screenshotInfos = screenshots
            }
        }
    }

    /// 读索引缓存的缩略图做码识别；读不到就当没有。
    private nonisolated static func barcodePayloads(for asset: PhotoAsset) -> [String] {
        let url = Storage.thumbnailURL(for: asset.thumbKey)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return [] }
        return BarcodeDetector.payloads(in: image)
    }

    // MARK: - 问照片库

    /// 只读问答：先本地检索描述，模型判断需要时才看几张图。
    /// 端点、模型、Key 和云端授权统一由 AssistantPreferences 提供，
    /// 这里不再自己读 UserDefaults，免得和设置页各存一份。
    func askLibrary(_ question: String) async throws -> String {
        guard library != nil else { throw AssistantError.libraryUnavailable }

        let config = AssistantPreferences.current()
        let people = LibrarySearch.peopleIndex(people: people, assetIDs: personAssetIDs)
        let assistant = PhotoAssistant(assets: assets, peopleByAsset: people,
                                       placesByAsset: placeNamesByAsset,
                                       imageLoader: { asset, maxPixel in
            await PhotoAssistant.jpegPreview(for: asset, maxPixel: maxPixel)
        })

        assistantStage = nil
        defer { assistantStage = nil }
        let answer = try await assistant.ask(question, config: config, onStage: { stage in
            Task { @MainActor in self.assistantStage = stage }
        })
        return answer.text
    }

    // MARK: - 截图信息

    /// 还没做过文字识别的截图数量，面板里用来提示先跑一次识别。
    var screenshotPendingOCRCount: Int {
        screenshotInfos.filter { !$0.asset.didOCR }.count
    }

    func screenshotInfo(for asset: PhotoAsset) -> ScreenshotInfo? {
        screenshotInfos.first { $0.id == asset.id }
    }

    /// 从截图面板跳回网格：清掉其它筛选，只把这张截图选中并定位到检查器。
    func revealInGrid(_ asset: PhotoAsset) {
        selectedTagID = nil
        selectedAlbum = nil
        selectedPersonID = nil
        selectedSmartAlbumID = nil
        clearSimilar()
        search = ""
        minimumRating = 0
        selection = [asset.id]
        selectionAnchor = asset.id
        organizeTab = nil
    }

    /// 打开系统设置里的照片隐私面板，受限授权时引导用户去补勾选。
    func openPhotosPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Photos")
        else { return }
        NSWorkspace.shared.open(url)
    }
}
