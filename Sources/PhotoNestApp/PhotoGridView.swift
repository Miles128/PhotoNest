import SwiftUI
import AppKit
import PhotoNestCore

struct PhotoGridView: View {
    @Environment(AppState.self) private var state

    @State private var pinch = GridPinchSession()
    @State private var settleScale: CGFloat = 1
    @State private var settleAnchor: UnitPoint = .center

    /// 一次网格捏合的基准：开始时的目标宽度与指针锚点。
    private struct GridPinchSession {
        var isActive = false
        var anchorUnit: UnitPoint = .center
        var baseWidth: CGFloat = 0
        var magnification: CGFloat = 1
    }

    private var showsHeader: Bool { state.grouping != .none }

    var body: some View {
        GeometryReader { geo in
            let usableWidth = max(1, geo.size.width - GridMetrics.horizontalInset * 2)
            let metrics = GridMetrics(usableWidth: usableWidth, itemWidth: state.gridItemWidth)
            let liveScale = currentDisplayScale
            let anchor = pinch.isActive ? pinch.anchorUnit : settleAnchor

            ZStack {
                Color(nsColor: .windowBackgroundColor)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10, pinnedViews: pinnedViews) {
                        ForEach(state.sections) { section in
                            Section {
                                LazyVGrid(columns: metrics.columns, spacing: metrics.spacing) {
                                    ForEach(section.assets) { asset in
                                        PhotoCell(asset: asset,
                                                  recipe: state.edits[asset.id],
                                                  isSelected: state.isSelected(asset),
                                                  showsBadge: state.selection.count > 1 || state.isMultiSelectMode)
                                            .onTapGesture(count: 2) { state.open(asset) }
                                            .onTapGesture {
                                                let modifiers: NSEvent.ModifierFlags = state.isMultiSelectMode
                                                    ? .command
                                                    : NSEvent.modifierFlags
                                                state.select(asset, modifiers: modifiers)
                                            }
                                            .contextMenu {
                                                Button("查看大图") { state.previewAsset = asset }
                                                Divider()
                                                Menu("评分") {
                                                    ForEach(1...5, id: \.self) { value in
                                                        Button(String(repeating: "★", count: value)) {
                                                            state.setRating(value, for: [asset])
                                                        }
                                                    }
                                                    if asset.rating > 0 {
                                                        Divider()
                                                        Button("清除评分") { state.setRating(0, for: [asset]) }
                                                    }
                                                }
                                                Button("查找相似照片") { state.findSimilar(to: asset) }
                                                Divider()
                                                Button("优化这张…") {
                                                    state.selection = [asset.id]
                                                    state.selectionAnchor = asset.id
                                                    state.openBatchEdit(.beautify)
                                                }
                                                if state.edits[asset.id] != nil {
                                                    Button("还原编辑") {
                                                        state.selection = [asset.id]
                                                        state.revertSelectedEdits()
                                                    }
                                                }
                                                if !asset.isFromPhotos {
                                                    Divider()
                                                    Button("在访达中显示") { state.reveal(asset) }
                                                    Button("打开") { state.open(asset) }
                                                }
                                            }
                                    }
                                }
                            } header: {
                                if showsHeader {
                                    if state.stickySectionHeaders {
                                        HStack(spacing: 6) {
                                            Text(section.title)
                                                .font(.system(size: 13, weight: .semibold))
                                            Text("\(section.assets.count)")
                                                .font(.system(size: 12))
                                                .foregroundStyle(.secondary)
                                                .monospacedDigit()
                                            Spacer()
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(.ultraThinMaterial)
                                    } else {
                                        // 不吸顶时只保留一行小号标题，给照片让出更多空间。
                                        HStack(spacing: 5) {
                                            Text(section.title)
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                            Text("\(section.assets.count)")
                                                .font(.system(size: 10))
                                                .foregroundStyle(.tertiary)
                                                .monospacedDigit()
                                            Spacer()
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 1)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, GridMetrics.horizontalInset)
                    .padding(.bottom, state.selection.isEmpty ? 12 : 54)
                }
                .background(Color(nsColor: .windowBackgroundColor))
                // 捏合时像 iPhone 相册一样整片跟手缩放，松手再重排列数并回弹。
                .scaleEffect(liveScale, anchor: anchor)
                .clipped()
            }
            .background(
                ZoomEventMonitor(
                    scrollRequiresCommand: true,
                    onZoomStep: { _, factor in
                        zoomGrid(by: factor)
                    },
                    onMagnifyBegin: { anchor in
                        beginGridPinch(anchor: anchor, viewport: geo.size)
                    },
                    onMagnifyChange: { delta in
                        updateGridPinch(delta: delta)
                    },
                    onMagnifyEnd: { cancelled in
                        endGridPinch(cancelled: cancelled, viewportWidth: geo.size.width)
                    },
                    onSmartMagnify: { _ in }
                )
            )
        }
    }

    private var pinnedViews: PinnedScrollableViews {
        showsHeader && state.stickySectionHeaders ? [.sectionHeaders] : []
    }

    // MARK: - 网格缩放

    private var currentDisplayScale: CGFloat {
        if pinch.isActive, pinch.baseWidth > 0 {
            let banded = GridDensity.rubberBandItemWidth(pinch.baseWidth * pinch.magnification)
            return banded / pinch.baseWidth
        }
        return settleScale
    }

    private func beginGridPinch(anchor: CGPoint, viewport: CGSize) {
        guard state.gridItemWidth > 0, viewport.width > 0, viewport.height > 0 else { return }
        let x = min(max((anchor.x + viewport.width / 2) / viewport.width, 0), 1)
        let y = min(max((anchor.y + viewport.height / 2) / viewport.height, 0), 1)
        settleScale = 1
        pinch = GridPinchSession(isActive: true,
                                 anchorUnit: UnitPoint(x: x, y: y),
                                 baseWidth: state.gridItemWidth,
                                 magnification: 1)
    }

    private func updateGridPinch(delta: CGFloat) {
        guard pinch.isActive else { return }
        let multiplier = max(0.2, 1 + delta)
        pinch.magnification = min(max(pinch.magnification * multiplier, 0.05), 8)
    }

    private func endGridPinch(cancelled: Bool, viewportWidth: CGFloat) {
        guard pinch.isActive else { return }
        let session = pinch
        let usableWidth = max(1, viewportWidth - GridMetrics.horizontalInset * 2)
        let baseMetrics = GridMetrics(usableWidth: usableWidth, itemWidth: session.baseWidth)
        let visualTileWidth = baseMetrics.tileWidth * currentDisplayScale
        let targetWidth = cancelled
            ? session.baseWidth
            : GridDensity.clampItemWidth(session.baseWidth * session.magnification)
        let targetMetrics = GridMetrics(usableWidth: usableWidth, itemWidth: targetWidth)
        // 换列后先把整片网格补偿缩放到原来的视觉大小，再弹回 1，松手瞬间不跳。
        let residual = visualTileWidth / max(targetMetrics.tileWidth, 1)

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if !cancelled {
                state.setGridItemWidth(targetWidth)
            }
            pinch = GridPinchSession()
            settleAnchor = session.anchorUnit
            settleScale = residual
        }

        guard abs(residual - 1) > 0.002 else {
            settleScale = 1
            return
        }
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                settleScale = 1
            }
        }
    }

