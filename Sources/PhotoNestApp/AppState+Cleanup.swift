import AppKit
import PhotoNestCore

extension AppState {
    // MARK: - 隔离区

    /// 把选中的照片移进隔离区，不做删除。返回 nil 表示库没打开或没有可处理的照片。
    /// 文件搬运在后台线程完成，调用方需要 await。
    @discardableResult
    func quarantine(_ assets: [PhotoAsset]) async -> QuarantineOutcome? {
        guard let library, !assets.isEmpty else { return nil }
        let outcome = await library.quarantine(assets)
        reload([.assets, .people])
        if outcome.insufficientSpace {
            Self.log.error("隔离区空间不足，本批 \(assets.count) 张未移动")
            errorMessage = "隔离区所在磁盘空间不足，本次没有移动照片。"
        }
        return outcome
    }

    // MARK: - 删除选中

    /// 图库照片的删除确认框是否显示。删除 iCloud 照片不可逆，必须单独确认。
    // 该属性声明在 AppState 主体里，扩展不能新增存储属性。

    /// 当前选中的全部照片。删除不依赖网格筛选，避免筛选后选中项被藏起来导致删不动。
    private var deletionTargets: [PhotoAsset] {
        assets.filter { selection.contains($0.id) }
    }

    /// 删除选中（⌫ 或 ⌘⌫）：本地文件直接进隔离区，图库照片先弹确认框。
    func deleteSelection() async {
        guard !selection.isEmpty, !isDeletingSelection else { return }
        isDeletingSelection = true
        defer { isDeletingSelection = false }
        // 目标在流程开始时一次锁定：隔离耗时期间改选不会影响本次要删的照片。
        let targets = deletionTargets
        let locals = targets.filter { !$0.isFromPhotos }
        let photos = targets.filter(\.isFromPhotos)

        var parts: [String] = []
        if !locals.isEmpty, let outcome = await quarantine(locals) {
            var text = "已把 \(outcome.moved) 张移入隔离区，可回收 \(Fmt.bytes(outcome.bytes))"
            if outcome.skipped > 0 { text += "，跳过 \(outcome.skipped) 张" }
            parts.append(text)
        }
        let note = parts.joined(separator: "；")

        if photos.isEmpty {
            if !note.isEmpty { notice = note }
        } else {
            pendingDeletionNote = note
            pendingPhotosDeletion = photos
            isPhotosDeleteConfirmationPresented = true
        }
    }

    func cancelPhotoDeletion() {
        pendingPhotosDeletion = []
        if !pendingDeletionNote.isEmpty { notice = pendingDeletionNote }
        pendingDeletionNote = ""
    }

    func confirmPhotoDeletion() async {
        guard !isDeletingSelection else { return }
        let photos = pendingPhotosDeletion.filter(\.isFromPhotos)
        pendingPhotosDeletion = []
        guard !photos.isEmpty else {
            cancelPhotoDeletion()
            return
        }
        isDeletingSelection = true
        defer { isDeletingSelection = false }
        var parts: [String] = []
        if !pendingDeletionNote.isEmpty { parts.append(pendingDeletionNote) }
        if let outcome = await deleteFromPhotosLibrary(photos) {
            var text = "已从照片图库删除 \(outcome.deleted) 张"
            if outcome.failed > 0 {
                text += "，失败 \(outcome.failed) 张"
                if let reason = outcome.errorText, !reason.isEmpty { text += "（\(reason)）" }
            }
            parts.append(text)
        }
        pendingDeletionNote = ""
        if !parts.isEmpty { notice = parts.joined(separator: "；") }
    }

    /// 从系统照片图库删除照片（会同步到 iCloud）。只处理图库来源，返回 nil 表示没有可删的。
    @discardableResult
    func deleteFromPhotosLibrary(_ assets: [PhotoAsset]) async -> PhotosDeleteOutcome? {
        guard let library else { return nil }
        let photos = assets.filter(\.isFromPhotos)
        guard !photos.isEmpty else { return nil }
        let outcome = await library.deleteFromPhotosLibrary(photos)
        reload([.assets, .people, .tags, .edits])
        return outcome
    }

