import SwiftUI
import PhotoNestCore

/// 智能相册条件编辑器：边改边看命中数量，保存后侧栏直接可用。
struct SmartAlbumEditorView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var search = ""
    @State private var selectedTagIDs: Set<Int64> = []
    @State private var selectedPersonIDs: Set<Int64> = []
    @State private var minimumRating = 0
    @State private var minimumAesthetic: Double?
    @State private var hasGPS = false
    @State private var favoritesOnly = false
    @State private var albumName = ""
    @State private var didLoad = false
    /// 后台求值后写回，避免在 body 计算属性里每敲一个字都同步全库遍历。
    @State private var matchCount = 0

    private var query: SmartAlbumQuery {
        SmartAlbumQuery(search: search,
                        tagIDs: selectedTagIDs.sorted(),
                        personIDs: selectedPersonIDs.sorted(),
                        minimumRating: minimumRating,
                        minimumAesthetic: minimumAesthetic,
                        hasGPS: hasGPS,
                        favoritesOnly: favoritesOnly,
                        albumName: albumName)
    }

    private var matchCountValue: Int { matchCount }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    nameField
                    searchField
                    tagPicker
                    personPicker
                    ratingPicker
                    sourcePicker
                }
                .padding(20)
            }
            Divider()
            footer
        }
        .frame(width: 660, height: 660)
        .onAppear(perform: loadDraft)
        .onDisappear { state.editingSmartAlbum = nil }
        .task(id: query) {
            let query = query
            let assets = state.assets
            let tagAssignments = state.tagAssignments
            let personAssetIDs = state.personAssetIDs
            let count = await Task.detached(priority: .userInitiated) {
                SmartAlbumEvaluator.matchedIDs(for: query, in: assets,
                                               tagAssignments: tagAssignments,
                                               personAssetIDs: personAssetIDs).count
            }.value
            guard !Task.isCancelled else { return }
            matchCount = count
        }
    }

    // MARK: - 顶部与底部

    private var header: some View {
        HStack(spacing: 10) {
            Text(state.editingSmartAlbum == nil ? "新建智能相册" : "编辑智能相册")
                .font(AppFont.headline)
            Spacer()
            Text("当前命中 \(matchCountValue) 张")
                .font(AppFont.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text("条件之间取交集；照片、标签和评分变化后结果会自动更新。")
                .font(AppFont.caption2)
                .foregroundStyle(.tertiary)
            Spacer()
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("保存") { save() }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - 条件

    private var nameField: some View {
        section("名称") {
            TextField("例如：五星人像", text: $name)
                .textFieldStyle(.roundedBorder)
        }
    }

    private var searchField: some View {
        section("关键词") {
            TextField("匹配文件名、路径、相机、镜头、识别文字与内容标签", text: $search)
                .textFieldStyle(.roundedBorder)
        }
    }

    private var tagPicker: some View {
        section("标签（需同时具备）") {
            if state.tags.isEmpty {
                Text("还没有标签，先在检查器里给照片加几个。")
                    .font(AppFont.caption)
                    .foregroundStyle(.tertiary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 118), spacing: 8, alignment: .leading)],
                          alignment: .leading, spacing: 8) {
                    ForEach(state.tags) { tag in
                        let selected = selectedTagIDs.contains(tag.id)
                        Button {
                            if selected {
                                selectedTagIDs.remove(tag.id)
                            } else {
                                selectedTagIDs.insert(tag.id)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(tagColor(tag.color))
                                    .frame(width: 7, height: 7)
                                Text(tag.name)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            }
                            .font(AppFont.caption)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(selected ? Color.accentColor.opacity(0.16)
                                                 : Color(nsColor: .controlBackgroundColor),
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var personPicker: some View {
        section("人物（命中任一即可）") {
            if state.people.isEmpty {
                Text("还没有整理出人物，先跑一次「识别人脸」。")
                    .font(AppFont.caption)
                    .foregroundStyle(.tertiary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8, alignment: .leading)],
                          alignment: .leading, spacing: 8) {
                    ForEach(state.people) { person in
                        let selected = selectedPersonIDs.contains(person.id)
                        Button {
                            if selected {
                                selectedPersonIDs.remove(person.id)
                            } else {
                                selectedPersonIDs.insert(person.id)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                PersonAvatar(faceKey: person.coverFaceKey, size: 18)
                                Text(person.name.isEmpty ? "未命名人物" : person.name)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            }
                            .font(AppFont.caption)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(selected ? Color.accentColor.opacity(0.16)
                                                 : Color(nsColor: .controlBackgroundColor),
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var ratingPicker: some View {
        section("评分与画面") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Picker("最低星级", selection: $minimumRating) {
                        Text("不限").tag(0)
                        ForEach(1...5, id: \.self) { value in
                            Text(String(repeating: "★", count: value)).tag(value)
                        }
                    }
                    .frame(width: 150)

                    Picker("最低美感", selection: $minimumAesthetic) {
                        Text("不限").tag(Double?.none)
                        Text("0.00 以上").tag(Double?.some(0))
                        Text("0.30 以上").tag(Double?.some(0.3))
                        Text("0.50 以上").tag(Double?.some(0.5))
                        Text("0.70 以上").tag(Double?.some(0.7))
                    }
                    .frame(width: 170)
                    Spacer()
                }
                HStack(spacing: 18) {
                    Toggle("有拍摄位置", isOn: $hasGPS)
                    Toggle("照片图库收藏", isOn: $favoritesOnly)
                    Spacer()
                }
            }
            .font(AppFont.caption)
        }
    }

    @ViewBuilder
    private var sourcePicker: some View {
        if !state.albumNames.isEmpty {
            section("照片图库相册") {
                Picker("相册", selection: $albumName) {
                    Text("不限").tag("")
                    ForEach(state.albumNames, id: \.self) { Text($0).tag($0) }
                }
                .frame(maxWidth: 280)
                .font(AppFont.caption)
            }
        }
    }

    // MARK: - 动作

    private func section<Content: View>(_ title: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(AppFont.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func loadDraft() {
        guard !didLoad else { return }
        didLoad = true
        guard let album = state.editingSmartAlbum else { return }
        name = album.name
        search = album.query.search
        // 过滤掉已删除的标签/人物/相册引用：界面上看不到的幽灵条件否则永远无法取消。
        selectedTagIDs = Set(album.query.tagIDs).intersection(Set(state.tags.map(\.id)))
        selectedPersonIDs = Set(album.query.personIDs).intersection(Set(state.people.map(\.id)))
        minimumRating = album.query.minimumRating
        minimumAesthetic = album.query.minimumAesthetic
        hasGPS = album.query.hasGPS
        favoritesOnly = album.query.favoritesOnly
        albumName = state.albumNames.contains(album.query.albumName) ? album.query.albumName : ""
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        state.saveSmartAlbum(name: trimmed, query: query)
        dismiss()
    }
}
