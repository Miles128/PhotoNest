import SwiftUI
import AppKit
import PhotoNestCore

/// 重复照片页签：内容完全一致、画面近乎相同、相似特征三层全库查重。
/// 组内按分辨率、拍摄信息与画面质量给出保留建议，其余默认勾选，移入隔离区后可还原。
struct DuplicateCleanupContent: View {
    @Environment(AppState.self) private var state

    @State private var selected: Set<Int64> = []
    @State private var didAutoSelect = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            content
            Divider()
            footer
        }
        .onAppear {
            if !state.duplicateGroups.isEmpty { autoSelectExtras() }
        }
        .onChange(of: state.duplicateGroups.count) { _, count in
            // 重新分组时列表先清空，这一步把「已自动勾选」重置，新结果出来后重新勾。
            if count == 0 {
                didAutoSelect = false
            } else {
                autoSelectExtras()
            }
        }
    }

    // MARK: - 顶栏

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text(thresholdSummary)
                .font(AppFont.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help("阈值在右上角滑块按钮或菜单「设置 › 清理与相似阈值」里修改；数值越小越严格")

            if state.featurePendingCount > 0 {
                Text("还有 \(state.featurePendingCount) 张未建相似特征，建立后可发现更多画面相近的照片")
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if !state.duplicateGroups.isEmpty {
                Text(summaryText)
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
    }

    private var thresholdSummary: String {
        let thresholds = state.cleanupThresholds
        let feature = String(format: "%.2f", thresholds.duplicateFeatureDistance)
        let gray = Int(thresholds.duplicateGrayLimit.rounded())
        return "查重阈值：指纹差异 ≤ \(thresholds.duplicateHamming)/64 · 灰度 ≤ \(gray) · 特征 ≤ \(feature)"
    }

    private var summaryText: String {
        let bytes = state.duplicateGroups.reduce(Int64(0)) { $0 + $1.reclaimableBytes }
        let count = state.duplicateGroups.count
        return bytes > 0 ? "共 \(count) 组 · 可回收 \(Fmt.bytes(bytes))" : "共 \(count) 组"
    }

    // MARK: - 列表

    @ViewBuilder
    private var content: some View {
        if let progress = state.duplicateProgress {
            VStack(spacing: 10) {
                if progress.total > 0 {
                    ProgressView(value: progress.fraction)
                        .frame(width: 240)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(progress.total > 0
                     ? "正在计算指纹与内容哈希 \(progress.done) / \(progress.total) 张"
                     : "正在整理重复照片…")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if state.duplicateGroups.isEmpty {
            ContentUnavailableView("没有发现重复照片",
                                   systemImage: "square.on.square",
                                   description: Text("没有找到内容相同或画面近乎相同的照片。先在「智能分析 › 高级」里建立相似索引后再试，还能发现同一场景相隔较久的近似画面。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(state.duplicateGroups.enumerated()), id: \.element.id) { index, group in
                        groupCard(group, index: index + 1)
                    }
                }
                .padding(16)
            }
        }
    }

    private func groupCard(_ group: DuplicateGroup, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("第 \(index) 组")
                    .font(AppFont.callout.weight(.medium))
                Label(group.match.title, systemImage: group.match.symbol)
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                Text(group.reclaimableBytes > 0
                     ? "\(group.items.count) 张 · 可回收 \(Fmt.bytes(group.reclaimableBytes))"
                     : "\(group.items.count) 张")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Text("建议保留 \(group.best.asset.fileName)")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(group.items) { item in
                        itemCard(item, isBest: item.id == group.best.id)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func itemCard(_ item: DuplicateItem, isBest: Bool) -> some View {
        let isOn = selected.contains(item.id)
        return Button {
            toggle(item.id)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                AssetThumb(asset: item.asset)
                    .frame(width: 132, height: 96)
                    .overlay(alignment: .topLeading) {
                        if isBest {
                            Text("保留")
                                .font(AppFont.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green, in: Capsule())
                                .padding(6)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if !isBest {
                            Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                                .font(AppFont.headline)
                                .foregroundStyle(isOn ? Color.accentColor : Color.white.opacity(0.92))
                                .shadow(color: .black.opacity(0.35), radius: 2)
                                .padding(6)
                        }
                    }
                Text(item.asset.fileName)
                    .font(AppFont.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: 132, alignment: .leading)
                Text(item.reason)
                    .font(AppFont.caption2)
                    .foregroundStyle(isBest ? Color.green : Color.secondary)
                    .lineLimit(1)
                    .frame(width: 132, alignment: .leading)
                Text(item.detail)
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: 132, alignment: .leading)
            }
            .padding(7)
            .background(isBest ? Color.green.opacity(0.08) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isBest ? Color.green.opacity(0.6)
                                         : (isOn ? Color.accentColor : Color.clear),
                                  lineWidth: isBest || isOn ? 2 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isBest)
        .help(isBest ? "这一组建议保留这张" : "\(item.reason)\n\(item.detail)\n\(item.asset.path)")
    }

    // MARK: - 底部

    private var footer: some View {
        CleanupActionFooter(selectedAssets: selectedAssets,
                            selectAllTitle: "选中每组其余",
                            selectAllDisabled: state.duplicateGroups.isEmpty || state.duplicateProgress != nil,
                            onSelectAll: { selectExtras() },
                            onClearSelection: { selected.removeAll() },
                            onRemainingAfterRemoval: { selected = $0 }) {
            EmptyView()
        }
    }

    private var selectedAssets: [PhotoAsset] {
        state.duplicateGroups.flatMap(\.items)
            .filter { selected.contains($0.id) }
            .map(\.asset)
    }

    // MARK: - 动作

    private func toggle(_ id: Int64) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    /// 分组结果出来后默认把「完全重复 / 画面近乎相同」组的非最佳勾上；
    /// 仅凭相似特征合并的「画面相近」组只给推荐，不代为勾选，避免误删同场活动的不同瞬间。
    private func autoSelectExtras() {
        guard !didAutoSelect, !state.duplicateGroups.isEmpty, state.duplicateProgress == nil else { return }
        didAutoSelect = true
        selected = Set(state.duplicateGroups
            .filter { $0.match != .scene }
            .flatMap { $0.others.map(\.id) })
    }

    private func selectExtras() {
        selected = Set(state.duplicateGroups.flatMap { $0.others.map(\.id) })
    }
}
