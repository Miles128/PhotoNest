import AppKit
import PhotoNestCore

extension AppState {
    // MARK: - 标签

    func tags(for asset: PhotoAsset) -> [PhotoTag] {
        guard let ids = tagAssignments[asset.id] else { return [] }
        return tags.filter { ids.contains($0.id) }
    }

    func createTag(named name: String) -> PhotoTag? {
        guard let tag = library?.createTag(named: name) else { return nil }
        tags = library?.tags() ?? tags
        return tag
    }

    func addTag(_ tag: PhotoTag, to asset: PhotoAsset) {
        library?.addTag(tag, to: asset)
        tagCounts = library?.tagCounts() ?? tagCounts
        tagAssignments = library?.tagAssignments() ?? tagAssignments
        invalidateVisible()
    }

    func removeTag(_ tag: PhotoTag, from asset: PhotoAsset) {
        library?.removeTag(tag, from: asset)
        tagCounts = library?.tagCounts() ?? tagCounts
        tagAssignments = library?.tagAssignments() ?? tagAssignments
        invalidateVisible()
    }

    func deleteTag(_ tag: PhotoTag) {
        guard let library else { return }
        guard library.deleteTag(tag) else {
            Self.log.error("删除标签失败: \(tag.name, privacy: .public)")
            errorMessage = "删除标签失败，请稍后重试。"
            return
        }
        if selectedTagID == tag.id { selectedTagID = nil }
        reload([.tags, .smartAlbums])
    }

    // MARK: - 人物

    func selectPerson(_ person: Person) {
        selectedPersonID = selectedPersonID == person.id ? nil : person.id
        clearSelection()
    }

    /// 重新聚类：全库人脸在内存里算完，再按重叠度把旧人物名字带回来。
    /// 只在用户点「重新整理」或人脸识别结束后调用，不做后台常驻计算。
    func clusterPeople() {
        // 后台人脸分析正在删改 asset_face 时先不聚类：等分析结束会自动触发一次，
        // 避免用半新半旧的人脸快照覆盖/丢失人物归属。
        guard let library, !isClusteringPeople, !isAnalyzing, !isScanning else { return }
        isClusteringPeople = true
        Task.detached(priority: .utility) {
            // 模型可能刚放进 Models 目录或刚被撤掉：重新扫一次，分组与待识别数量都以最新来源为准。
            // 编译模型可能要几秒，放在后台做，不卡界面。
            CoreMLEnhancer.shared.reload()
            let modelName = CoreMLEnhancer.shared.faceEmbedderName
            var didApply = false
            for _ in 0..<2 {
                let clusters = PersonClusterer.clusters(from: library.faces())
                // 全库人脸的分组回写也放到后台，避免几万条 UPDATE 卡住界面。
                // 返回 false 说明期间人脸行被替换过，基于最新人脸重算一次。
                if library.applyPersonClusters(clusters) {
                    didApply = true
                    break
                }
            }
            let applied = didApply
            await MainActor.run {
                self.faceModelName = modelName
                self.syncFaceEngineMode()
                self.isClusteringPeople = false
                if applied { self.reload(.people) } else {
                    Self.log.error("人物聚类连续两次遇到人脸数据变更，暂未写回；稍后可再点一次重新整理")
                }
            }
        }
    }

    func renamePerson(_ person: Person, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        library?.renamePerson(id: person.id, name: trimmed)
        people = library?.people() ?? people
    }

    // MARK: - 评分

    /// 给照片打星。只改索引，不碰原图；内存里的副本同步更新，连续按星不会整库重读。
    func setRating(_ rating: Int, for assets: [PhotoAsset]) {
        guard !assets.isEmpty else { return }
        let clamped = max(0, min(5, rating))
        let ids = Set(assets.map(\.id))
        guard let library else { return }
        guard library.setRating(clamped, assetIDs: Array(ids)) else {
            Self.log.error("保存星级失败: \(ids.count) 张")
            errorMessage = "保存评分失败，请稍后重试。"
            return
        }
        applyRatingInMemory(clamped, ids: ids)
        invalidateVisible()
    }

    // MARK: - 智能相册

    func openSmartAlbumEditor(_ album: SmartAlbum? = nil) {
        editingSmartAlbum = album
        isSmartAlbumEditorPresented = true
    }

    /// 保存后直接选中这条相册，用户能立刻看到命中结果。
    func saveSmartAlbum(name: String, query: SmartAlbumQuery) {
        guard let library else { return }
        guard let saved = library.saveSmartAlbum(id: editingSmartAlbum?.id, name: name, query: query) else {
            errorMessage = "智能相册保存失败：名称不能为空。"
            return
        }
        smartAlbums = library.smartAlbums()
        editingSmartAlbum = nil
        selectedSmartAlbumID = saved.id
        clearSelection()
        invalidateVisible()
    }