    private func zoomGrid(by factor: CGFloat) {
        guard !pinch.isActive, factor.isFinite, factor > 0 else { return }
        state.setGridItemWidth(state.gridItemWidth * factor)
    }
}

/// 根据可用宽度与目标缩略图宽度算出等宽列；列数变化即缩略图大小变化。
private struct GridMetrics {
    static let horizontalInset: CGFloat = 2
    let columns: [GridItem]
    let spacing: CGFloat
    let tileWidth: CGFloat

    init(usableWidth: CGFloat, itemWidth: CGFloat) {
        let width = max(1, usableWidth)
        let gap = GridDensity.spacing(forItemWidth: itemWidth)
        let count = max(1, min(24, Int(((width + gap) / (itemWidth + gap)).rounded(.down))))
        let tile = max(1, (width - gap * CGFloat(count - 1)) / CGFloat(count))
        spacing = gap
        tileWidth = tile
        columns = Array(repeating: GridItem(.flexible(), spacing: gap, alignment: .top),
                        count: count)
    }
}

struct PhotoCell: View {
    let asset: PhotoAsset
    /// 已应用的编辑配方，有值时显示编辑后的缩略图。
    let recipe: EditRecipe?
    let isSelected: Bool
    /// 多选时给选中项加对勾，避免只有描边时看不清选中范围。
    let showsBadge: Bool

    @State private var isHovering = false

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .quaternaryLabelColor).opacity(0.18))
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                AssetThumbnail(asset: asset, recipe: recipe, maxPixel: 320) {
                    ProgressView().controlSize(.small)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor : Color.black.opacity(isHovering ? 0.14 : 0),
                                  lineWidth: isSelected ? 2 : 0.5)
            }
            .overlay(alignment: .topTrailing) {
                if showsBadge {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, isSelected ? Color.accentColor : Color.black.opacity(0.35))
                        .padding(4)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if isHovering {
                    Text(asset.fileName)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(4)
                }
            }
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
    }
}
