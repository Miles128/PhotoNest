import Foundation

// MARK: - 消息

/// 一条对话消息。图片按 OpenAI 视觉格式放进 content 数组，
/// 本机 Ollama 的 /v1 兼容接口和云端服务都吃这一套，不用为两者写两套协议。
public struct LLMMessage: Sendable {
    public let role: String
    public let text: String
    public let imageJPEGs: [Data]

    public init(role: String = "user", text: String, imageJPEGs: [Data] = []) {
        self.role = role
        self.text = text
        self.imageJPEGs = imageJPEGs
    }
}

// MARK: - 设置

/// 一个 OpenAI 兼容端点的连接参数。
/// 本机 Ollama 和云端（DeepSeek / OpenAI / LM Studio）都是 /chat/completions，
/// 所以只有地址、模型名、key 和超时的区别。
public struct LLMSettings: Sendable {
    public var endpoint: URL
    public var model: String
    public var apiKey: String?
    public var timeout: TimeInterval

    public init(endpoint: URL, model: String, apiKey: String? = nil,
                timeout: TimeInterval = 60) {
        self.endpoint = endpoint
        self.model = model
        self.apiKey = apiKey
        self.timeout = timeout
    }

    /// 负责「选照片、写回答」的文本模型。7B 在消费级机器上够用，首次加载也不会等太久。
    public static var textDefault: LLMSettings {
        var settings = LLMSettings(endpoint: URL(string: "http://127.0.0.1:11434/v1")!,
                                   model: "qwen2.5:7b",
                                   timeout: 60)
        applyEnvironment(&settings, prefix: "PHOTONEST_TEXT")
        return settings
    }

    /// 负责「看一张图并回答一个具体问题」的视觉模型。要加载图像编码器，超时给得更宽。
    public static var visionDefault: LLMSettings {
        var settings = LLMSettings(endpoint: URL(string: "http://127.0.0.1:11434/v1")!,
                                   model: "qwen2.5vl:3b",
                                   timeout: 120)
        applyEnvironment(&settings, prefix: "PHOTONEST_VISION")
        return settings
    }

    /// 每次取用时读一次环境变量，方便在终端里临时换端点或模型而不改代码。
    private static func applyEnvironment(_ settings: inout LLMSettings, prefix: String) {
        let environment = ProcessInfo.processInfo.environment
        if let raw = environment["\(prefix)_ENDPOINT"]?.trimmingCharacters(in: .whitespaces),
           !raw.isEmpty, let url = URL(string: raw) {
            settings.endpoint = url
        }
        if let raw = environment["\(prefix)_MODEL"]?.trimmingCharacters(in: .whitespaces),
           !raw.isEmpty {
            settings.model = raw
        }
        // 文本与视觉端点可能指向不同服务商，Key 必须分开配：PHOTONEST_TEXT_API_KEY / PHOTONEST_VISION_API_KEY。
        // 旧版统一的 PHOTONEST_LLM_KEY 由 applySharedKey 在两个端点不冲突时才补上，避免把 A 的 Key 发给 B。
        if let key = environment["\(prefix)_API_KEY"]?.trimmingCharacters(in: .whitespaces),
           !key.isEmpty {
            settings.apiKey = key
        }
    }

    /// 兼容旧版统一的 PHOTONEST_LLM_KEY：只在能明确归属时才填充。
    /// 两个端点相同 → 都可以用；一端本机一端远端 → 只给远端；两端是不同远端服务 → 不猜，留在各自 *_API_KEY 配置。
    public static func applySharedKey(_ rawKey: String,
                                      text: inout LLMSettings,
                                      vision: inout LLMSettings) {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        let sameEndpoint = text.endpoint.host?.lowercased() == vision.endpoint.host?.lowercased()
            && text.endpoint.port == vision.endpoint.port
            && text.endpoint.scheme?.lowercased() == vision.endpoint.scheme?.lowercased()
        if sameEndpoint {
            if text.apiKey == nil { text.apiKey = key }
            if vision.apiKey == nil { vision.apiKey = key }
            return
        }
        if text.isLocal, !vision.isLocal, vision.apiKey == nil {
            vision.apiKey = key
        } else if !text.isLocal, vision.isLocal, text.apiKey == nil {
            text.apiKey = key
        }
    }

    /// 本机端点视为可信：只有指向本机的请求才不受「允许云端」开关限制。
    public var isLocal: Bool {
        switch endpoint.host?.lowercased() {
        case "127.0.0.1", "localhost", "::1": return true
        default: return false
        }
    }
}

// MARK: - 错误

public enum LLMError: LocalizedError {
    /// `local` 用来把「服务没起来」和「网络/地址不对」分开，给用户的建议完全不同。
    case unreachable(endpoint: URL, local: Bool)
    case unauthorized(endpoint: URL, status: Int)
    case modelNotFound(model: String)
    case timedOut
    case emptyReply
    case http(status: Int, detail: String?)
    case badResponse

