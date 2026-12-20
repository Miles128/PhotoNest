import SwiftUI
import AppKit
import PhotoNestCore

/// 连拍页签：拍摄时间接近、画面相似的照片自动成组，
/// 组内按系统美学分、本地清晰度与闭眼情况挑一张最佳，其余可以移入隔离区（可还原）。
struct BurstCleanupContent: View {
    @Environment(AppState.self) private var state

    @State private var selected: Set<Int64> = []
    @State private var didAutoSelect = false

    var body: some View {
        VStack(spacing: 0) {
            content
            Divider()
            footer
        }
        .onAppear {
            if !state.burstGroups.isEmpty { autoSelectExtras() }
        }
        .onChange(of: state.burstGroups.count) { _, count in
            // 重新分组时列表先清空，这一步把「已自动勾选」重置，新结果出来后重新勾。
            if count == 0 {
                didAutoSelect = false
            } else {
                autoSelectExtras()
            }
        }
    }

    // MARK: - 列表

    @ViewBuilder
    private var content: some View {
        if let progress = state.burstProgress {
            VStack(spacing: 10) {
                if progress.total > 0 {
                    ProgressView(value: progress.fraction)
                        .frame(width: 240)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(progress.total > 0 ? "正在比较 \(progress.done) / \(progress.total) 张" : "正在找出连拍…")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if state.burstGroups.isEmpty {
            ContentUnavailableView("没有发现连拍",
                                   systemImage: "square.stack.3d.down.right",
                                   description: Text("当前照片里没有拍摄时间接近且画面相似的一组。换个文件夹，或者扫描完再来。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(state.burstGroups.enumerated()), id: \.element.id) { index, group in
                        groupCard(group, index: index + 1)
                    }
                }
                .padding(16)
            }
        }
    }

    private func groupCard(_ group: BurstGroup, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("第 \(index) 组")
                    .font(AppFont.callout.weight(.medium))
                Text("\(group.shots.count) 张 · 相隔 \(Int(group.span.rounded())) 秒")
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
                    ForEach(group.shots) { shot in
                        shotCard(shot, isBest: shot.id == group.best.id)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func shotCard(_ shot: BurstShot, isBest: Bool) -> some View {
        let isOn = selected.contains(shot.id)
        return Button {
            toggle(shot.id)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                AssetThumb(asset: shot.asset)
                    .frame(width: 132, height: 96)
                    .overlay(alignment: .topLeading) {
                        if isBest {
                            Text("最佳")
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
                Text(shot.asset.fileName)
                    .font(AppFont.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: 132, alignment: .leading)
                Text(shot.detail)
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
        .help(isBest ? "这一组建议保留这张" : shot.asset.path)
    }

    // MARK: - 底部

    private var footer: some View {
        CleanupActionFooter(selectedAssets: selectedAssets,
                            selectAllTitle: "选中每组其余",
                            selectAllDisabled: state.burstGroups.isEmpty || state.burstProgress != nil,
                            onSelectAll: { selectExtras() },
                            onClearSelection: { selected.removeAll() },
                            onRemainingAfterRemoval: { selected = $0 }) {
            EmptyView()
        }
    }

    private var selectedAssets: [PhotoAsset] {
        state.burstGroups.flatMap(\.shots)
            .filter { selected.contains($0.id) }
            .map(\.asset)
    }

    // MARK: - 动作

    private func toggle(_ id: Int64) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    /// 分组结果出来后默认把每组「非最佳」都勾上，用户只需要确认。
    private func autoSelectExtras() {
        guard !didAutoSelect, !state.burstGroups.isEmpty, state.burstProgress == nil else { return }
        didAutoSelect = true
        selectExtras()
    }

    private func selectExtras() {
        selected = Set(state.burstGroups.flatMap { $0.others.map(\.id) })
    }
}
