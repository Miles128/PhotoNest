import SwiftUI
import PhotoNestCore

/// AI 设置页：端点、模型、Key 和云端发送授权都在这里改。
/// 嵌入统一设置面板的「AI 与问答」分页；Key 只进系统钥匙串，保存即刻生效。
struct AssistantSettingsContent: View {
    @Environment(\.dismiss) private var dismiss

    private enum Group {
        case text, vision
    }

    /// 测试连接是异步的，用状态机描述按钮上的进度和结果，
    /// 免得"正在测"和"上次的结果"同时显示。
    private enum ProbeState: Equatable {
        case idle
        case running
        case success
        case failure(String)
    }

    @State private var textEndpoint = ""
    @State private var textModel = ""
    @State private var visionEndpoint = ""
    @State private var visionModel = ""
    @State private var textKeyInput = ""
    @State private var visionKeyInput = ""
    @State private var textKeyClear = false
    @State private var visionKeyClear = false
    @State private var textKeyStored = false
    @State private var visionKeyStored = false
    @State private var allowRemoteText = false
    @State private var allowRemoteImages = false
    @State private var textProbe = ProbeState.idle
    @State private var visionProbe = ProbeState.idle
    @State private var errorText: String?
    @State private var notice: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("文本模型负责理解问题并挑选候选，视觉模型负责按需看图；两者都可以指向本机或云端。")
                        .font(AppFont.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    modelSection("文本模型",
                                 hint: "本机 Ollama 一般不需要 Key。",
                                 endpoint: $textEndpoint,
                                 model: $textModel,
                                 keyInput: $textKeyInput,
                                 keyClear: $textKeyClear,
                                 keyStored: textKeyStored,
                                 probe: textProbe,
                                 group: .text)
                    modelSection("视觉模型",
                                 hint: "把图片发给云端需要单独授权。",
                                 endpoint: $visionEndpoint,
                                 model: $visionModel,
                                 keyInput: $visionKeyInput,
                                 keyClear: $visionKeyClear,
                                 keyStored: visionKeyStored,
                                 probe: visionProbe,
                                 group: .vision)
                    permissionSection
                }
                .padding(18)
            }
            Divider()
            footer
        }
        .onAppear(perform: load)
        .onChange(of: textKeyInput) { _, value in
            // 重新输入 Key 就意味着放弃"清除"的意图，否则保存时会自相矛盾。
            if !value.isEmpty { textKeyClear = false }
        }
        .onChange(of: visionKeyInput) { _, value in
            if !value.isEmpty { visionKeyClear = false }
        }
    }

    // MARK: - 底部

    private var footer: some View {
        HStack(spacing: 10) {
            Button("恢复默认") { restoreDefaults() }
            if let errorText {
                Text(errorText)
                    .font(AppFont.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(notice ?? "Key 只保存在系统钥匙串，不会写入偏好设置。")
                    .font(AppFont.caption2)
                    .foregroundStyle(notice == nil ? .tertiary : .secondary)
                    .lineLimit(2)
            }
            Spacer()
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("保存") { save() }
                .keyboardShortcut(.defaultAction)
                .disabled(isTesting)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var isTesting: Bool {
        textProbe == .running || visionProbe == .running
    }

    // MARK: - 模型配置

    private func modelSection(_ title: String,
                              hint: String,
                              endpoint: Binding<String>,
                              model: Binding<String>,
                              keyInput: Binding<String>,
                              keyClear: Binding<Bool>,
                              keyStored: Bool,
                              probe: ProbeState,
                              group: Group) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(AppFont.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("服务地址")
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
                TextField("http://127.0.0.1:11434/v1", text: endpoint)
                    .textFieldStyle(.roundedBorder)
                    .font(AppFont.caption)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("模型")
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
                TextField("例如 qwen2.5:7b", text: model)
                    .textFieldStyle(.roundedBorder)
                    .font(AppFont.caption)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("API Key")
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    SecureField("留空表示不修改", text: keyInput)
                        .textFieldStyle(.roundedBorder)
                        .font(AppFont.caption)
                    Button("清除") { keyClear.wrappedValue = true }
                        .disabled(!keyStored || keyClear.wrappedValue)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: keyStored && !keyClear.wrappedValue
                      ? "checkmark.seal.fill" : "key.slash")
                    .font(.system(size: 11))
                Text(keyStatus(stored: keyStored, clearPending: keyClear.wrappedValue))
                Text("· \(hint)")
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            .font(AppFont.caption2)
            .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button("测试连接") { test(group) }
                    .disabled(probe == .running)
                if probe == .running {
                    ProgressView()
                        .controlSize(.small)
                }
                probeLabel(probe)
                Spacer(minLength: 0)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var permissionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("云端发送授权")
                .font(AppFont.headline)
            Toggle("允许把问题与候选描述发送到云端文本模型", isOn: $allowRemoteText)
                .font(AppFont.caption)
            Text("关掉后文本端点只能是本机地址；问题、候选描述（文件名、标签、识别文字）都留在本机。")
                .font(AppFont.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("允许把被选中的照片发送到云端视觉模型", isOn: $allowRemoteImages)
                .font(AppFont.caption)
            Text("只在模型判断需要看图时才发送，每次最多几张。指向 127.0.0.1 或 localhost 的本机端点不受这两个开关影响。")
                .font(AppFont.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private func probeLabel(_ probe: ProbeState) -> some View {
        switch probe {
        case .idle:
            Text("测试只请求 /models，不会真的提问。")
                .font(AppFont.caption2)
                .foregroundStyle(.tertiary)
        case .running:
            Text("正在探测 /models…")
                .font(AppFont.caption2)
                .foregroundStyle(.secondary)
        case .success:
            Text("连接正常")
                .font(AppFont.caption2)
                .foregroundStyle(.green)
        case let .failure(message):
            Text(message)
                .font(AppFont.caption2)
                .foregroundStyle(.red)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func keyStatus(stored: Bool, clearPending: Bool) -> String {
        if clearPending {
            return stored ? "保存后清除钥匙串里的 Key" : "未设置"
        }
        return stored ? "已保存在钥匙串" : "未设置"
    }

    // MARK: - 动作

    private func load() {
        let snapshot = AssistantPreferences.snapshot()
        textEndpoint = snapshot.textEndpoint
        textModel = snapshot.textModel
        visionEndpoint = snapshot.visionEndpoint
        visionModel = snapshot.visionModel
        allowRemoteText = snapshot.allowRemoteText
        allowRemoteImages = snapshot.allowRemoteImages
        textKeyStored = snapshot.textKeySet
        visionKeyStored = snapshot.visionKeySet
        textKeyInput = ""
        visionKeyInput = ""
        textKeyClear = false
        visionKeyClear = false
        textProbe = .idle
        visionProbe = .idle
    }

    /// 测试用的是输入框里的值，不必先保存；Key 没重新填就用钥匙串里已有的。
    private func test(_ group: Group) {
        let rawEndpoint: String
        let rawModel: String
        let rawKey: String
        let clearPending: Bool
        let fallback: LLMSettings
        let account: String

        switch group {
        case .text:
            rawEndpoint = textEndpoint
            rawModel = textModel
            rawKey = textKeyInput
            clearPending = textKeyClear
            fallback = LLMSettings.textDefault
            account = AssistantPreferences.textAccount
        case .vision:
            rawEndpoint = visionEndpoint
            rawModel = visionModel
            rawKey = visionKeyInput
            clearPending = visionKeyClear
            fallback = LLMSettings.visionDefault
            account = AssistantPreferences.visionAccount
        }

        guard let url = AssistantPreferences.endpointURL(rawEndpoint, fallback: fallback.endpoint)
        else {
            setProbe(.failure("地址不是有效的 http 或 https 链接，先改地址再测试。"), group)
            return
        }
        let trimmedKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        var key: String?
        if !trimmedKey.isEmpty {
            key = trimmedKey
        } else if !clearPending {
            key = LLMKeychain.read(account: account)
        }
        let settings = LLMSettings(endpoint: url,
                                   model: model.isEmpty ? fallback.model : model,
                                   apiKey: key)

        setProbe(.running, group)
        Task { @MainActor in
            let ok = await LLMClient.probe(settings)
            setProbe(ok ? .success
                        : .failure("2 秒内没有拿到 /models 响应，请确认服务已启动、地址和 Key 正确。"),
                     group)
        }
    }

    private func setProbe(_ state: ProbeState, _ group: Group) {
        switch group {
        case .text: textProbe = state
        case .vision: visionProbe = state
        }
    }

    private func save() {
        errorText = nil
        notice = nil
        // 空输入表示"不改 Key"，所以传 nil；清除按钮单独用 clear 标记传递。
        let textChange = textKeyInput.isEmpty ? nil : textKeyInput
        let visionChange = visionKeyInput.isEmpty ? nil : visionKeyInput
        if let message = AssistantPreferences.save(
            textEndpoint: textEndpoint,
            textModel: textModel,
            textKeyChange: textChange,
            textKeyClear: textKeyClear,
            visionEndpoint: visionEndpoint,
            visionModel: visionModel,
            visionKeyChange: visionChange,
            visionKeyClear: visionKeyClear,
            allowRemoteText: allowRemoteText,
            allowRemoteImages: allowRemoteImages) {
            errorText = message
            return
        }
        dismiss()
    }

    /// 恢复默认立即生效（包括删掉钥匙串里的 Key），并重新载入表单让用户看到结果。
    private func restoreDefaults() {
        let resetError = AssistantPreferences.reset()
        if let resetError {
            errorText = resetError
            notice = nil
        } else {
            errorText = nil
            notice = "已恢复默认设置，钥匙串里的 Key 也已删除。"
        }
        load()
    }
}