    func deleteSmartAlbum(_ album: SmartAlbum) {
        library?.deleteSmartAlbum(id: album.id)
        if selectedSmartAlbumID == album.id { selectedSmartAlbumID = nil }
        smartAlbums = library?.smartAlbums() ?? smartAlbums
        invalidateVisible()
    }

    // MARK: - 相似照片

    /// 用这张照片的整图特征在索引里找相近的照片；目标还没索引时顺手补算这一张。
    func findSimilar(to asset: PhotoAsset) {
        guard let library else { return }
        // 相似检索独占筛选条：先清掉标签、相册、人物和智能相册，避免结果被叠加条件藏住。
        selectedTagID = nil
        selectedAlbum = nil
        selectedPersonID = nil
        selectedSmartAlbumID = nil
        similarGeneration += 1
        let generation = similarGeneration
        similarSourceID = asset.id
        similarSourceName = asset.fileName
        let distanceLimit = cleanupThresholds.similarSearchDistance
        Task.detached(priority: .userInitiated) {
            var vector = library.featureVector(for: asset.id)
            if vector == nil, let computed = library.makeAIEngine().featureVector(for: asset) {
                library.saveFeatureVector(computed, for: asset.id)
                vector = computed
            }
            guard let vector else {
                await MainActor.run {
                    // 只有当前请求还能出头时才能报错/清筛选，旧请求不能覆盖新结果。
                    guard generation == self.similarGeneration, self.similarSourceID == asset.id else { return }
                    self.errorMessage = "读不出这张照片，无法提取相似特征。"
                    self.similarAssetIDs = nil
                    self.similarSourceID = nil
                    self.similarSourceName = nil
                    self.invalidateVisible()
                }
                return
            }
            // 距离阈值来自设置（默认 0.45）：同场景通常 0.29–0.45，不同场景 0.53 以上。
            let hits = library.nearestFeatures(to: vector, limit: 120, excluding: asset.id)
                .filter { $0.distance <= distanceLimit }
            let ids = Set(hits.map(\.assetID)).union([asset.id])
            await MainActor.run {
                guard generation == self.similarGeneration, self.similarSourceID == asset.id else { return }
                self.similarAssetIDs = ids
                self.selection = [asset.id]
                self.selectionAnchor = asset.id
                self.invalidateVisible()
                if hits.isEmpty {
                    self.notice = "索引里没有找到相近的照片。先在侧栏「智能 › 建立相似索引」把整库跑一遍，再试一次。"
                }
            }
        }
    }

    func clearSimilar() {
        similarGeneration += 1
        similarAssetIDs = nil
        similarSourceID = nil
        similarSourceName = nil
        invalidateVisible()
    }

    // MARK: - 快速审片

    /// 把审片结果一次性写回：打分只改索引，标记的本地文件移入隔离区（可还原）。
    @discardableResult
    func applyCulling(ratings: [Int64: Int],
                      rejects: [PhotoAsset]) async -> (rated: Int, quarantined: Int, skipped: Int) {
        let grouped = Dictionary(grouping: ratings, by: { $0.value })
        for (value, entries) in grouped {
            let ids = Set(entries.map(\.key))
            setRating(value, for: assets.filter { ids.contains($0.id) })
        }
        let locals = rejects.filter { !$0.isFromPhotos }
        let outcome = locals.isEmpty ? nil : await quarantine(locals)
        let moved = outcome?.moved ?? 0
        return (ratings.count, moved, rejects.count - moved)
    }

    // MARK: - 规则

    /// 编辑器里改规则时实时给出的命中数。停用的规则不会应用到任何照片。
    func previewCount(for rule: PhotoRule) -> Int {
        guard rule.enabled else { return 0 }
        return RuleEngine.matchedIDs(for: rule, in: assets).count
    }

    func saveRule(_ rule: PhotoRule) {
        guard let library else { return }
        guard library.saveRule(rule) else {
            Self.log.error("保存规则失败: \(rule.name, privacy: .public)")
            errorMessage = "保存规则失败，请稍后重试。"
            return
        }
        rules = library.rules()
    }

    func deleteRule(_ rule: PhotoRule) {
        guard let library else { return }
        guard library.deleteRule(rule) else {
            Self.log.error("删除规则失败: \(rule.name, privacy: .public)")
            errorMessage = "删除规则失败，请稍后重试。"
            return
        }
        reload([.rules, .assets, .tags])
    }

    func applyRule(_ rule: PhotoRule) {
        guard let library else { return }
        guard library.applyRule(rule) else {
            Self.log.error("应用规则失败: \(rule.name, privacy: .public)")
            errorMessage = "应用规则失败，请稍后重试。"
            return
        }
        reload([.rules, .assets, .tags])
    }
}
