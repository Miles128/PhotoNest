import SwiftUI
import PhotoNestCore

/// 规则管理面板：左边规则列表，右边条件与动作编辑器，命中数实时预览。
struct RuleEditorView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    @State private var rules: [PhotoRule] = []
    @State private var selectedID: String?
    @State private var statusMessage: String?
    /// 命中数在后台算完再写回，避免名称输入每敲一个字都在 body 里同步遍历全库。
    @State private var previewHits = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                listPane
                    .frame(width: 210)
                Divider()
                editorPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 880, height: 640)
        .onAppear {
            rules = state.rules
            if selectedID == nil { selectedID = rules.first?.id }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text("标签规则")
                    .font(AppFont.title3)
                Text("规则只写数据库里的标签与评分，不会移动、改名或删除任何照片。")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("完成") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var listPane: some View {
        VStack(spacing: 0) {
            List(selection: $selectedID) {
                ForEach(rules) { rule in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(rule.name)
                                .lineLimit(1)
                            Spacer()
                            if !rule.enabled {
                                Text("停用")
                                    .font(AppFont.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        Text("\(rule.conditions.count) 个条件")
                            .font(AppFont.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .tag(rule.id)
                }
            }
            .listStyle(.sidebar)
            .font(AppFont.body)

            Divider()
            HStack(spacing: 10) {
                Button {
                    addRule()
                } label: {
                    Image(systemName: "plus")
                }
                .help("新建规则")
                Button {
                    deleteSelected()
                } label: {
                    Image(systemName: "minus")
                }
                .disabled(selectedID == nil)
                .help("删除规则")
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(8)
        }
    }

    @ViewBuilder
    private var editorPane: some View {
        if let index = selectedIndex {
            ruleForm($rules[index])
        } else {
            ContentUnavailableView("还没有规则",
                                   systemImage: "wand.and.stars",
                                   description: Text("点左下角 + 新建一条规则"))
        }
    }

    private func ruleForm(_ rule: Binding<PhotoRule>) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    TextField("规则名称", text: rule.name)
                        .textFieldStyle(.roundedBorder)
                        .font(AppFont.headline)
                    Toggle("启用", isOn: rule.enabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 8) {
                    sectionTitle("条件", badge: "\(rule.wrappedValue.conditions.count)")
                    Picker("", selection: rule.matchAll) {
                        Text("满足全部条件（AND）").tag(true)
                        Text("满足任一条件（OR）").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    ForEach(rule.conditions) { $condition in
                        ConditionRow(condition: $condition, albums: state.albumNames) {
                            rule.wrappedValue.conditions.removeAll { $0.id == condition.id }
                        }
                    }

                    Menu {
                        ForEach(RuleField.allCases) { field in
                            Button(field.title) {
                                rule.wrappedValue.conditions.append(RuleCondition(field: field))
                            }
                        }
                    } label: {
                        Label("添加条件", systemImage: "plus.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()

                    if rule.wrappedValue.conditions.isEmpty {
                        Text("至少加一个条件，否则规则不会命中任何照片。")
                            .font(AppFont.caption)
                            .foregroundStyle(.tertiary)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    sectionTitle("动作", badge: nil)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("加标签")
                            .font(AppFont.caption)
                            .foregroundStyle(.secondary)
                        TagTokenEditor(names: rule.tagNames)
                    }

                    HStack(spacing: 8) {
                        Text("评分")
                            .font(AppFont.caption)
                            .foregroundStyle(.secondary)
                        Picker("", selection: ratingBinding(rule.rating)) {
                            Text("不修改").tag(0)
                            ForEach(1...5, id: \.self) { value in
                                Text("\(value) 星").tag(value)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 120)
                    }
                }

                Divider()

                HStack(spacing: 10) {
                    let hits = rule.wrappedValue.enabled ? previewHits : 0
                    Label("预计命中 \(hits) 张", systemImage: "scope")
                        .font(AppFont.callout)
                        .foregroundStyle(hits > 0 ? Color.primary : Color.secondary)
                    if let statusMessage {
                        Text(statusMessage)
                            .font(AppFont.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("保存") {
                        save(rule.wrappedValue)
                        statusMessage = "已保存"
                    }
                    Button("保存并应用") {
                        let current = rule.wrappedValue
                        state.applyRule(current)
                        save(current)
                        statusMessage = "已应用到 \(state.previewCount(for: current)) 张"
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(18)
            .task(id: rule.wrappedValue) {
                let snapshot = rule.wrappedValue
                let assets = state.assets
                let hits = await Task.detached(priority: .userInitiated) { () -> Int in
                    guard snapshot.enabled else { return 0 }
                    return RuleEngine.matchedIDs(for: snapshot, in: assets).count
                }.value
                guard !Task.isCancelled else { return }
                previewHits = hits
            }
        }
    }

    private func sectionTitle(_ title: String, badge: String?) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(AppFont.callout.weight(.semibold))
            if let badge {
                Text(badge)
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 数据操作

    private var selectedIndex: Int? {
        guard let selectedID else { return nil }
        return rules.firstIndex { $0.id == selectedID }
    }

    private func addRule() {
        var rule = PhotoRule(name: "规则 \(rules.count + 1)")
        rule.conditions = [RuleCondition(field: .path)]
        rules.append(rule)
        selectedID = rule.id
        statusMessage = nil
    }

    private func deleteSelected() {
        guard let selectedID, let index = rules.firstIndex(where: { $0.id == selectedID }) else { return }
        let rule = rules[index]
        state.deleteRule(rule)
        rules.remove(at: index)
        self.selectedID = rules.first?.id
    }

    private func save(_ rule: PhotoRule) {
        state.saveRule(rule)
        if let index = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[index] = rule
        }
    }

    private func ratingBinding(_ binding: Binding<Int?>) -> Binding<Int> {
        Binding(
            get: { binding.wrappedValue ?? 0 },
            set: { binding.wrappedValue = $0 == 0 ? nil : $0 }
        )
    }
}

// MARK: - 单个条件编辑器

private struct ConditionRow: View {
    @Binding var condition: RuleCondition
    let albums: [String]
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(condition.field.title)
                    .font(AppFont.callout.weight(.medium))
                Spacer()
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("删除这个条件")
            }
            content
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private var content: some View {
        switch condition.field {
        case .fileExtension:
            HStack(spacing: 8) {
                TextField(condition.field.placeholder, text: $condition.text)
                    .textFieldStyle(.roundedBorder)
                Text("逗号分隔，不区分大小写")
                    .font(AppFont.caption2)
                    .foregroundStyle(.tertiary)
            }

        case .path, .fileName, .camera, .lens, .content:
            HStack(spacing: 10) {
                TextField(condition.field.placeholder, text: $condition.text)
                    .textFieldStyle(.roundedBorder)
                if condition.field.allowsRegex {
                    Toggle("正则", isOn: $condition.usesRegex)
                        .toggleStyle(.checkbox)
                }
            }

        case .album:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    TextField(condition.field.placeholder, text: $condition.text)
                        .textFieldStyle(.roundedBorder)
                    Toggle("正则", isOn: $condition.usesRegex)
                        .toggleStyle(.checkbox)
                }
                if albums.isEmpty {
                    Text("还没有扫到相册。扫描照片图库后，这里会列出可选相册。")
                        .font(AppFont.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    Menu("从已扫描的相册填入") {
                        ForEach(albums, id: \.self) { name in
                            Button(name) { condition.text = name }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }

        case .takenAt:
            HStack(spacing: 12) {
                DatePicker("从", selection: dateBinding($condition.minValue,
                                                      fallback: defaultMinDate),
                           displayedComponents: .date)
                DatePicker("到", selection: dateBinding($condition.maxValue,
                                                      fallback: Date()),
                           displayedComponents: .date)
            }
            .datePickerStyle(.compact)

        case .timeOfDay:
            HStack(spacing: 10) {
                Picker("从", selection: hourBinding($condition.startHour, fallback: 20)) {
                    ForEach(0..<24, id: \.self) { hour in
                        Text(String(format: "%02d:00", hour)).tag(hour)
                    }
                }
                .frame(width: 110)
                Picker("到", selection: hourBinding($condition.endHour, fallback: 5)) {
                    ForEach(0..<24, id: \.self) { hour in
                        Text(String(format: "%02d:00", hour)).tag(hour)
                    }
                }
                .frame(width: 110)
                Text("从大于到表示跨过午夜")
                    .font(AppFont.caption2)
                    .foregroundStyle(.tertiary)
            }

        case .gps:
            HStack(spacing: 8) {
                TextField("纬度", text: numberText($condition.latitude))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                TextField("经度", text: numberText($condition.longitude))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                TextField("半径", text: numberText($condition.radiusKm))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
                Text("km")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
            }

        case .favorite:
            VStack(alignment: .leading, spacing: 4) {
                Toggle("只看已收藏的照片", isOn: flagBinding($condition.flag))
                    .toggleStyle(.checkbox)
                Text("收藏标记来自「照片」App，文件来源一律视为未收藏。")
                    .font(AppFont.caption2)
                    .foregroundStyle(.tertiary)
            }

        default:
            HStack(spacing: 8) {
                TextField("最小", text: numberText($condition.minValue))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 86)
                Text("–")
                    .foregroundStyle(.secondary)
                TextField("最大", text: numberText($condition.maxValue))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 86)
                Text(condition.field.unit)
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                if condition.field == .aspectRatio {
                    Text("宽 ÷ 高，例如 1.5 是 3:2")
                        .font(AppFont.caption2)
                        .foregroundStyle(.tertiary)
                }
                if condition.field == .faces {
                    Text("0 表示画面里没有人脸，未识别过的照片不参与匹配")
                        .font(AppFont.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var defaultMinDate: Date {
        Calendar.current.date(from: DateComponents(year: 2000, month: 1, day: 1)) ?? .distantPast
    }

    private func numberText(_ binding: Binding<Double?>) -> Binding<String> {
        Binding(
            get: {
                guard let value = binding.wrappedValue else { return "" }
                return value == value.rounded()
                    ? String(format: "%.0f", value)
                    : String(format: "%.1f", value)
            },
            set: { text in
                let trimmed = text.trimmingCharacters(in: .whitespaces)
                binding.wrappedValue = trimmed.isEmpty ? nil : Double(trimmed)
            }
        )
    }

    private func dateBinding(_ binding: Binding<Double?>, fallback: Date) -> Binding<Date> {
        Binding(
            get: {
                binding.wrappedValue.map { Date(timeIntervalSince1970: $0) } ?? fallback
            },
            set: { binding.wrappedValue = $0.timeIntervalSince1970 }
        )
    }

    private func hourBinding(_ binding: Binding<Int?>, fallback: Int) -> Binding<Int> {
        Binding(
            get: { binding.wrappedValue ?? fallback },
            set: { binding.wrappedValue = $0 }
        )
    }

    private func flagBinding(_ binding: Binding<Bool?>) -> Binding<Bool> {
        Binding(
            get: { binding.wrappedValue ?? true },
            set: { binding.wrappedValue = $0 }
        )
    }
}

// MARK: - 标签输入

private struct TagTokenEditor: View {
    @Binding var names: [String]
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("输入标签名后回车，例如「旅行」", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                Button("添加", action: add)
                    .disabled(cleaned.isEmpty || names.contains(cleaned))
            }

            if !names.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(names, id: \.self) { name in
                            HStack(spacing: 4) {
                                Text(name)
                                    .font(AppFont.caption)
                                Button {
                                    names.removeAll { $0 == name }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(AppFont.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                        }
                    }
                }
            }
        }
    }

    private var cleaned: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func add() {
        guard !cleaned.isEmpty, !names.contains(cleaned) else { return }
        names.append(cleaned)
        text = ""
    }
}
