import Foundation

/// 一次隔离操作的结果。
public struct QuarantineOutcome: Sendable {
    public let batch: String
    public let moved: Int
    public let bytes: Int64
    /// 照片图库来源、文件已不存在或移动失败的数量。
    public let skipped: Int
    /// 隔离区所在磁盘空间不足，整批没有搬运。
    public let insufficientSpace: Bool

    public init(batch: String, moved: Int, bytes: Int64, skipped: Int,
                insufficientSpace: Bool = false) {
        self.batch = batch
        self.moved = moved
        self.bytes = bytes
        self.skipped = skipped
        self.insufficientSpace = insufficientSpace
    }
}

/// 库门面：把数据库、扫描器和存储目录包在一起，界面层只跟它打交道。
public final class PhotoLibrary: @unchecked Sendable {
    public let db: PhotoDatabase

    public init() throws {
        _ = Storage.supportDirectory
        db = try PhotoDatabase(url: Storage.databaseURL)
    }

    /// 直接注入已有数据库连接（自检 / 独立工具用），不触碰默认索引文件。
    public init(db: PhotoDatabase) {
        self.db = db
    }

    public func roots() -> [LibraryRoot] { db.roots() }

    @discardableResult
    public func addRoot(_ url: URL) -> LibraryRoot? {
        let normalized = URL(fileURLWithPath: url.path).standardizedFileURL.path
        let existing = db.roots().filter { !$0.isPhotosLibrary }
        // 已有完全相同的来源直接复用；不允许嵌套/重叠来源：
        // 同一文件归属两个 root 时，移除其中一个会连带删掉另一个来源的照片和元数据。
        // 比较时解析符号链接并忽略大小写：APFS 默认大小写不敏感，同一目录经不同写法或链接必须判为重叠。
        let key = Self.comparableRootPath(normalized)
        if let same = existing.first(where: {
            $0.path == normalized || Self.comparableRootPath($0.path) == key
        }) { return same }
        for root in existing {
            let other = Self.comparableRootPath(root.path)
            if Self.isSameOrContained(key, in: other) || Self.isSameOrContained(other, in: key) {
                return nil
            }
        }
        return db.addRoot(path: normalized)
    }

