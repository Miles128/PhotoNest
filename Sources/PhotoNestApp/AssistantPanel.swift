import SwiftUI
import PhotoNestCore

/// 「问照片库」面板：输入一句问题，先本地检索描述，模型判断需要时才看几张图。
/// 只读：只回答和定位照片，不改配方、不移动文件。
struct AssistantPanel: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    @State private var question = ""
    @State private var answer = ""
    @State private var errorText: String?
    @State private var isAsking = false
    @State private var isSettingsPresented = false
    /// 底部摘要用的配置快照：模型名改了要立刻反映出来，所以不写死。
    @State private var snapshot = AssistantPreferences.snapshot()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            inputBar
            if isAsking || state.assistantStage != nil {
                stageBar
            }
            Divider()
            content
            Divider()
            footer
        }
        .frame(width: 640, height: 540)
        // 设置 sheet 挂在面板内部：面板本身就是 sheet，
        // 从外面再开一个会和它抢同一个呈现位。关掉后重读一次快照。
        .sheet(isPresented: $isSettingsPresented) {
            AppSettingsView(section: .assistant)
                .environment(state)
        }
        .onAppear { snapshot = AssistantPreferences.snapshot() }
        .onChange(of: isSettingsPresented) { _, presented in
            // 保存后回到面板时摘要要换成新模型名，所以关闭时重读一次。
            if !presented {
                snapshot = AssistantPreferences.snapshot()
                state.assistantConfigured = AssistantPreferences.hasSavedConfiguration()
            }
        }
    }

    // MARK: - 顶部

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text("问照片库")
                    .font(AppFont.title3)
                Text("问题会先在本地索引里检索候选，再由模型决定要不要看图。回答只引用候选里的 P 标签。")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                isSettingsPresented = true
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("设置")
            .disabled(isAsking)
            Button("完成") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: - 输入

    private var inputBar: some View {
        HStack(spacing: 8) {
            TextField("例如：去年海边日落的照片是哪几张？", text: $question)
                .textFieldStyle(.roundedBorder)
                .onSubmit { ask() }
                .disabled(isAsking)
            Button("提问") { ask() }
                .keyboardShortcut(.defaultAction)
                .disabled(isAsking || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    private var stageBar: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(state.assistantStage ?? "正在提问…")
                .font(AppFont.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }

    // MARK: - 结果

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let errorText {
                    Text(errorText)
                        .font(AppFont.body)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                } else if answer.isEmpty {
                    Text(placeholder)
                        .font(AppFont.body)
                        .foregroundStyle(.secondary)
                } else {
                    Text(answer)
                        .font(AppFont.body)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
        }
    }

    private var placeholder: String {
        if isAsking { return "正在等模型回答…" }
        if state.assets.isEmpty { return "索引里还没有照片。先添加文件夹或导入照片图库，再回来提问。" }
        return "还没有提问。描述越具体越好，例如「去年夏天在海边拍的日落」「带文字的快递截图」。"
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Text("文本 \(snapshot.textModel)")
            Text("·")
            Text("视觉 \(snapshot.visionModel)")
            Spacer()
            if snapshot.textKeySet || snapshot.visionKeySet {
                Text("Key 已保存在钥匙串")
            } else {
                Text("未设置 Key")
            }
        }
        .font(AppFont.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
    }

    // MARK: - 动作

    private func ask() {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAsking else { return }
        isAsking = true
        answer = ""
        errorText = nil

        Task { @MainActor in
            defer { isAsking = false }
            do {
                answer = try await state.askLibrary(trimmed)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}
