import Foundation
import Security

/// 问答用的 API Key 只放系统钥匙串。UserDefaults 是明文 plist，
/// 备份、同步、日志都可能把它带出去，所以不给它留任何落盘路径。
///
/// 这里刻意不设置 access group：让系统按当前 App 的 designated requirement
/// 决定归属。打包脚本固定了 identifier（com.sihai.photonest），
/// 所以重新构建出来的 app 仍然读得到之前存的 Key。
public enum LLMKeychain {
    public static let service = "com.sihai.photonest.assistant"

    /// 读不到（没存过、被拒绝访问、条目损坏）一律返回 nil，调用方按"没有 Key"处理。
    public static func read(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    /// 空字符串等价于删除：本机 Ollama 本来就不需要 Key，
    /// 让"清空输入框"和"清除按钮"落到同一个语义上，界面就不用区分两种路径。
    @discardableResult
    public static func save(_ key: String, account: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return delete(account: account) }
        guard let data = trimmed.data(using: .utf8) else { return false }

        let query = baseQuery(account: account)
        let updates = [kSecValueData as String: data] as CFDictionary
        let updateStatus = SecItemUpdate(query as CFDictionary, updates)
        if updateStatus == errSecSuccess { return true }
        // 只有"条目还不存在"才该新增，其它失败（钥匙串锁定、被拒绝）直接报失败，
        // 免得把真实原因盖成一次 SecItemAdd 的重复项错误。
        guard updateStatus == errSecItemNotFound else { return false }

        var item = query
        item[kSecValueData as String] = data
        // AfterFirstUnlock：开机解锁一次之后就可用，符合"打开 app 提问"的场景，
        // 同时比 Always 保守。
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    public static func delete(account: String) -> Bool {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        // 本来就不存在也算删除成功：调用方只关心"用完之后不存在"。
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// 只看有没有条目，不取内容：判断"已设置/未设置"时没必要让明文 Key 进内存。
    public static func hasKey(account: String) -> Bool {
        var query = baseQuery(account: account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