    /// 来源路径的比较形式：解析符号链接、标准化并转小写（宁严勿松，避免同一目录被登记两次）。
    private static func comparableRootPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
    }

    /// `path` 等于 `root` 或位于其内部。
    private static func isSameOrContained(_ path: String, in root: String) -> Bool {
        guard path != root else { return true }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(prefix)
    }

    /// 注册系统照片图库来源。授权由调用方负责，这里只登记来源。
    @discardableResult
    public func addPhotosRoot() -> LibraryRoot? {
        db.addPhotosRoot()
    }

    /// 已扫描到的相册名，供规则编辑器填写。
    public func albumNames() -> [String] {
        db.albumNames()
    }

    @discardableResult
    public func removeRoot(_ root: LibraryRoot) -> Bool {
        // 先删库、成功后再删缩略图与蒙版：反之库删除失败会留下永远补不回来的缺图记录。
        let paths = db.assetPaths(forRoot: root.id, includingQuarantined: true)
        let maskKeys = db.editMaskKeys(forAssetIDs: paths.map(\.id))
        guard db.removeRoot(id: root.id) else { return false }
        for item in paths {
            try? FileManager.default.removeItem(at: Storage.thumbnailURL(for: item.thumbKey))
        }
        for key in maskKeys {
            Storage.removeMask(key: key)
            EditEngine.loadMaskCacheEvict(key: key)
        }
        return true
    }

    public func assets() -> [PhotoAsset] { db.assets() }

    public func makeScanner() -> LibraryScanner { LibraryScanner(db: db) }

    // MARK: - 标签

    public func tags() -> [PhotoTag] { db.tags() }

    public func createTag(named name: String) -> PhotoTag? { db.createTag(named: name) }

    @discardableResult
    public func deleteTag(_ tag: PhotoTag) -> Bool { db.deleteTag(id: tag.id) }

    public func addTag(_ tag: PhotoTag, to asset: PhotoAsset) {
        db.assignTag(tag.id, toAsset: asset.id, source: .manual)
    }

    public func removeTag(_ tag: PhotoTag, from asset: PhotoAsset) {
        db.unassignTag(tag.id, fromAsset: asset.id)
    }

    public func tagAssignments() -> [Int64: Set<Int64>] { db.tagAssignments() }

    public func tagCounts() -> [Int64: Int] { db.tagCounts() }

    // MARK: - 人物

    public func faces() -> [FaceRecord] { db.faces() }
    public func people() -> [Person] { db.people() }
    public func personAssetIDs() -> [Int64: Set<Int64>] { db.personAssetIDs() }
    /// 回写聚类结果；返回 false 表示期间人脸被后台分析改动，本次结果已过期未写入。
    @discardableResult
    public func applyPersonClusters(_ clusters: [[FaceRecord]]) -> Bool {
        db.applyPersonClusters(clusters)
    }
    public func renamePerson(id: Int64, name: String) { db.renamePerson(id: id, name: name) }

    // MARK: - 规则

    public func rules() -> [PhotoRule] { db.rules() }

    @discardableResult
    public func saveRule(_ rule: PhotoRule) -> Bool { db.saveRule(rule) }

    @discardableResult
    public func deleteRule(_ rule: PhotoRule) -> Bool { db.deleteRule(id: rule.id) }

    /// 规则只写数据库：标签、评分、归属关系，不触碰原图。
    /// 停用的规则不新增命中，只撤掉它上次留下的标签与规则评分。
    @discardableResult
    public func applyRule(_ rule: PhotoRule) -> Bool {
        let saved = db.saveRule(rule)
        let ids = rule.enabled ? Array(RuleEngine.matchedIDs(for: rule, in: db.assets())) : []
        let applied = db.applyRule(rule, assetIDs: ids)
        return saved && applied
    }

    // MARK: - AI 分析

    public func makeAIEngine() -> AIEngine { AIEngine(db: db) }

    /// 还需要（重新）分析的照片数，用于界面提示。
    public func pendingAICount(kind: AIKind) -> Int { db.pendingAICount(kind: kind) }

    /// 所有分析类型的待处理数量，一次查询取回。
    public func pendingAICounts() -> [AIKind: Int] { db.pendingAICounts() }

    /// 人脸特征来源变化后作废旧结果，返回被作废的照片数。
    @discardableResult
    public func invalidateFaceAIResults() -> Int { db.invalidateFaceAIResults() }

    // MARK: - 评分与智能相册

    /// 手动打分，只写索引。返回 false 表示写入失败（界面不能把内存副本当成已保存）。
    @discardableResult
    public func setRating(_ rating: Int, assetIDs: [Int64]) -> Bool {
        db.setRating(rating, assetIDs: assetIDs)
    }

    public func smartAlbums() -> [SmartAlbum] { db.smartAlbums() }

    @discardableResult
    public func saveSmartAlbum(id: Int64?, name: String, query: SmartAlbumQuery) -> SmartAlbum? {
        db.saveSmartAlbum(id: id, name: name, query: query)
    }

    public func deleteSmartAlbum(id: Int64) { db.deleteSmartAlbum(id: id) }

    // MARK: - 相似照片

    public func featureVector(for assetID: Int64) -> [Float]? { db.featureVector(for: assetID) }

    public func featureCount() -> Int { db.featureCount() }

    public func nearestFeatures(to vector: [Float], limit: Int,
                                excluding: Int64?) -> [(assetID: Int64, distance: Float)] {
        db.nearestFeatures(to: vector, limit: limit, excluding: excluding)
    }

    /// 把单张照片的特征写进索引，接口和批量分析共用同一条落库路径。
    public func saveFeatureVector(_ vector: [Float], for assetID: Int64) {
        db.saveAIResults([AIResult(assetID: assetID, kind: .featurePrint,
                                   payload: String(vector.count),
                                   featureVector: vector)])
    }

    // MARK: - 连拍分组

    /// 上次保存的连拍/相似分组快照。
    public func burstSnapshot() -> BurstSnapshot? { db.burstSnapshot() }

    @discardableResult
    public func saveBurstSnapshot(_ snapshot: BurstSnapshot) -> Bool { db.saveBurstSnapshot(snapshot) }

    // MARK: - 重复照片

    /// 已落库的去重指纹，键是照片 id；没变过的照片不用重算。
    public func duplicateFingerprints() -> [Int64: AssetFingerprint] { db.duplicateFingerprints() }

    public func saveDuplicateFingerprints(_ fingerprints: [AssetFingerprint]) {
        db.saveDuplicateFingerprints(fingerprints)
    }

    /// 上次保存的重复照片分组快照。
    public func duplicateSnapshot() -> DuplicateSnapshot? { db.duplicateSnapshot() }

    @discardableResult
    public func saveDuplicateSnapshot(_ snapshot: DuplicateSnapshot) -> Bool {
        db.saveDuplicateSnapshot(snapshot)
    }

    /// 全库整图特征，供重复照片第三层近似判断使用。
    public func allFeatureVectors() -> [Int64: [Float]] { db.allFeatureVectors() }

    // MARK: - 编辑配方

    public func edits() -> [Int64: EditRecipe] { db.edits() }

    public func editCount() -> Int { db.editCount() }

    @discardableResult
    public func saveEdits(_ entries: [(assetID: Int64, recipe: EditRecipe)]) -> Bool { db.saveEdits(entries) }

    /// 清除编辑配方；只有数据库写入成功后才清理它引用的主体蒙版缓存文件。
    @discardableResult
    public func clearEdits(assetIDs: [Int64]) -> Bool {
        guard !assetIDs.isEmpty else { return true }
        // 先记下配方引用的主体蒙版，删记录成功后再清掉缓存文件。
        let existing = db.edits()
        guard db.clearEdits(assetIDs: assetIDs) else { return false }
        for id in assetIDs {
            if let key = existing[id]?.subjectMaskKey, !key.isEmpty {
                Storage.removeMask(key: key)
                EditEngine.loadMaskCacheEvict(key: key)
            }
        }
        return true
    }

    /// 把编辑结果导出为副本。只写新文件，不覆盖原图。
    public func exportEdits(_ items: [(asset: PhotoAsset, recipe: EditRecipe)],
                            format: EditExportFormat,
                            to directory: URL,
                            onProgress: (Int, Int) -> Void = { _, _ in }) -> EditExportOutcome {
        EditExporter.shared.export(items, format: format, directory: directory, onProgress: onProgress)
    }

    // MARK: - 隔离区

    /// 把文件移进隔离区（不做删除），并登记到索引里。
    /// 文件搬运放到后台线程执行，避免大批量或跨卷复制卡住界面；空间不足时整批跳过。
    /// 文件不存在、来源是照片图库、移动失败的都计入 skipped，不中断这一批。
    public func quarantine(_ assets: [PhotoAsset]) async -> QuarantineOutcome {
        let batch = Self.batchStamp(Date())
        let directory = Storage.quarantineDirectory.appendingPathComponent(batch, isDirectory: true)
        let fileManager = FileManager.default
        let locals = assets.filter { !$0.isFromPhotos && fileManager.fileExists(atPath: $0.path) }
        let baseSkipped = assets.count - locals.count

        return await Task.detached(priority: .utility) {
            // 隔离区可能和原图不在同一个卷，跨卷 moveItem 本质是复制+删除，先确认空间够用。
            // 同卷移动只是重命名，不占额外空间：只统计真正需要跨卷复制的文件大小。
            try? fileManager.createDirectory(at: Storage.quarantineDirectory,
                                             withIntermediateDirectories: true)
            let quarantineVolume = (try? Storage.quarantineDirectory.resourceValues(
                forKeys: [.volumeIdentifierKey]))?.volumeIdentifier
            var required: Int64 = 0
            for asset in locals {
                let source = URL(fileURLWithPath: asset.path)
                let sourceVolume = (try? source.resourceValues(
                    forKeys: [.volumeIdentifierKey]))?.volumeIdentifier
                let sameVolume = sourceVolume != nil && quarantineVolume != nil
                    && (sourceVolume as? NSObject)?.isEqual(quarantineVolume) == true
                if !sameVolume { required += asset.fileSize }
            }
            let capacity = (try? Storage.quarantineDirectory.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage
            if let capacity, required > 0, capacity < required {
                return QuarantineOutcome(batch: batch, moved: 0, bytes: 0,
                                         skipped: assets.count, insufficientSpace: true)
            }

            var entries: [QuarantineEntry] = []
            var skipped = baseSkipped
            var bytes: Int64 = 0

            for asset in locals {
                let source = URL(fileURLWithPath: asset.path)
                let destination = directory.appendingPathComponent("\(asset.id)_\(asset.fileName)")
                do {
                    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                    try fileManager.moveItem(at: source, to: destination)
                } catch {
                    skipped += 1
                    continue
                }
                bytes += asset.fileSize
                entries.append(QuarantineEntry(assetID: asset.id,
                                               batch: batch,
                                               originalPath: asset.path,
                                               quarantinePath: destination.path,
                                               fileSize: asset.fileSize,
                                               movedAt: Date()))
            }

            self.db.markQuarantined(entries)
            return QuarantineOutcome(batch: batch, moved: entries.count, bytes: bytes, skipped: skipped)
        }.value
    }

    public func latestQuarantineSummary() -> QuarantineSummary? {
        db.latestQuarantineSummary()
    }

    /// 还原最近可还原的一批：文件移回原位。原路径已有同名文件时跳过，绝不覆盖。
    /// 如果最新一批全部因冲突失败，会继续尝试更早的批次，避免一批冲突永远挡住历史批次。
    /// 搬运同样放到后台线程，避免大量文件还原时界面卡住。
    @discardableResult
    public func restoreLatestQuarantine() async -> (restored: Int, failed: Int) {
        let batches = db.quarantineBatches()
        guard !batches.isEmpty else { return (0, 0) }
        var totalRestored = 0
        var totalFailed = 0

        for summary in batches {
            let entries = db.quarantineEntries(batch: summary.batch)
            let result = await Task.detached(priority: .utility) { () -> (ids: [Int64], failed: Int) in
                let fileManager = FileManager.default
                var restoredIDs: [Int64] = []
                var failed = 0

                for entry in entries {
                    let source = URL(fileURLWithPath: entry.quarantinePath)
                    let destination = URL(fileURLWithPath: entry.originalPath)
                    guard fileManager.fileExists(atPath: source.path),
                          !fileManager.fileExists(atPath: destination.path),
                          Self.canRestore(into: destination, fileManager: fileManager) else {
                        failed += 1
                        continue
                    }
                    do {
                        try fileManager.createDirectory(at: destination.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                        try fileManager.moveItem(at: source, to: destination)
                        restoredIDs.append(entry.assetID)
                    } catch {
                        failed += 1
                    }
                }

                let directory = Storage.quarantineDirectory.appendingPathComponent(summary.batch, isDirectory: true)
                if let remaining = try? fileManager.contentsOfDirectory(atPath: directory.path), remaining.isEmpty {
                    try? fileManager.removeItem(at: directory)
                }
                return (restoredIDs, failed)
            }.value

            db.clearQuarantine(assetIDs: result.ids)
            totalRestored += result.ids.count
            totalFailed += result.failed
            // 这一批成功还原了至少一部分就停下，失败的留在原批次里供用户排查后重试。
            if !result.ids.isEmpty { break }
        }
        return (totalRestored, totalFailed)
    }

    /// 还原目标父目录可以补建，但绝不能在本机 /Volumes 下造一个假的挂载点目录：
    /// 外接盘没挂载时宁可在该条上失败，也不能把文件搬进空壳目录。
    private static func canRestore(into destination: URL, fileManager: FileManager) -> Bool {
        let parent = destination.deletingLastPathComponent()
        if fileManager.fileExists(atPath: parent.path) { return true }
        let components = parent.pathComponents
        if components.count >= 3, components[1] == "Volumes" {
            let mountPoint = "/Volumes/\(components[2])"
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: mountPoint, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
        return true
    }

    /// 批次号用时间戳，隔离区目录名对用户可见且天然有序。
    private static func batchStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    // MARK: - 照片图库删除

    /// 从系统照片图库删除（会同步到 iCloud）。删除成功后立刻清掉索引与缩略图，不等下一次扫描。
    /// 只处理照片图库来源；本地文件仍然走隔离区。
    public func deleteFromPhotosLibrary(_ assets: [PhotoAsset]) async -> PhotosDeleteOutcome {
        let photos = assets.filter { $0.isFromPhotos && $0.photoID != nil }
        guard !photos.isEmpty else { return PhotosDeleteOutcome(deleted: 0, failed: 0) }

        let outcome = await PhotosScanner.deleteAssets(identifiers: photos.compactMap(\.photoID))
        // 只清确认已从图库移除的标识：受限授权范围外或删除失败的照片必须留在索引里。
        let removed = Set(outcome.removedIdentifiers)
        let gone = photos.filter { asset in
            guard let identifier = asset.photoID else { return false }
            return removed.contains(identifier)
        }
        if !gone.isEmpty { purge(gone) }
        return outcome
    }

    /// 清掉已经不在图库里的照片记录、缩略图和配方蒙版缓存。
    private func purge(_ assets: [PhotoAsset]) {
        let existing = db.edits()
        db.deleteAssets(ids: assets.map(\.id))
        for asset in assets {
            try? FileManager.default.removeItem(at: Storage.thumbnailURL(for: asset.thumbKey))
            if let key = existing[asset.id]?.subjectMaskKey, !key.isEmpty {
                Storage.removeMask(key: key)
                EditEngine.loadMaskCacheEvict(key: key)
            }
        }
    }
}