    /// 还原最近一批隔离，然后把它们重新扫进索引。
    @discardableResult
    func restoreLatestQuarantine() async -> (restored: Int, failed: Int) {
        guard let library else { return (0, 0) }
        let result = await library.restoreLatestQuarantine()
        reload([.assets, .people])
        if result.restored > 0 {
            startScan()
        }
        return result
    }

    // MARK: - 阈值

    /// 保存设置页改的阈值并让旧分组失效：已落库的指纹继续复用，
    /// 连拍/重复页开着时立刻按新阈值重新分组，查找相似的旧结果也一并清掉。
    func applyCleanupThresholds(_ thresholds: CleanupThresholds) {
        let clamped = thresholds.clamped()
        guard !clamped.matches(cleanupThresholds) else { return }
        cleanupThresholds = clamped
        CleanupPreferences.save(clamped)
        let similarityOpen = organizeTab == .similarity
        let mode = similarityMode
        cancelBurstDetection()
        cancelDuplicateDetection()
        burstGroups = []
        burstSignature = nil
        duplicateGroups = []
        duplicateSignature = nil
        if similarAssetIDs != nil { clearSimilar() } else { invalidateVisible() }
        guard !isScanning, !isAnalyzing, similarityOpen else { return }
        if mode == .burst {
            startBurstDetection()
        } else {
            startDuplicateDetection()
        }
    }

    // MARK: - 连拍选优

    /// 打开面板时优先复用落库的分组结果，输入变了才现算。
    func startBurstDetectionIfNeeded() {
        guard burstGroups.isEmpty, burstProgress == nil else { return }
        let featureThreshold = cleanupThresholds.burstFeatureDistance
        guard let library, let snapshot = library.burstSnapshot(),
              let restored = BurstDetector.restore(from: snapshot, assets: assets,
                                                   featureThreshold: featureThreshold),
              !restored.needsRefresh else {
            startBurstDetection()
            return
        }
        burstGroups = restored.groups
        // 修剪过的结果顺手落库，下次打开可以直接命中，不用再全库重算。
        let refreshed = BurstDetector.snapshot(from: restored.groups, assets: assets,
                                               featureThreshold: featureThreshold)
        if refreshed.signature != snapshot.signature || refreshed.groups.count != snapshot.groups.count {
            if !library.saveBurstSnapshot(refreshed) {
                Self.log.error("保存连拍分组快照失败")
            }
        }
        burstSignature = refreshed.signature
    }

    /// 后台做连拍分组：时间邻近 + 特征向量相似，组内按美感与清晰度挑最佳。
    /// 结果落库，下次打开面板只要照片和分析结果没变就直接复用。
    func startBurstDetection() {
        guard burstProgress == nil else { return }
        let all = assets
        guard all.count >= 2 else { return }
        let featureThreshold = cleanupThresholds.burstFeatureDistance

        let stop = AIStopSignal()
        burstStop = stop
        burstGroups = []
        burstProgress = BurstProgress(done: 0, total: 0)
        burstTask?.cancel()
        burstTask = Task.detached(priority: .userInitiated) {
            let groups = BurstDetector.detect(in: all, featureThreshold: featureThreshold,
                                              onProgress: { done, total in
                Task { @MainActor in
                    guard self.burstStop === stop else { return }
                    self.burstProgress = BurstProgress(done: done, total: total)
                }
            }, shouldStop: { stop.isStopped })

            await MainActor.run {
                guard self.burstStop === stop else { return }
                let snapshot = BurstDetector.snapshot(from: groups, assets: all,
                                                      featureThreshold: featureThreshold)
                self.burstGroups = groups
                self.burstSignature = snapshot.signature
                if let library = self.library {
                    if !library.saveBurstSnapshot(snapshot) {
                        Self.log.error("保存连拍分组快照失败")
                    }
                }
                self.burstProgress = nil
                self.burstTask = nil
                self.burstStop = nil
            }
        }
    }

