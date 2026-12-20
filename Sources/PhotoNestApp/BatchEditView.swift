import SwiftUI
import AppKit
import PhotoNestCore

/// 网格下方悬浮的多选操作胶囊：数量 + 美化 + 修复 + 导出 + 删除 + 更多。
struct SelectionBar: View {
    @Environment(AppState.self) private var state

    var body: some View {
        HStack(spacing: 8) {
            Text("已选 \(state.selection.count) 张")
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()

            Divider().frame(height: 14)

            Button {
                state.openBatchEdit(.beautify)
            } label: {
                Label("优化", systemImage: "wand.and.stars")
            }
            .help("自动美化或老照片修复；打开面板后可切换处理方式，原图不会改写")

            Menu {
                ForEach(EditExportFormat.allCases) { format in
                    Button("导出为 \(format.title)") {
                        state.exportSelectedEdits(format: format)
                    }
                }
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("把编辑结果另存到「图片 › PhotoNest Exports」，不覆盖原图")

            Button {
                Task { await state.deleteSelection() }
            } label: {
                Label("删除", systemImage: "trash")
            }
            .help("本地文件移入隔离区，可还原；照片图库来源会先弹确认框，再从图库删除并同步 iCloud")

            Menu {
                Button("还原编辑") { state.revertSelectedEdits() }
                Divider()
                Button("全选") { state.selectAllVisible() }
                Button("清除选择") { state.clearSelection() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(state.isMultiSelectMode ? "多选模式：单击加选 · ⇧ 连选 · ⌫ 删除" : "⌘ 加选 · ⇧ 连选 · ⌫ 删除")
        }
        .font(.system(size: 12))
        .buttonStyle(.borderless)
        .fixedSize()
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay {
            Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
    }
}

/// 批量编辑面板：左边原图、右边效果，调整强度后一次应用到所有选中照片。
struct BatchEditView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    @State private var strength: Double = 1
    @State private var beforeImage: NSImage?
    @State private var afterImage: NSImage?
    @State private var previewAssetID: Int64?
    @State private var showsAdvanced = false

    private var kind: EditKind { state.batchKind }

    private var representative: PhotoAsset? {
        if let previewAssetID,
           let hit = state.selectedAssets.first(where: { $0.id == previewAssetID }) {
            return hit
        }
        return state.selectedAssets.first
    }

    private var currentRecipe: EditRecipe? {
        guard let id = representative?.id, var recipe = state.pendingRecipes[id] else { return nil }
        // 滑块是上限：美学分选出的轻强度配方不被默认 100% 覆盖。
        recipe.strength = min(recipe.strength, strength)
        return recipe
    }

    private var notes: [String] {
        representative.flatMap { state.pendingRecipes[$0.id]?.notes } ?? []
    }

    private var canApply: Bool {
        !state.isAnalyzingEdits && !state.pendingRecipes.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            preview
            Divider()
            controls
        }
        .frame(width: 980, height: 720)
        .task(id: previewTaskKey) { await reloadPreview() }
    }

    // MARK: - 顶部

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: kind.symbol)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 3) {
                Text(kind.title)
                    .font(AppFont.headline)
                Text(kind.summary)
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Picker("处理方式", selection: Binding(
                get: { state.batchKind },
                set: { newValue in
                    guard newValue != state.batchKind else { return }
                    state.batchKind = newValue
                    state.analyzeSelection(kind: newValue)
                })) {
                ForEach(EditKind.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)
            .disabled(state.isAnalyzingEdits)
        }
        .padding(16)
    }

    // MARK: - 前后对比

