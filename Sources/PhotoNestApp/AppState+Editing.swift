import AppKit
import PhotoNestCore

extension AppState {
    // MARK: - 批量编辑

    /// 单张照片一键美化：分析完直接写配方，不弹面板。只存参数，原图不动。
    func beautifySingle(_ asset: PhotoAsset) {
        guard !beautifyingAssets.contains(asset.id) else { return }
        beautifyingAssets.insert(asset.id)
        let options = EditOptions(straighten: batchStraighten, portrait: batchPortrait,
                                  aesthetics: true, coreML: batchCoreML)
        Task.detached(priority: .userInitiated) {
            let analyzed = EditEngine.shared.analyze(asset: asset, kind: .beautify, options: options)
            await MainActor.run {
                self.beautifyingAssets.remove(asset.id)
                guard var recipe = analyzed else {
                    self.errorMessage = "读不出这张照片：原件可能被移动，或还在 iCloud 上没下载。"
                    return
                }
                guard recipe.isEffective else {
                    self.notice = "这张照片没有需要调整的地方。"
                    return
                }
                recipe.strength = min(1, max(0.2, recipe.strength))
                guard let library = self.library else { return }
                guard library.saveEdits([(assetID: asset.id, recipe: recipe)]) else {
                    Self.log.error("保存美化配方失败: asset=\(asset.id, privacy: .public)")
                    self.errorMessage = "保存编辑配方失败，请稍后重试。"
                    return
                }
                self.reload(.edits)
            }
        }
    }

    /// 点选：默认单选；⌘ 加选或取消，⇧ 按网格顺序连选。
    func select(_ asset: PhotoAsset, modifiers: NSEvent.ModifierFlags = []) {
        if modifiers.contains(.shift), let anchor = selectionAnchor,
           let start = visibleAssets.firstIndex(where: { $0.id == anchor }),
           let end = visibleAssets.firstIndex(where: { $0.id == asset.id }) {
            let range = start <= end ? start...end : end...start
            selection.formUnion(visibleAssets[range].map(\.id))
            return
        }
        if modifiers.contains(.command) {
            if selection.contains(asset.id) {
                selection.remove(asset.id)
            } else {
                selection.insert(asset.id)
            }
            selectionAnchor = asset.id
            return
        }
        selection = [asset.id]
        selectionAnchor = asset.id
    }

    func clearSelection() {
        selection.removeAll()
        selectionAnchor = nil
    }

    func selectAllVisible() {
        selection = Set(visibleAssets.map(\.id))
        selectionAnchor = visibleAssets.first?.id
    }

    /// 打开某一类批量编辑：面板立刻出现，分析在后台逐张跑。
    func openBatchEdit(_ kind: EditKind) {
        guard !selectedAssets.isEmpty else { return }
        batchKind = kind
        pendingRecipes = [:]
        isBatchEditPresented = true
        analyzeSelection(kind: kind)
    }

    /// 切换「自动拉直」「人像增强」「外部模型」后重新分析，旧结果立刻作废。
    func setBatchOptions(straighten: Bool? = nil, portrait: Bool? = nil, coreML: Bool? = nil) {
        if let straighten { batchStraighten = straighten }
        if let portrait { batchPortrait = portrait }
        if let coreML { batchCoreML = coreML }
        analyzeSelection(kind: batchKind)
    }

    func analyzeSelection(kind: EditKind) {
        let targets = selectedAssets
        guard !targets.isEmpty else { return }
        // 上一轮分析（比如刚切了处理方式）直接作废，避免旧结果覆盖新任务。
        editTask?.cancel()
        editGeneration += 1
        let generation = editGeneration

        isAnalyzingEdits = true
        pendingRecipes = [:]
        editProgress = EditProgress(done: 0, total: targets.count)
        let options = EditOptions(straighten: batchStraighten, portrait: batchPortrait,
                                  aesthetics: true, coreML: batchCoreML)
        editTask = Task.detached(priority: .userInitiated) {
            let engine = EditEngine.shared
            var collected: [Int64: EditRecipe] = [:]
            var index = 0
            let chunkSize = 3

            while index < targets.count {
                if Task.isCancelled { return }
                let slice = Array(targets[index..<min(index + chunkSize, targets.count)])
                let batch = await withTaskGroup(of: (Int64, EditRecipe?).self) { group -> [(Int64, EditRecipe?)] in
                    for asset in slice {
                        group.addTask {
                            // 取消后正在排队的单张也不要再跑，缩短「停止」的响应时间。
                            if Task.isCancelled { return (asset.id, nil) }
                            return (asset.id, engine.analyze(asset: asset, kind: kind, options: options))
                        }
                    }
                    var results: [(Int64, EditRecipe?)] = []
                    for await result in group {
                        results.append(result)
                    }
                    return results
                }
                if Task.isCancelled { return }
                for (id, recipe) in batch {
                    // 没有实际改动的空配方不入库：否则会凭空显示「还原编辑」并拖慢网格。
                    if let recipe, recipe.isEffective { collected[id] = recipe }
                }

                let snapshot = collected
                let done = min(index + chunkSize, targets.count)
                await MainActor.run {
                    guard generation == self.editGeneration else { return }
                    self.pendingRecipes = snapshot
                    self.editProgress = EditProgress(done: done, total: targets.count)
                }
                index += chunkSize
            }

            await MainActor.run {
                guard generation == self.editGeneration else { return }
                self.isAnalyzingEdits = false
                self.editProgress = nil
                self.editTask = nil
            }
        }
    }

