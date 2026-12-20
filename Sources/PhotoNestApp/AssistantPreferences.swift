import Foundation
import PhotoNestCore

/// 问照片库当前生效的配置快照。只给界面看摘要用，不含 Key 本身。
struct AssistantSnapshot {
    var textEndpoint: String
    var textModel: String
    var visionEndpoint: String
    var visionModel: String
    var allowRemoteText: Bool
    var allowRemoteImages: Bool
    var textKeySet: Bool
    var visionKeySet: Bool
}

/// 问答配置的唯一读写入口。设置页和问答面板都走这里，
/// 免得键名散落在两处、改一个忘一个。
enum AssistantPreferences {
    /// 钥匙串里的 account：文本和视觉分开存，
    /// 因为两个端点可能指向不同服务商，Key 不一定通用。
    static let textAccount = "text"
    static let visionAccount = "vision"

    private enum Keys {
        static let textEndpoint = "photonest.assistant.textEndpoint"
        static let textModel = "photonest.assistant.textModel"
        static let visionEndpoint = "photonest.assistant.visionEndpoint"
        static let visionModel = "photonest.assistant.visionModel"
        static let allowRemoteText = "photonest.assistant.allowRemoteText"
        static let allowRemoteImages = "photonest.assistant.allowRemoteImages"

        static var all: [String] {
            [textEndpoint, textModel, visionEndpoint, visionModel,
             allowRemoteText, allowRemoteImages]
        }
    }

    /// 读偏好设置里的端点、模型与开关。没设置过的项回落到内置默认值
    /// （默认值本身还会吃 PHOTONEST_TEXT_* / PHOTONEST_VISION_* 环境变量）。
    static func snapshot() -> AssistantSnapshot {
        let defaults = UserDefaults.standard
        let textDefaults = LLMSettings.textDefault
        let visionDefaults = LLMSettings.visionDefault
        return AssistantSnapshot(
            textEndpoint: defaults.string(forKey: Keys.textEndpoint)
                ?? textDefaults.endpoint.absoluteString,
            textModel: defaults.string(forKey: Keys.textModel) ?? textDefaults.model,
            visionEndpoint: defaults.string(forKey: Keys.visionEndpoint)
                ?? visionDefaults.endpoint.absoluteString,
            visionModel: defaults.string(forKey: Keys.visionModel) ?? visionDefaults.model,
            allowRemoteText: defaults.bool(forKey: Keys.allowRemoteText),
            allowRemoteImages: defaults.bool(forKey: Keys.allowRemoteImages),
            textKeySet: LLMKeychain.hasKey(account: textAccount),
            visionKeySet: LLMKeychain.hasKey(account: visionAccount))
    }

    /// 真正发请求时用的配置：端点/模型来自 UserDefaults，
    /// Key 来自钥匙串；环境变量里分开的 TEXT/VISION_API_KEY 优先，
    /// 旧的统一 PHOTONEST_LLM_KEY 仅在端点不冲突时兼容生效。
    static func current() -> AssistantConfig {
        let defaults = UserDefaults.standard
        var text = LLMSettings.textDefault
        var vision = LLMSettings.visionDefault

        if let raw = defaults.string(forKey: Keys.textEndpoint), let url = URL(string: raw) {
            text.endpoint = url
        }
        if let raw = defaults.string(forKey: Keys.textModel), !raw.isEmpty { text.model = raw }
        if let raw = defaults.string(forKey: Keys.visionEndpoint), let url = URL(string: raw) {
            vision.endpoint = url
        }
        if let raw = defaults.string(forKey: Keys.visionModel), !raw.isEmpty { vision.model = raw }

        let sharedKey = ProcessInfo.processInfo.environment["PHOTONEST_LLM_KEY"] ?? ""
        LLMSettings.applySharedKey(sharedKey, text: &text, vision: &vision)
        if text.apiKey == nil { text.apiKey = LLMKeychain.read(account: textAccount) }
        if vision.apiKey == nil { vision.apiKey = LLMKeychain.read(account: visionAccount) }

        return AssistantConfig(
            text: text,
            vision: vision,
            allowRemoteText: defaults.bool(forKey: Keys.allowRemoteText),
            allowRemoteImages: defaults.bool(forKey: Keys.allowRemoteImages))
    }

