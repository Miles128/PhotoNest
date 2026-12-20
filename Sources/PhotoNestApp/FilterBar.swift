import SwiftUI
import AppKit
import PhotoNestCore

// MARK: - 网格上下文条

/// 筛选状态、分组与排序共用的一条 34pt 紧凑控制条，紧贴网格顶部。
/// 左侧显示当前筛选（标签 / 人物 / 智能相册 / 相似）或全部照片数量，右侧是分组胶囊与排序菜单。
struct GalleryContextBar: View {
    @Environment(AppState.self) private var state

    /// @Observable 状态需要通过 Bindable 取绑定，不改变现有各视图的命名。
    private var bindable: Bindable<AppState> { Bindable(state) }

    private let primaryGroupings: [PhotoGrouping] = [.none, .date, .category, .size]
    private var moreGroupings: [PhotoGrouping] {
        PhotoGrouping.allCases.filter { !primaryGroupings.contains($0) }
    }

    private var isMoreActive: Bool {
        moreGroupings.contains(state.grouping)
    }

    var body: some View {
        HStack(spacing: 8) {
            filterSummary
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .clipped()

            HStack(spacing: 2) {
                ForEach(primaryGroupings) { option in
                    groupingChip(option)
                }
                moreGroupingsMenu
            }
            .fixedSize()

            ratingMenu
                .fixedSize()

            sortMenu
                .fixedSize()

            viewOptionsMenu
                .fixedSize()
        }
        .font(.system(size: 12))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.bar)
    }

    // MARK: 左侧筛选摘要

    @ViewBuilder
    private var filterSummary: some View {
        if let tag = state.selectedTag {
            filterRow(title: "标签",
                      countText: "\(state.visibleAssets.count) 张",
                      onClear: { state.selectedTagID = nil }) {
                TagChip(tag: tag)
            }
        } else if let person = state.selectedPerson {
            filterRow(title: "人物",
                      countText: "\(state.visibleAssets.count) 张",
                      onClear: { state.selectedPersonID = nil }) {
                PersonAvatar(faceKey: person.coverFaceKey, size: 16)
                Text(person.name.isEmpty ? "未命名人物" : person.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } else if let album = state.selectedSmartAlbum {
            filterRow(title: "智能相册",
                      countText: "\(state.visibleAssets.count) 张",
                      onClear: { state.selectedSmartAlbumID = nil },
                      editHelp: "编辑条件",
                      onEdit: { state.openSmartAlbumEditor(album) }) {
                Image(systemName: "rectangle.stack.badge.person.crop")
                    .foregroundStyle(.secondary)
                Text(album.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } else if let name = state.similarSourceName {
            filterRow(title: "相似于",
                      countText: "\(max(0, state.visibleAssets.count - 1)) 张相近",
                      onClear: { state.clearSimilar() }) {
                Image(systemName: "square.on.square")
                    .foregroundStyle(.secondary)
                Text(name)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } else {
            HStack(spacing: 6) {
                Text("全部照片")
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)
                Text("\(state.visibleAssets.count) 张")
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            .lineLimit(1)
        }
    }

    private func filterRow<Content: View>(title: String,
                                          countText: String,
                                          onClear: @escaping () -> Void,
                                          editHelp: String? = nil,
                                          onEdit: (() -> Void)? = nil,
                                          @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 5) {
            Text(title)
                .foregroundStyle(.secondary)
            content()
            Text(countText)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
                .fixedSize()
            if let onEdit {
                Button(action: onEdit) {
                    Image(systemName: "slider.horizontal.3")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(editHelp ?? "编辑")
            }
            Button(action: onClear) {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("清除筛选")
        }
        .lineLimit(1)
    }

    // MARK: 右侧分组与排序

    private func groupingChip(_ option: PhotoGrouping) -> some View {
        let selected = state.grouping == option
        return Button {
            state.grouping = option
        } label: {
            Text(option.title)
                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(selected ? Color.accentColor.opacity(0.14) : Color.clear,
                            in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("按「\(option.title)」显示照片")
    }

    private var moreGroupingsMenu: some View {
        Menu {
            ForEach(moreGroupings) { option in
                Button {
                    state.grouping = option
                } label: {
                    if state.grouping == option {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 2) {
                Text(isMoreActive ? state.grouping.title : "更多")
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .font(.system(size: 12, weight: isMoreActive ? .semibold : .regular))
            .foregroundStyle(isMoreActive ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(isMoreActive ? Color.accentColor.opacity(0.14) : Color.clear,
                        in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("更多分组：月份、地区、相机、来源")
    }

    private var ratingMenu: some View {
        Menu {
            Picker("最低评分", selection: bindable.minimumRating) {
                Text("不限").tag(0)
                ForEach(1...5, id: \.self) { value in
                    Text(String(repeating: "★", count: value)).tag(value)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: state.minimumRating > 0 ? "star.fill" : "star")
                if state.minimumRating > 0 {
                    Text("\(state.minimumRating)★+")
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(state.minimumRating > 0 ? Color.yellow : Color.secondary)
            .fixedSize()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("只看达到这个星级的照片；星级可以在检查器或网格右键里改")
    }

    private var sortMenu: some View {
        Menu {
            Picker("排序", selection: bindable.sort) {
                ForEach(PhotoSort.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "arrow.up.arrow.down")
                Text(state.sort.title)
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("照片的排列顺序")
    }

    private var viewOptionsMenu: some View {
        Menu {
            ForEach(GridDensity.allCases) { option in
                Button {
                    state.setGridDensity(option)
                } label: {
                    if isGridDensity(option) {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
            Divider()
            Button("放大缩略图") {
                state.setGridItemWidth(state.gridItemWidth * 1.15)
            }
            .disabled(state.gridItemWidth >= GridDensity.itemWidthRange.upperBound - 0.5)
            Button("缩小缩略图") {
                state.setGridItemWidth(state.gridItemWidth / 1.15)
            }
            .disabled(state.gridItemWidth <= GridDensity.itemWidthRange.lowerBound + 0.5)
            Divider()
            Toggle("分组标题吸顶", isOn: bindable.stickySectionHeaders)
        } label: {
            Image(systemName: "square.grid.3x3")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("网格缩放与分组标题：触控板捏合或按住 ⌘ 滚动可实时缩放")
    }

    private func isGridDensity(_ option: GridDensity) -> Bool {
        abs(state.gridItemWidth - option.itemWidth) < 0.5
    }
}