    private var preview: some View {
        HStack(spacing: 12) {
            previewPane(title: "原图", image: beforeImage)
            previewPane(title: "效果", image: afterImage)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .underPageBackgroundColor))
        .overlay {
            if state.isAnalyzingEdits {
                VStack(spacing: 8) {
                    ProgressView(value: state.editProgress?.fraction ?? 0)
                        .frame(width: 220)
                    Text("正在分析 \(state.editProgress?.done ?? 0)/\(state.editProgress?.total ?? 0)")
                        .font(AppFont.caption)
                }
                .padding(14)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            } else if afterImage == nil {
                Text("这批照片没有可应用的调整")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func previewPane(title: String, image: NSImage?) -> some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .controlBackgroundColor))
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Text(title)
                .font(AppFont.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 底部控制

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !notes.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checklist")
                        .foregroundStyle(.secondary)
                    Text(notes.joined(separator: " · "))
                        .font(AppFont.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            DisclosureGroup(isExpanded: $showsAdvanced) {
                HStack(spacing: 16) {
                    Toggle("自动拉直", isOn: Binding(
                        get: { state.batchStraighten },
                        set: { state.setBatchOptions(straighten: $0) }))
                        .toggleStyle(.checkbox)
                        .help("按画面里的地平线轻微拉直，只处理 0.7°–5° 的歪斜")
                    Toggle("人像增强", isOn: Binding(
                        get: { state.batchPortrait },
                        set: { state.setBatchOptions(portrait: $0) }))
                        .toggleStyle(.checkbox)
                        .disabled(kind == .restore)
                        .help("分离主体与背景：主体轻提亮、背景压暗；人脸做很轻的磨皮（只对自动美化生效）")
                    Toggle("外部模型", isOn: Binding(
                        get: { state.batchCoreML },
                        set: { state.setBatchOptions(coreML: $0) }))
                        .toggleStyle(.checkbox)
                        .disabled(state.coreMLModelName == nil)
                        .help(state.coreMLModelName.map {
                            "用「\($0)」做细节增强；模型来自 Application Support/PhotoNest/Models"
                        } ?? "把图片进、图片出的 Core ML 模型（.mlmodelc）放进 Application Support/PhotoNest/Models 并重启 App")
                    Spacer()
                }
                .font(AppFont.caption)
                .padding(.top, 6)
                .disabled(state.isAnalyzingEdits)
            } label: {
                Text("高级选项")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Text("强度上限")
                    .font(AppFont.caption)
                Slider(value: $strength, in: 0.2...1)
                    .frame(width: 200)
                Text("\(Int(strength * 100))%")
                    .font(AppFont.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                Spacer(minLength: 8)

                Text("本次将应用到 \(state.pendingRecipes.count) 张")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)

                Button("取消") {
                    state.cancelBatchEdit()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    if state.applyBatchEdit(strength: strength) { dismiss() }
                } label: {
                    Text("应用到 \(state.pendingRecipes.count) 张")
                        .frame(minWidth: 90)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canApply)
            }

            Text("编辑只记录参数，原图不会被修改；导出时另存副本。拉直、主体分离、人脸磨皮都由系统 Vision 在本地完成，「人像增强」只对自动美化生效；划痕与破损需要外部 AI 模型，当前版本不处理。")
                .font(AppFont.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(3)
        }
        .padding(16)
    }

    // MARK: - 预览加载

    private var previewTaskKey: String {
        // 用实际代表照片 id 而不是 previewAssetID：避免 reload 内写 previewAssetID 触发任务自我重启。
        "\(representative?.id ?? -1)-\(strength)-\(state.batchKind.rawValue)-\(state.batchStraighten)-\(state.batchPortrait)-\(state.batchCoreML)-\(state.pendingRecipes.count)-\(state.isAnalyzingEdits)"
    }

    private func reloadPreview() async {
        guard let asset = representative else { return }
        if previewAssetID != asset.id {
            previewAssetID = asset.id
            beforeImage = nil
            afterImage = nil
        }

        if beforeImage == nil {
            let loaded = await EditPreviewCache.shared.loadOriginal(asset: asset, maxPixel: 1100)
            // 旧任务完成时新强度的任务可能已经写好结果，过期结果直接丢弃。
            guard !Task.isCancelled, representative?.id == asset.id else { return }
            beforeImage = loaded
        }
        guard currentRecipe != nil else {
            afterImage = nil
            return
        }
        // 拖动强度滑块时短暂去抖：新值到达会取消旧任务，避免把中间强度全部排队渲染。
        try? await Task.sleep(nanoseconds: 80_000_000)
        guard !Task.isCancelled, let latestRecipe = currentRecipe else { return }
        let loadedAfter = await EditPreviewCache.shared.load(asset: asset, recipe: latestRecipe, maxPixel: 1100)
        guard !Task.isCancelled, representative?.id == asset.id else { return }
        afterImage = loadedAfter
    }
}