    /// 保存设置。`textKeyChange` / `visionKeyChange` 为 nil 表示不改 Key，
    /// 非 nil 才写钥匙串（空串等价删除）；`...KeyClear` 为 true 时删除对应 Key。
    /// 返回中文错误信息，成功返回 nil。
    static func save(textEndpoint: String,
                     textModel: String,
                     textKeyChange: String?,
                     textKeyClear: Bool,
                     visionEndpoint: String,
                     visionModel: String,
                     visionKeyChange: String?,
                     visionKeyClear: Bool,
                     allowRemoteText: Bool,
                     allowRemoteImages: Bool) -> String? {
        guard let textURL = endpointURL(textEndpoint, fallback: LLMSettings.textDefault.endpoint)
        else { return "文本模型的服务地址不是有效的 http 或 https 链接，请检查后重试。" }
        guard let visionURL = endpointURL(visionEndpoint, fallback: LLMSettings.visionDefault.endpoint)
        else { return "视觉模型的服务地址不是有效的 http 或 https 链接，请检查后重试。" }

        // 先写钥匙串：它可能因为锁定或权限失败，失败时不动 UserDefaults，
        // 并且把已经改动的那一项回滚，避免两把 Key 只更新了一半。
        let oldTextKey = LLMKeychain.read(account: textAccount)
        let oldVisionKey = LLMKeychain.read(account: visionAccount)
        func restoreKeychain(_ old: String?, account: String) {
            if let old { _ = LLMKeychain.save(old, account: account) }
            else { _ = LLMKeychain.delete(account: account) }
        }
        func commit(change: String?, clear: Bool, account: String) -> Bool {
            if clear, !LLMKeychain.delete(account: account) { return false }
            if let change, !LLMKeychain.save(change, account: account) { return false }
            return true
        }

        if !commit(change: textKeyChange, clear: textKeyClear, account: textAccount) {
            restoreKeychain(oldVisionKey, account: visionAccount)
            restoreKeychain(oldTextKey, account: textAccount)
            return "文本模型的 Key 没能写入系统钥匙串，请确认钥匙串已解锁后重试。"
        }
        if !commit(change: visionKeyChange, clear: visionKeyClear, account: visionAccount) {
            restoreKeychain(oldTextKey, account: textAccount)
            restoreKeychain(oldVisionKey, account: visionAccount)
            return "视觉模型的 Key 没能写入系统钥匙串，请确认钥匙串已解锁后重试。"
        }

        let defaults = UserDefaults.standard
        defaults.set(textURL.absoluteString, forKey: Keys.textEndpoint)
        defaults.set(modelValue(textModel, fallback: LLMSettings.textDefault.model),
                     forKey: Keys.textModel)
        defaults.set(visionURL.absoluteString, forKey: Keys.visionEndpoint)
        defaults.set(modelValue(visionModel, fallback: LLMSettings.visionDefault.model),
                     forKey: Keys.visionModel)
        defaults.set(allowRemoteText, forKey: Keys.allowRemoteText)
        defaults.set(allowRemoteImages, forKey: Keys.allowRemoteImages)
        return nil
    }

    /// 用户是否保存过问答配置：没保存过时菜单不显示「问照片库」，避免空入口噪音。
    static func hasSavedConfiguration() -> Bool {
        let defaults = UserDefaults.standard
        if Keys.all.contains(where: { defaults.object(forKey: $0) != nil }) { return true }
        return LLMKeychain.hasKey(account: textAccount) || LLMKeychain.hasKey(account: visionAccount)
    }

    /// 恢复默认：偏好设置全部清掉，两把 Key 也从钥匙串里删掉。
    /// 返回错误说明；钥匙串删除失败时不谎称已删除。
    static func reset() -> String? {
        let textDeleted = LLMKeychain.delete(account: textAccount)
        let visionDeleted = LLMKeychain.delete(account: visionAccount)
        let defaults = UserDefaults.standard
        for key in Keys.all { defaults.removeObject(forKey: key) }
        if !textDeleted || !visionDeleted {
            return "偏好设置已恢复默认，但钥匙串里的 Key 没能删除（\(textDeleted ? "文本正常" : "文本失败")、\(visionDeleted ? "视觉正常" : "视觉失败")），请解锁钥匙串后重试。"
        }
        return nil
    }

    /// 空地址回落到默认端点；非空必须是带主机名的 http(s) 地址。
    /// 不校验的话，`ollama serve` 这种手误会被当成相对 URL 静默发出去。
    /// 设置页的"测试连接"也走这里，保证测试和保存用的是同一套校验。
    static func endpointURL(_ raw: String, fallback: URL) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return fallback }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    private static func modelValue(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }
}
