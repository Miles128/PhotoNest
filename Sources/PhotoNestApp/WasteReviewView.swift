import SwiftUI
import AppKit
import PhotoNestCore

/// 疑似废片页签：按判据分组、逐张列原因，选中后移入隔离区，随时可以还原。
struct WasteCleanupContent: View {
    @Environment(AppState.self) private var state

    @State private var selected: Set<Int64> = []
    @State private var filter: WasteKind?

    private let columns = [GridItem(.adaptive(minimum: 148, maximum: 192), spacing: 10)]

    var body: some View {
        VStack(spacing: 0) {
            filterBar
            Divider()
            content
            Divider()
            footer
        }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            chip(kind: nil, title: "全部", count: state.wasteCandidates.count)
            ForEach(WasteKind.allCases) { kind in
                let count = state.wasteCandidates.filter { $0.kinds.contains(kind) }.count
                if count > 0 {
                    chip(kind: kind, title: kind.title, count: count)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
    }

    private func chip(kind: WasteKind?, title: String, count: Int) -> some View {
        let isOn = filter == kind
        return Button {
            filter = kind
        } label: {
            HStack(spacing: 5) {
                if let kind {
                    Image(systemName: kind.symbol)
                        .font(AppFont.caption2)
                }
                Text(title)
                Text("\(count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .font(AppFont.caption)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(isOn ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor),
                        in: Capsule())
            .overlay {
                Capsule().strokeBorder(isOn ? Color.accentColor.opacity(0.5) : Color.clear, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - 列表

    @ViewBuilder
    private var content: some View {
        if state.wasteCandidates.isEmpty {
            ContentUnavailableView("没有发现疑似废片",
                                   systemImage: "checkmark.seal",
                                   description: Text("先跑一遍内容识别和文字识别，判据会更准。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(filteredCandidates) { candidate in
                        card(candidate)
                    }
                }
                .padding(16)
            }
        }
    }

    private var filteredCandidates: [WasteCandidate] {
        guard let filter else { return state.wasteCandidates }
        return state.wasteCandidates.filter { $0.kinds.contains(filter) }
    }

    private func card(_ candidate: WasteCandidate) -> some View {
        let isOn = selected.contains(candidate.id)
        return Button {
            toggle(candidate.id)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                AssetThumb(asset: candidate.asset)
                    .frame(height: 110)
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                            .font(AppFont.headline)
                            .foregroundStyle(isOn ? Color.accentColor : Color.white.opacity(0.92))
                            .shadow(color: .black.opacity(0.35), radius: 2)
                            .padding(6)
                    }
                Text(candidate.asset.fileName)
                    .font(AppFont.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(candidate.reasons.joined(separator: " · "))
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(7)
            .background(Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isOn ? Color.accentColor : Color.clear, lineWidth: 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(candidate.asset.path)
    }

    // MARK: - 底部

    private var footer: some View {
        CleanupActionFooter(selectedAssets: selectedAssets,
                            selectAllTitle: "全选当前",
                            selectAllDisabled: filteredCandidates.isEmpty,
                            onSelectAll: { selected.formUnion(filteredCandidates.map(\.id)) },
                            onClearSelection: { selected.removeAll() },
                            onRemainingAfterRemoval: { selected = $0 }) {
            EmptyView()
        }
    }

    private var selectedAssets: [PhotoAsset] {
        state.wasteCandidates.filter { selected.contains($0.id) }.map(\.asset)
    }

    private func toggle(_ id: Int64) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }
}

/// 候选卡片上的缩略图，加载方式与网格一致；清理中心各页签共用。
struct AssetThumb: View {
    let asset: PhotoAsset

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .quaternaryLabelColor).opacity(0.18))
            .overlay {
                AssetThumbnail(asset: asset) {
                    ProgressView().controlSize(.small)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}