    public var errorDescription: String? {
        switch self {
        case let .unreachable(endpoint, local):
            let target = Self.endpointText(endpoint)
            if local {
                return "连不上本机模型服务（\(target)）。请确认已安装并启动 Ollama（ollama serve），"
                    + "或改用 --text-endpoint / --vision-endpoint 指向其他兼容服务。"
            }
            return "连不上模型服务（\(target)）。请检查网络、endpoint 地址和 API Key。"
        case let .unauthorized(endpoint, status):
            return "模型服务拒绝了请求（HTTP \(status)，\(Self.endpointText(endpoint))）。"
                + "请检查 API Key 是否有效，以及这个账号是否有该模型的权限。"
        case let .modelNotFound(model):
            return "模型服务里没有「\(model)」这个模型。请确认模型名，或先拉取：ollama pull \(model)。"
        case .timedOut:
            return "模型服务超时没有回应。本机模型首次加载较慢，可以稍后再试；也可以换个小一点的模型。"
        case .emptyReply:
            return "模型返回了空内容。可以稍后重试，或换一个模型。"
        case let .http(status, detail):
            let suffix = detail.map { "：\($0)" } ?? ""
            return "模型服务返回了异常（HTTP \(status)）\(suffix)"
        case .badResponse:
            return "模型返回的内容不是有效的 /chat/completions 响应，请确认 endpoint 指向的是 OpenAI 兼容接口。"
        }
    }

    private static func endpointText(_ url: URL) -> String {
        guard let host = url.host else { return url.absoluteString }
        guard let port = url.port else { return host }
        return "\(host):\(port)"
    }
}

// MARK: - 客户端

/// OpenAI 兼容的对话客户端。只发请求、只读响应，不重试、不缓存。
public final class LLMClient: @unchecked Sendable {
    private let settings: LLMSettings

    public init(settings: LLMSettings) {
        self.settings = settings
    }

    /// 单一的问答入口。`jsonMode` 只对支持 response_format 的服务有用，
    /// 不支持的实现会忽略它，所以调用方仍要自己容错解析。
    public func complete(messages: [LLMMessage], jsonMode: Bool = false) async throws -> String {
        var body: [String: Any] = [
            "model": settings.model,
            "messages": messages.map(Self.payload(for:)),
            "temperature": 0.2,
            "stream": false,
        ]
        if jsonMode {
            body["response_format"] = ["type": "json_object"]
        }

        var request = URLRequest(url: settings.endpoint.appendingPathComponent("chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = settings.apiKey, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = settings.timeout
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let session = Self.makeSession(timeout: settings.timeout)
        defer { session.invalidateAndCancel() }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw LLMError.timedOut
        } catch {
            throw LLMError.unreachable(endpoint: settings.endpoint, local: settings.isLocal)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let detail = Self.errorDetail(from: data)
        switch status {
        case 401, 403:
            throw LLMError.unauthorized(endpoint: settings.endpoint, status: status)
        case 404:
            throw LLMError.modelNotFound(model: settings.model)
        case 200..<300:
            break
        default:
            throw LLMError.http(status: status, detail: detail)
        }

        guard let content = Self.content(from: data) else {
            throw detail.map { LLMError.http(status: status, detail: $0) } ?? LLMError.badResponse
        }
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw LLMError.emptyReply }
        return text
    }

    /// 探活只看 /models 是否 2xx：不下载模型、不发提示词，没装的时候不该让调用方干等。
    public static func probe(_ settings: LLMSettings) async -> Bool {
        var request = URLRequest(url: settings.endpoint.appendingPathComponent("models"))
        request.timeoutInterval = 2
        if let key = settings.apiKey, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let session = makeSession(timeout: 2)
        defer { session.invalidateAndCancel() }
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    // MARK: - 请求组装

    private static func payload(for message: LLMMessage) -> [String: Any] {
        guard !message.imageJPEGs.isEmpty else {
            return ["role": message.role, "content": message.text]
        }
        var parts: [[String: Any]] = [["type": "text", "text": message.text]]
        for jpeg in message.imageJPEGs {
            let url = "data:image/jpeg;base64," + jpeg.base64EncodedString()
            parts.append(["type": "image_url", "image_url": ["url": url]])
        }
        return ["role": message.role, "content": parts]
    }

    // MARK: - 响应解析

    /// 标准 OpenAI 响应是 choices[0].message.content 字符串；
    /// 少数兼容实现会把它拆成内容片段数组，这里两种都接受。
    private static func content(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else { return nil }
        if let text = message["content"] as? String { return text }
        if let parts = message["content"] as? [[String: Any]] {
            let texts = parts.compactMap { $0["text"] as? String }
            return texts.isEmpty ? nil : texts.joined(separator: "\n")
        }
        return nil
    }

    /// 服务端通常把原因放在 error.message 或 error 里，取出来拼进中文错误。
    private static func errorDetail(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        if let text = root["error"] as? String, !text.isEmpty { return text }
        if let error = root["error"] as? [String: Any] {
            if let text = error["message"] as? String, !text.isEmpty { return text }
            if let text = error["type"] as? String, !text.isEmpty { return text }
        }
        return nil
    }

    private static func makeSession(timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 10
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }
}
