import SwiftUI
import AppKit
import PhotoNestCore

// MARK: - 侧栏

struct SidebarView: View {
    @Environment(AppState.self) private var state

    // 每个分区的开合状态单独记忆，重启后保持上次的样子。
    @AppStorage("photonest.sidebar.people.expanded") private var peopleExpanded = true
    @AppStorage("photonest.sidebar.smartAlbums.expanded") private var smartAlbumsExpanded = true
    @AppStorage("photonest.sidebar.tags.expanded") private var tagsExpanded = true
    @AppStorage("photonest.sidebar.sources.expanded") private var sourcesExpanded = true
    @AppStorage("photonest.sidebar.albums.expanded") private var albumsExpanded = true

    @State private var isAIToolsPresented = false

    var body: some View {
        List {
            librarySection

            if !state.assets.isEmpty {
                collapsibleSection("人物", isExpanded: $peopleExpanded) {
                    ForEach(Array(state.people.prefix(12))) { person in
                        sidebarRow(isSelected: state.selectedPersonID == person.id) {
                            state.selectPerson(person)
                        } label: {
                            HStack(spacing: 8) {
                                PersonAvatar(faceKey: person.coverFaceKey, size: 20)
                                Text(person.name.isEmpty ? "未命名人物" : person.name)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text("\(person.faceCount)")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }
                    sidebarRow(isSelected: false) {
                        state.isPeopleManagerPresented = true
                    } label: {
                        HStack {
                            Label("管理人物", systemImage: "person.2")
                            Spacer()
                            if state.isClusteringPeople {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Text(state.people.isEmpty ? "整理" : "\(state.people.count) 人")
                                    .font(AppFont.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            if !state.albumNames.isEmpty {
                collapsibleSection("相册", isExpanded: $albumsExpanded) {
                    ForEach(state.albumNames, id: \.self) { name in
                        sidebarRow(isSelected: state.selectedAlbum == name) {
                            state.selectedAlbum = state.selectedAlbum == name ? nil : name
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "rectangle.stack")
                                    .foregroundStyle(.secondary)
                                Text(name)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text("\(state.albumCounts[name] ?? 0)")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    }
                }
            }

            if !state.smartAlbums.isEmpty {
                collapsibleSection("智能相册", isExpanded: $smartAlbumsExpanded) {
                    smartAlbumRows
                }
            }

            if !state.tags.isEmpty {
                collapsibleSection("标签", isExpanded: $tagsExpanded) {
                    tagRows
                }
            }

            collapsibleSection("来源", isExpanded: $sourcesExpanded) {
                ForEach(state.roots) { root in
                    Label {
                        Text(root.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } icon: {
                        Image(systemName: root.isPhotosLibrary ? "photo.on.rectangle" : "folder")
                    }
                    .contextMenu {
                        if !root.isPhotosLibrary {
                            Button("在访达中显示") {
                                NSWorkspace.shared.activateFileViewerSelecting([root.url])
                            }
                        }
                        Button("移除此来源", role: .destructive) {
                            state.removeRoot(root)
                        }
                    }
                }

                if state.roots.contains(where: \.isPhotosLibrary), state.photosAccess == .limited {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle")
                        Text("只索引了你勾选的照片")
                        Spacer()
                        Button("去设置") { state.openPhotosPrivacySettings() }
                            .buttonStyle(.link)
                    }
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
                }

                Button {
                    state.addFolder()
                } label: {
                    Label("添加文件夹…", systemImage: "plus")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                Button {
                    Task { await state.addPhotosLibrary() }
                } label: {
                    Label("添加照片图库…", systemImage: "plus")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .listStyle(.sidebar)
        .font(AppFont.body)
        .safeAreaInset(edge: .bottom) {
            if !state.assets.isEmpty {
                HStack(spacing: 6) {
                    Text("\(state.assets.count) 张")
                    Text("·")
                    Text(Fmt.bytes(state.totalBytes))
                }
                .font(AppFont.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(.bar)
            }
        }
    }

    // MARK: 图库分区（顶部带 ⋯ 菜单）

    private var librarySection: some View {
        Section {
            sidebarRow(isSelected: state.selectedTagID == nil && state.selectedAlbum == nil
                        && state.selectedPersonID == nil && state.selectedSmartAlbumID == nil
                        && state.similarAssetIDs == nil) {
                state.selectedTagID = nil
                state.selectedAlbum = nil
                state.selectedPersonID = nil
                state.selectedSmartAlbumID = nil
                state.clearSimilar()
            } label: {
                Label {
                    HStack {
                        Text("全部照片")
                        Spacer()
                        Text("\(state.assets.count)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                } icon: {
                    Image(systemName: "photo.on.rectangle.angled")
                }
            }

            Button {
                isAIToolsPresented.toggle()
            } label: {
                HStack(spacing: 8) {
                    Label("智能分析…", systemImage: "sparkles")
                    Spacer()
                    Text(aiPendingTotal > 0 ? "待处理 \(aiPendingTotal)" : "工具")
                        .font(AppFont.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $isAIToolsPresented, arrowEdge: .trailing) {
                AIToolsPanel(isPresented: $isAIToolsPresented)
                    .environment(state)
            }
            .help("智能分析：一键补齐分析，以及审片、清理与截图入口")
        } header: {
            HStack(spacing: 6) {
                Text("图库")
                Spacer()
                Menu {
                    Button("新建智能相册…") { state.openSmartAlbumEditor() }
                    Button("标签规则…") { state.isRuleEditorPresented = true }
                    Divider()
                    Button("设置…") {
                        state.settingsSection = .assistant
                        state.isSettingsPresented = true
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("更多：新建智能相册、标签规则、设置")
            }
        }
    }

    @ViewBuilder
    private var smartAlbumRows: some View {
        ForEach(state.smartAlbums) { album in
            sidebarRow(isSelected: state.selectedSmartAlbumID == album.id) {
                state.selectedSmartAlbumID = state.selectedSmartAlbumID == album.id ? nil : album.id
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "rectangle.stack.badge.person.crop")
                        .foregroundStyle(.secondary)
                    Text(album.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text("\(state.smartAlbumCount(album))")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .contextMenu {
                Button("按此相册筛选") { state.selectedSmartAlbumID = album.id }
                Button("编辑条件…") { state.openSmartAlbumEditor(album) }
                Divider()
                Button("删除智能相册", role: .destructive) { state.deleteSmartAlbum(album) }
            }
        }

        sidebarRow(isSelected: false) {
            state.openSmartAlbumEditor()
        } label: {
            Label("新建智能相册…", systemImage: "plus")
        }
        .help("把关键词、标签、人物、星级等条件存成一条相册，照片变化后结果自动更新")
    }

    @ViewBuilder
    private var tagRows: some View {
        ForEach(state.tags) { tag in
            sidebarRow(isSelected: state.selectedTagID == tag.id) {
                state.selectedTagID = state.selectedTagID == tag.id ? nil : tag.id
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(tagColor(tag.color))
                        .frame(width: 8, height: 8)
                    Text(tag.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text("\(state.tagCounts[tag.id] ?? 0)")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .contextMenu {
                Button("按此标签筛选") { state.selectedTagID = tag.id }
                Button("删除标签", role: .destructive) { state.deleteTag(tag) }
            }
        }
    }

    private var aiPendingTotal: Int {
        state.basicPendingTotal + state.captionPendingCount
    }

    /// 可展开/收起的侧栏分区：表头带三角，收起后整段内容隐藏。
    private func collapsibleSection<Content: View>(_ title: String,
                                                   isExpanded: Binding<Bool>,
                                                   @ViewBuilder content: () -> Content) -> some View {
        Section {
            if isExpanded.wrappedValue {
                content()
            }
        } header: {
            sectionHeader(title, isExpanded: isExpanded)
        }
    }

    /// 分区表头：点击三角或标题切换展开状态。
    private func sectionHeader(_ title: String, isExpanded: Binding<Bool>) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                isExpanded.wrappedValue.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                    .foregroundStyle(.secondary)
                    .frame(width: 10)
                Text(title)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isExpanded.wrappedValue ? "收起「\(title)」" : "展开「\(title)」")
    }

    /// 可点击的侧栏行，选中时给一行淡色底。
    private func sidebarRow<Content: View>(isSelected: Bool,
                                          action: @escaping () -> Void,
                                          @ViewBuilder label: () -> Content) -> some View {
        Button(action: action) {
            label()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
    }
}

/// 侧栏「智能分析…」弹出的小面板：默认只有「一键补齐基础分析」和「画面描述」两行，
/// 单项重跑收在高级展开里；下半部分仍是审片、清理与截图入口。
private struct AIToolsPanel: View {
    @Environment(AppState.self) private var state
    @Binding var isPresented: Bool
    @State private var showsAdvanced = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("智能分析")
                .font(.system(size: 14, weight: .semibold))
            Text("后台分析只写索引，不改原图；已有结果不会重算")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.top, 2)
                .padding(.bottom, 8)

            let basicDisabled = state.isScanning || state.isAnalyzing || state.basicPendingTotal == 0
            Button {
                state.startBasicAnalysis()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("补齐基础分析")
                            .font(.system(size: 12))
                        Text("文字、内容、美感、人脸、清晰度、相似特征")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Text(state.basicPendingTotal > 0 ? "待处理 \(state.basicPendingTotal)" : "已完成")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(basicDisabled)
            .opacity(basicDisabled ? 0.55 : 1)

            smartRow("生成画面描述", symbol: "text.bubble",
                     pending: state.captionPendingCount) { state.startCaptionGeneration() }

            Button {
                showsAdvanced.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(showsAdvanced ? 90 : 0))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Text("高级：单项重跑")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showsAdvanced {
                smartRow("识别照片文字", symbol: "text.viewfinder",
                         pending: state.ocrPendingCount) { state.startOCR() }
                smartRow("识别照片内容", symbol: "tag",
                         pending: state.classifyPendingCount) { state.startClassify() }
                smartRow("评估照片美感", symbol: "aperture",
                         pending: state.aestheticPendingCount) { state.startAesthetics() }
                smartRow("识别人脸", symbol: "face.dashed",
                         pending: state.facePendingCount) { state.startFaces() }
                smartRow("评估照片清晰度", symbol: "camera.filters",
                         pending: state.qualityPendingCount) { state.startQuality() }
                smartRow("建立相似索引", symbol: "square.on.square",
                         pending: state.featurePendingCount) { state.startFeatureIndex() }
            }

            Divider().padding(.vertical, 6)

            actionRow("快速审片", symbol: "rectangle.on.rectangle",
                      trailing: state.visibleAssets.isEmpty ? "无照片" : "\(state.visibleAssets.count) 张",
                      disabled: state.visibleAssets.isEmpty) {
                dismissThen { state.organizeTab = .culling }
            }
            actionRow("清理中心", symbol: "trash.slash",
                      trailing: cleanupCountText,
                      disabled: state.isScanning || state.isAnalyzing) {
                dismissThen { state.openCleanup() }
            }
            actionRow("截图", symbol: "doc.text.image",
                      trailing: state.screenshotInfos.isEmpty ? "无截图" : "\(state.screenshotInfos.count) 张",
                      disabled: state.isScanning) {
                dismissThen { state.organizeTab = .screenshots }
            }
        }
        .padding(12)
        .frame(width: 300)
    }

    private func smartRow(_ title: String, symbol: String, pending: Int,
                          action: @escaping () -> Void) -> some View {
        let disabled = state.isScanning || state.isAnalyzing || pending == 0
        return Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12))
                Spacer()
                Text(pending > 0 ? "待处理 \(pending)" : "已完成")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1)
    }

    /// 先收起 popover，再在下一拍打开 sheet，避免两种弹出层同时争抢呈现。
    private func dismissThen(_ action: @escaping () -> Void) {
        isPresented = false
        DispatchQueue.main.async(execute: action)
    }

    private func actionRow(_ title: String, symbol: String, trailing: String,
                           disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12))
                Spacer()
                Text(trailing)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1)
    }

    private var cleanupCountText: String {
        var parts: [String] = []
        if !state.wasteCandidates.isEmpty {
            parts.append("废片 \(state.wasteCandidates.count)")
        }
        if !state.burstGroups.isEmpty {
            parts.append("连拍 \(state.burstGroups.count) 组")
        }
        if !state.duplicateGroups.isEmpty {
            parts.append("重复 \(state.duplicateGroups.count) 组")
        }
        if !state.screenshotInfos.isEmpty {
            parts.append("截图 \(state.screenshotInfos.count)")
        }
        return parts.isEmpty ? "无候选" : parts.joined(separator: " · ")
    }
}