    func cancelBatchEdit() {
        editTask?.cancel()
        editTask = nil
        editGeneration += 1
        isAnalyzingEdits = false
        editProgress = nil
        pendingRecipes = [:]
        isBatchEditPresented = false
    }

    /// 把本次分析结果写进索引。只存参数，不碰原图，随时可以还原。
    /// 返回 false 表示写入失败：面板保持打开、待应用结果保留，方便重试。
    @discardableResult
    func applyBatchEdit(strength: Double) -> Bool {
        guard let library, !pendingRecipes.isEmpty else { return false }
        let clamped = min(1, max(0.2, strength))
        let entries: [(assetID: Int64, recipe: EditRecipe)] = pendingRecipes.map { pair in
            var adjusted = pair.value
            // 滑块是上限：美学分选出的 75% 等轻强度配方在默认 100% 下仍保持原强度，不把选优结果覆盖掉。
            adjusted.strength = min(adjusted.strength, clamped)
            return (assetID: pair.key, recipe: adjusted)
        }
        let saved = library.saveEdits(entries)
        if !saved {
            Self.log.error("批量保存编辑配方失败，共 \(entries.count) 条")
            errorMessage = "批量保存编辑配方失败，请稍后重试。"
            return false
        }
        let count = entries.count
        let title = batchKind.title
        editTask?.cancel()
        editTask = nil
        editGeneration += 1
        isAnalyzingEdits = false
        editProgress = nil
        pendingRecipes = [:]
        isBatchEditPresented = false
        reload(.edits)
        notice = "已为 \(count) 张照片应用\(title)"
        return true
    }

    func revertSelectedEdits() {
        guard let library else { return }
        let ids = selectedAssets.compactMap { edits[$0.id] == nil ? nil : $0.id }
        guard !ids.isEmpty else {
            notice = "选中的照片没有可还原的编辑效果"
            return
        }
        guard library.clearEdits(assetIDs: ids) else {
            Self.log.error("还原编辑配方失败: \(ids.count) 张")
            errorMessage = "还原编辑失败，请稍后重试。"
            return
        }
        reload(.edits)
        notice = "已还原 \(ids.count) 张照片"
    }

    /// 导出编辑结果：始终另存副本，不覆盖原图。
    func exportSelectedEdits(format: EditExportFormat) {
        guard exportProgress == nil else { return }
        let items: [(asset: PhotoAsset, recipe: EditRecipe)] = selectedAssets.compactMap { asset in
            guard let recipe = edits[asset.id] else { return nil }
            return (asset, recipe)
        }
        guard !items.isEmpty else {
            errorMessage = "选中的照片还没有编辑效果。先做自动美化或老照片修复，再导出。"
            return
        }
        // 全是照片图库来源或文件已丢失时直接提示，不创建空的导出目录。
        let hasExportable = items.contains { item in
            !item.asset.isFromPhotos && FileManager.default.fileExists(atPath: item.asset.path)
        }
        guard hasExportable else {
            errorMessage = "没有导出任何照片：选中的编辑结果都来自照片图库或原文件已不存在。"
            return
        }

        let directory = Storage.newExportDirectory()
        exportProgress = EditProgress(done: 0, total: items.count)
        exportTask = Task.detached(priority: .userInitiated) {
            let outcome = EditExporter.shared.export(items, format: format, directory: directory) { done, total in
                Task { @MainActor in
                    self.exportProgress = EditProgress(done: done, total: total)
                }
            }
            await MainActor.run {
                self.exportProgress = nil
                self.exportTask = nil
                if outcome.exported > 0 {
                    NSWorkspace.shared.activateFileViewerSelecting([outcome.directory])
                    var message = "已导出 \(outcome.exported) 张到 \(outcome.directory.lastPathComponent)"
                    if outcome.skipped > 0 {
                        message += "，跳过 \(outcome.skipped) 张（照片图库来源或文件已不存在）"
                    }
                    if outcome.failed > 0 {
                        message += "，\(outcome.failed) 张失败"
                    }
                    self.notice = message
                } else {
                    self.errorMessage = "没有导出任何照片：\(outcome.skipped) 张来源不支持，\(outcome.failed) 张失败。"
                }
            }
        }
    }
}
