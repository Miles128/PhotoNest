import SwiftUI
import AppKit
import PhotoNestCore

struct RootView: View {
    @Environment(AppState.self) private var state

    /// @Observable 状态需要通过 Bindable 取绑定，不改变现有各视图的命名。
    private var bindable: Bindable<AppState> { Bindable(state) }
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 190, ideal: 250, max: 460)
        } detail: {
            contentPane
                .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                .searchable(text: bindable.search, placement: .toolbar, prompt: "搜索文件名、地点、相机或照片里的文字")
            .toolbar { toolbarContent }
            .sheet(item: bindable.previewAsset) { asset in
                PhotoPreviewView(asset: asset)
            }
        }
        .font(AppFont.body)
        .navigationTitle("PhotoNest")
        .task { await state.requestPhotosAccessOnLaunch() }
        .sheet(isPresented: bindable.isRuleEditorPresented) {
            RuleEditorView()
                .environment(state)
        }
        .sheet(item: bindable.organizeTab) { tab in
            OrganizeCenterView(initialTab: tab)
                .environment(state)
        }
        .sheet(isPresented: bindable.isSmartAlbumEditorPresented) {
            SmartAlbumEditorView()
                .environment(state)
        }
        .sheet(isPresented: bindable.isBatchEditPresented) {
            BatchEditView()
                .environment(state)
        }
        .sheet(isPresented: bindable.isAssistantPresented) {
            AssistantPanel()
                .environment(state)
        }
        .sheet(isPresented: bindable.isSettingsPresented, onDismiss: {
            state.assistantConfigured = AssistantPreferences.hasSavedConfiguration()
        }) {
            AppSettingsView(section: state.settingsSection)
                .environment(state)
        }
        .sheet(isPresented: bindable.isPeopleManagerPresented) {
            PeopleReviewView(embedded: false)
                .environment(state)
        }
        .alert("出错了", isPresented: alertBinding) {
            Button("好") { state.errorMessage = nil }
        } message: {
            Text(state.errorMessage ?? "")
        }
    }

    private var alertBinding: Binding<Bool> {
        Binding(get: { state.errorMessage != nil },
                set: { if !$0 { state.errorMessage = nil } })
    }

    @ViewBuilder
    private var contentPane: some View {
        VStack(spacing: 0) {
            if state.isScanning, let progress = state.progress {
                ProgressHairline(title: progress.phase.rawValue,
                                 detail: scanDetail(progress),
                                 fraction: progress.fraction,
                                 onStop: { state.stopScan() })
            }
            if state.isAnalyzing, let aiProgress = state.aiProgress {
                ProgressHairline(title: "正在\(aiProgress.kind.title)",
                                 detail: aiDetail(aiProgress),
                                 fraction: aiProgress.fraction,
                                 onStop: { state.stopAI() })
            }
            if state.isAnalyzingEdits, let editProgress = state.editProgress {
                ProgressHairline(title: "正在分析照片",
                                 detail: editDetail(editProgress),
                                 fraction: editProgress.fraction)
            }
            if let exportProgress = state.exportProgress {
                ProgressHairline(title: "正在导出",
                                 detail: editDetail(exportProgress),
                                 fraction: exportProgress.fraction,
                                 tint: .green)
            }
            if !state.roots.isEmpty {
                GalleryContextBar()
                Divider()
            }
            ZStack(alignment: .trailing) {
                Group {
                    if state.roots.isEmpty {
                        WelcomeView()
                    } else if state.visibleAssets.isEmpty {
                        EmptyLibraryView()
                    } else {
                        PhotoGridView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if inspectorOpen, let asset = state.selectedAsset {
                    InspectorView(asset: asset)
                        .frame(width: 320)
                        .frame(maxHeight: .infinity)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(Color.primary.opacity(0.1))
                                .frame(width: 1)
                        }
                        .shadow(color: .black.opacity(0.18), radius: 16, x: -4, y: 0)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                        .zIndex(2)
                }
            }
            .overlay(alignment: .bottom) {
                if !state.selection.isEmpty {
                    SelectionBar()
                        .padding(.bottom, 10)
                        .padding(.trailing, inspectorOpen ? 320 : 0)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.18), value: state.isInspectorShown)
            .animation(.easeInOut(duration: 0.18), value: state.selectedAsset != nil)
            .animation(.easeInOut(duration: 0.18), value: state.selection.isEmpty)
        }
        .animation(.easeInOut(duration: 0.2), value: state.isScanning)
        .background(DeleteKeyMonitor { Task { await state.deleteSelection() } })
        .background(InspectorKeyMonitor(isEnabled: { state.selectedAsset != nil }) {
            withAnimation(.easeInOut(duration: 0.18)) {
                state.isInspectorShown.toggle()
            }
        })
        .alert("完成", isPresented: noticeBinding) {
            Button("好") { state.notice = nil }
        } message: {
            Text(state.notice ?? "")
        }
        .alert("从照片图库删除？", isPresented: bindable.isPhotosDeleteConfirmationPresented) {
            Button("取消", role: .cancel) { state.cancelPhotoDeletion() }
            Button("删除", role: .destructive) {
                Task { await state.confirmPhotoDeletion() }
            }
        } message: {
            let count = state.pendingPhotosDeletion.count
            Text("\(count) 张照片会进入系统「最近删除」，并同步到同一 Apple ID 的其他设备；App 内无法撤销。")
        }
    }

    private var noticeBinding: Binding<Bool> {
        Binding(get: { state.notice != nil },
                set: { if !$0 { state.notice = nil } })
    }

    private var inspectorOpen: Bool {
        state.isInspectorShown && state.selectedAsset != nil
    }

    private func scanDetail(_ progress: ScanProgress) -> String {
        switch progress.phase {
        case .enumerating:
            return "已发现 \(progress.scanned) 张"
        case .indexing:
            return "\(progress.scanned) / \(progress.total) 张"
        case .finished:
            return "完成"
        }
    }

    private func aiDetail(_ progress: AIProgress) -> String {
        var text = "\(progress.scanned) / \(progress.total) 张"
        if progress.failed > 0 { text += " · 失败 \(progress.failed)" }
        return text
    }

    private func editDetail(_ progress: EditProgress) -> String {
        var text = "\(progress.done) / \(progress.total)"
        if progress.failed > 0 { text += " · 失败 \(progress.failed)" }
        return text
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Menu {
                Button("添加文件夹…") { state.addFolder() }
                Button("从照片图库导入…") {
                    Task { await state.addPhotosLibrary() }
                }
            } label: {
                Label("添加来源", systemImage: "plus")
            }
            .labelStyle(.iconOnly)
            .menuIndicator(.hidden)
            .help("添加照片文件夹（⌘O）或系统照片图库（⇧⌘O）")
        }

        ToolbarItemGroup {
            // 多选放在最前面，打开后单击照片就能加选。
            Toggle(isOn: bindable.isMultiSelectMode) {
                Label("多选", systemImage: "checkmark.circle")
            }
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .help("打开后单击照片即加选/取消，不用按住 ⌘；选中后按 ⌫ 删除")

            Toggle(isOn: bindable.isInspectorShown) {
                Label("信息", systemImage: "info.circle")
            }
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .keyboardShortcut("i", modifiers: .command)
            .disabled(state.selectedAsset == nil)
            .help("显示或收起照片信息面板（⌘I）")

            Button {
                state.startScan()
            } label: {
                Label("重新扫描", systemImage: "arrow.clockwise")
            }
            .labelStyle(.iconOnly)
            .disabled(state.isScanning || state.isAnalyzing)
            .help("重新扫描（⌘R）")

            Button {
                state.openCleanup()
            } label: {
                Label("图片清理", systemImage: "trash.slash")
            }
            .labelStyle(.iconOnly)
            .disabled(state.isScanning || state.isAnalyzing)
            .help("清理中心：疑似废片、相似与重复、截图、快速审片（⌥⌘D）")
        }
    }
}
