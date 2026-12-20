import SwiftUI
import PhotoNestCore

/// 清理中心「相似与重复」页签：连拍选优与重复照片合并成一个列表，
/// 统一勾选、统一隔离，每张仍可手动切换该组保留哪一张。
struct SimilarityCleanupContent: View {
    @Environment(AppState.self) private var state

    @State private var selected: Set<Int64> = []
    /// 用户手动切换的连拍保留照片：key 是分组 id（系统最佳那张），value 是用户选定的照片 id。
    @State private var burstKeptOverrides: [Int64: Int64] = [:]
    /// 用户手动切换的重复照片保留照片：key 是分组 id（系统建议保留那张），value 是用户选定的照片 id。
    @State private var duplicateKeptOverrides: [Int64: Int64] = [:]
    @State private var didAutoSelectBurst = false
    @State private var didAutoSelectDuplicate = false

    private enum Entry: Identifiable {
        case duplicate(DuplicateGroup, index: Int)
        case burst(BurstGroup, index: Int)

        var id: String {
            switch self {
            case .duplicate(let group, _): return "dup-\(group.id)"
            case .burst(let group, _): return "burst-\(group.id)"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            content
            Divider()
            footer
        }
        .onAppear {
            state.startBurstDetectionIfNeeded()
            state.startDuplicateDetectionIfNeeded()
            if !state.burstGroups.isEmpty { autoSelectBurst() }
            if !state.duplicateGroups.isEmpty { autoSelectDuplicate() }
        }
        .onChange(of: state.burstGroups.count) { _, count in
            if count == 0 {
                didAutoSelectBurst = false
                burstKeptOverrides = [:]
            } else {
                autoSelectBurst()
            }
            pruneSelection()
        }
        .onChange(of: state.duplicateGroups.count) { _, count in
            if count == 0 {
                didAutoSelectDuplicate = false
                duplicateKeptOverrides = [:]
            } else {
                autoSelectDuplicate()
            }
            pruneSelection()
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
            if totalGroups > 0 {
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

    private var totalGroups: Int {
        state.duplicateGroups.count + state.burstGroups.count
    }

    private var summaryText: String {
        var parts: [String] = []
        if !state.duplicateGroups.isEmpty { parts.append("重复 \(state.duplicateGroups.count) 组") }
        if !state.burstGroups.isEmpty { parts.append("连拍 \(state.burstGroups.count) 组") }
        let head = "共 \(totalGroups) 组（\(parts.joined(separator: " · "))）"

        // 两类分组可能包含同一张照片，按资产 id 去重后再汇总可回收体积。
        var seen = Set<Int64>()
        var bytes: Int64 = 0
        for group in state.duplicateGroups {
            let kept = duplicateKeptID(for: group)
            for item in group.items where item.id != kept && seen.insert(item.id).inserted {
                bytes += max(0, item.asset.fileSize)
            }
        }
        for group in state.burstGroups {
            let kept = burstKeptID(for: group)
            for shot in group.shots where shot.id != kept && seen.insert(shot.id).inserted {
                bytes += max(0, shot.asset.fileSize)
            }
        }
        return bytes > 0 ? "\(head) · 可回收 \(Fmt.bytes(bytes))" : head
    }

    // MARK: - 列表

    @ViewBuilder
    private var content: some View {
        if totalGroups == 0 {
            if let progress = detectionProgress {
                progressView(progress)
            } else {
                ContentUnavailableView("没有发现连拍或重复照片",
                                       systemImage: "square.on.square",
                                       description: Text("没有找到连拍、内容相同或画面近乎相同的照片。先在「智能分析 › 高级」里建立相似索引后再试，还能发现同一场景相隔较久的近似画面。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            VStack(spacing: 0) {
                if let progress = detectionProgress {
                    progressBanner(progress)
                    Divider()
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(entries) { entry in
                            switch entry {
                            case .duplicate(let group, let index):
                                DuplicateGroupCard(group: group,
                                                   index: index,
                                                   keptID: duplicateKeptID(for: group),
                                                   selected: selected,
                                                   onToggle: toggle,
                                                   onSetKept: { setDuplicateKept($0, in: group) })
                            case .burst(let group, let index):
                                BurstGroupCard(group: group,
                                               index: index,
                                               keptID: burstKeptID(for: group),
                                               selected: selected,
                                               onToggle: toggle,
                                               onSetKept: { setBurstKept($0, in: group) })
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    /// 重复组在前、连拍组在后，组号连续编排。
    private var entries: [Entry] {
        var result: [Entry] = []
        result.reserveCapacity(totalGroups)
        var number = 0
        for group in state.duplicateGroups {
            number += 1
            result.append(.duplicate(group, index: number))
        }
        for group in state.burstGroups {
            number += 1
            result.append(.burst(group, index: number))
        }
        return result
    }

    /// 两类检测同时跑时的合并进度；都没在跑返回 nil。
    private var detectionProgress: (done: Int, total: Int)? {
        let active = [state.burstProgress, state.duplicateProgress].compactMap { $0 }
        guard !active.isEmpty else { return nil }
        return (active.reduce(0) { $0 + $1.done }, active.reduce(0) { $0 + $1.total })
    }

    private func progressView(_ progress: (done: Int, total: Int)) -> some View {
        VStack(spacing: 10) {
            if progress.total > 0 {
                ProgressView(value: Double(progress.done), total: Double(progress.total))
                    .frame(width: 240)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
            Text(progress.total > 0
                 ? "正在检查连拍与重复照片 \(progress.done) / \(progress.total)"
                 : "正在检查连拍与重复照片…")
                .font(AppFont.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func progressBanner(_ progress: (done: Int, total: Int)) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(progress.total > 0
                 ? "正在继续检查其余分组 \(progress.done) / \(progress.total)"
                 : "正在继续检查其余分组…")
                .font(AppFont.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
    }

    // MARK: - 底部

    private var footer: some View {
        CleanupActionFooter(selectedAssets: selectedAssets,
                            selectAllTitle: "选中每组其余",
                            selectAllDisabled: totalGroups == 0 || detectionProgress != nil,
                            onSelectAll: { selectExtras() },
                            onClearSelection: { selected.removeAll() },
                            onRemainingAfterRemoval: { selected = $0 }) {
            EmptyView()
        }
    }

    private var selectedAssets: [PhotoAsset] {
        var seen = Set<Int64>()
        var result: [PhotoAsset] = []
        for item in state.duplicateGroups.flatMap(\.items) where selected.contains(item.id) {
            if seen.insert(item.id).inserted { result.append(item.asset) }
        }
        for shot in state.burstGroups.flatMap(\.shots) where selected.contains(shot.id) {
            if seen.insert(shot.id).inserted { result.append(shot.asset) }
        }
        return result
    }

    // MARK: - 保留对象

    private func duplicateKeptID(for group: DuplicateGroup) -> Int64 {
        if let override = duplicateKeptOverrides[group.id],
           group.items.contains(where: { $0.id == override }) {
            return override
        }
        return group.best.id
    }

    private func burstKeptID(for group: BurstGroup) -> Int64 {
        if let override = burstKeptOverrides[group.id],
           group.shots.contains(where: { $0.id == override }) {
            return override
        }
        return group.best.id
    }

    // MARK: - 动作

    private func toggle(_ id: Int64) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    /// 切换重复组的保留照片：新保留的取消勾选，其余（含原建议保留那张）改为勾选。
    private func setDuplicateKept(_ id: Int64, in group: DuplicateGroup) {
        guard duplicateKeptID(for: group) != id,
              group.items.contains(where: { $0.id == id }) else { return }
        if id == group.best.id {
            duplicateKeptOverrides.removeValue(forKey: group.id)
        } else {
            duplicateKeptOverrides[group.id] = id
        }
        selected.subtract(group.items.map(\.id))
        selected.formUnion(group.items.filter { $0.id != id }.map(\.id))
    }

    /// 切换连拍组的保留照片：新保留的取消勾选，其余（含原最佳那张）改为勾选。
    private func setBurstKept(_ id: Int64, in group: BurstGroup) {
        guard burstKeptID(for: group) != id,
              group.shots.contains(where: { $0.id == id }) else { return }
        if id == group.best.id {
            burstKeptOverrides.removeValue(forKey: group.id)
        } else {
            burstKeptOverrides[group.id] = id
        }
        selected.subtract(group.shots.map(\.id))
        selected.formUnion(group.shots.filter { $0.id != id }.map(\.id))
    }

    /// 分组结果出来后默认把连拍组与「完全重复 / 画面近乎相同」重复组的非保留项勾上；
    /// 仅凭相似特征合并的「画面相近」组只给推荐，不代为勾选，避免误删同场活动的不同瞬间。
    private func autoSelectBurst() {
        guard !didAutoSelectBurst, !state.burstGroups.isEmpty, state.burstProgress == nil else { return }
        didAutoSelectBurst = true
        var ids = Set<Int64>()
        for group in state.burstGroups {
            let kept = burstKeptID(for: group)
            ids.formUnion(group.shots.filter { $0.id != kept }.map(\.id))
        }
        selected.formUnion(ids)
    }

    private func autoSelectDuplicate() {
        guard !didAutoSelectDuplicate, !state.duplicateGroups.isEmpty, state.duplicateProgress == nil else { return }
        didAutoSelectDuplicate = true
        var ids = Set<Int64>()
        for group in state.duplicateGroups where group.match != .scene {
            let kept = duplicateKeptID(for: group)
            ids.formUnion(group.items.filter { $0.id != kept }.map(\.id))
        }
        selected.formUnion(ids)
    }

    private func selectExtras() {
        var ids = Set<Int64>()
        for group in state.duplicateGroups {
            let kept = duplicateKeptID(for: group)
            ids.formUnion(group.items.filter { $0.id != kept }.map(\.id))
        }
        for group in state.burstGroups {
            let kept = burstKeptID(for: group)
            ids.formUnion(group.shots.filter { $0.id != kept }.map(\.id))
        }
        selected = ids
    }

    /// 分组重算或隔离后，丢掉当前列表里已经不存在的勾选 id。
    private func pruneSelection() {
        var alive = Set<Int64>()
        for group in state.duplicateGroups { alive.formUnion(group.items.map(\.id)) }
        for group in state.burstGroups { alive.formUnion(group.shots.map(\.id)) }
        selected.formIntersection(alive)
    }
}