    /// 关掉面板就停止分组，避免后台继续占 CPU。
    func cancelBurstDetection() {
        burstStop?.requestStop()
        burstStop = nil
        burstTask?.cancel()
        burstTask = nil
        burstProgress = nil
    }

    // MARK: - 重复照片

    /// 打开面板时优先复用落库的分组结果，照片或输入有变化才重新算。
    func startDuplicateDetectionIfNeeded() {
        guard duplicateGroups.isEmpty, duplicateProgress == nil else { return }
        let thresholds = cleanupThresholds
        guard let library, let snapshot = library.duplicateSnapshot(),
              let restored = DuplicateDetector.restore(from: snapshot, assets: assets,
                                                       thresholds: thresholds),
              !restored.needsRefresh else {
            startDuplicateDetection()
            return
        }
        duplicateGroups = restored.groups
        let refreshed = DuplicateDetector.snapshot(from: restored.groups, assets: assets,
                                                   thresholds: thresholds)
        if refreshed.signature != snapshot.signature || refreshed.groups.count != snapshot.groups.count {
            if !library.saveDuplicateSnapshot(refreshed) {
                Self.log.error("保存重复照片分组快照失败")
            }
        }
        duplicateSignature = refreshed.signature
    }

    /// 后台做全库查重：先补齐内容哈希与画面指纹（没变的复用索引），再按三层规则分组。
    func startDuplicateDetection() {
        guard let library, duplicateProgress == nil else { return }
        let all = assets
        guard all.count >= 2 else { return }
        let thresholds = cleanupThresholds

        let stop = AIStopSignal()
        duplicateStop = stop
        duplicateGroups = []
        duplicateProgress = BurstProgress(done: 0, total: 0)
        duplicateTask?.cancel()
        duplicateTask = Task.detached(priority: .utility) {
            var fingerprints = library.duplicateFingerprints()
            let vectors = library.allFeatureVectors()
            let groups = DuplicateDetector.detect(
                in: all,
                thresholds: thresholds,
                fingerprints: &fingerprints,
                featureVectors: vectors,
                onProgress: { done, total in
                    Task { @MainActor in
                        guard self.duplicateStop === stop else { return }
                        self.duplicateProgress = BurstProgress(done: done, total: total)
                    }
                },
                onFingerprints: { updates in
                    library.saveDuplicateFingerprints(updates)
                },
                shouldStop: { stop.isStopped })

            await MainActor.run {
                guard self.duplicateStop === stop else { return }
                self.duplicateTask = nil
                self.duplicateStop = nil
                self.duplicateProgress = nil
                guard !stop.isStopped else {
                    self.duplicateGroups = []
                    return
                }
                let snapshot = DuplicateDetector.snapshot(from: groups, assets: all, thresholds: thresholds)
                self.duplicateGroups = groups
                self.duplicateSignature = snapshot.signature
                if !library.saveDuplicateSnapshot(snapshot) {
                    Self.log.error("保存重复照片分组快照失败")
                }
            }
        }
    }

    /// 关掉面板就停止计算；已提取的指纹已经落库，下次打开接着算。
    func cancelDuplicateDetection() {
        duplicateStop?.requestStop()
        duplicateStop = nil
        duplicateTask?.cancel()
        duplicateTask = nil
        duplicateProgress = nil
    }

    func reveal(_ asset: PhotoAsset) {
        guard !asset.isFromPhotos else { return }
        NSWorkspace.shared.activateFileViewerSelecting([asset.fileURL])
    }

    func open(_ asset: PhotoAsset) {
        guard !asset.isFromPhotos else { return }
        NSWorkspace.shared.open(asset.fileURL)
    }
}
