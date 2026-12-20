import Foundation
import CoreGraphics
import ImageIO

// MARK: - 设置

/// 本机视觉模型的连接参数。
/// 系统 Vision 没有图像描述能力，`FoundationModels` 也不是每台机器都有，
/// 所以描述交给本机的 Ollama / LM Studio：只连 127.0.0.1，不访问任何外部地址。
public struct CaptionSettings: Sendable {
    public static let defaultEndpoint = URL(string: "http://127.0.0.1:11434")!
    public static let defaultModel = "qwen2.5vl:3b"
    /// 提示词刻意收窄：只让模型描述看得见的画面，避免它编人物身份、地点和事件。
    public static let defaultPrompt = "用一句中文客观描述这张照片的主要内容，40 字以内。只描述看得见的画面，不猜人物身份、地点或事件。"

    public var endpoint: URL
    public var model: String
    public var prompt: String

    public init(endpoint: URL = CaptionSettings.defaultEndpoint,
                model: String = CaptionSettings.defaultModel,
                prompt: String = CaptionSettings.defaultPrompt) {
        self.endpoint = endpoint
        self.model = model
        self.prompt = prompt
    }

    /// 只接受本机回环地址作为描述服务端点：描述请求会携带照片图像，绝不能悄悄发去远端。
    public static func isLocalEndpoint(_ url: URL) -> Bool {
        switch url.host?.lowercased() {
        case "127.0.0.1", "localhost", "::1": return true
        default: return false
        }
    }

    /// 每次取用时读一次环境变量，方便在终端里临时换模型而不改代码。
    public static var `default`: CaptionSettings {
        var settings = CaptionSettings()
        let environment = ProcessInfo.processInfo.environment
        if let raw = environment["PHOTONEST_CAPTION_ENDPOINT"]?.trimmingCharacters(in: .whitespaces),
           !raw.isEmpty, let url = URL(string: raw), isLocalEndpoint(url) {
            settings.endpoint = url
        }
        if let raw = environment["PHOTONEST_CAPTION_MODEL"]?.trimmingCharacters(in: .whitespaces),
           !raw.isEmpty {
            settings.model = raw
        }
        return settings
    }
}

// MARK: - 无模型时的兜底描述

/// 没有本机模型时，用索引里已有的字段拼一句描述。
/// 纯函数，不读磁盘：检查器和搜索结果能在任何时刻即时拿到这句话。
public enum CaptionComposer {
    public static func compose(for asset: PhotoAsset) -> String? {
        var parts: [String] = []

        if !asset.visionLabels.isEmpty {
            parts.append(asset.visionLabels.prefix(3).joined(separator: "、"))
        }
        if let faces = asset.faceCount, faces > 0 {
            parts.append("画面中有 \(faces) 个人")
        }
        if let ratio = asset.aspectRatio {
            if ratio >= 1.2 { parts.append("横向构图") }
            else if ratio <= 0.83 { parts.append("竖向构图") }
        }
        // 只有拍摄时段和构图方向撑不出一句有用的描述，宁可不占这一行的位置。
        let hasContent = !parts.isEmpty
            || (asset.camera?.isEmpty == false)
            || (asset.ocrText?.isEmpty == false)
        guard hasContent else { return nil }

        parts.append("\(timeOfDay(asset.takenAt ?? asset.mtime))拍摄")
        if let camera = asset.camera?.trimmingCharacters(in: .whitespaces), !camera.isEmpty {
            parts.append("用 \(camera) 拍摄")
        }
        if let line = firstLine(of: asset.ocrText) {
            parts.append("文字：\(line)")
        }
        return parts.joined(separator: "；")
    }

    /// OCR 可能是一整屏文字，只取首行并截断，避免把检查器撑长。
    private static func firstLine(of text: String?) -> String? {
        guard let text else { return nil }
        let line = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
            ?? text.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return nil }
        return line.count > 24 ? String(line.prefix(24)) + "…" : line
    }

    private static func timeOfDay(_ date: Date) -> String {
        switch Calendar.current.component(.hour, from: date) {
        case 5..<8: return "清晨"
        case 8..<11: return "上午"
        case 11..<13: return "中午"
        case 13..<17: return "下午"
        case 17..<20: return "傍晚"
        default: return "夜间"
        }
    }
}

// MARK: - 错误

public enum CaptionError: LocalizedError {
    case serviceUnavailable(endpoint: URL, model: String)
    case modelNotFound(model: String)
    case remoteEndpointNotAllowed(endpoint: URL)
    case imageUnavailable
    case requestFailed(String)
    case emptyAnswer

    public var errorDescription: String? {
        switch self {
        case let .serviceUnavailable(endpoint, model):
            let text = Self.endpointText(endpoint)
            let target = endpoint == CaptionSettings.defaultEndpoint ? "默认 \(text)" : text
            return "未检测到本机模型服务（\(target)），请先安装 Ollama 并执行 ollama pull \(model)"
        case let .remoteEndpointNotAllowed(endpoint):
            return "画面描述只允许连接本机模型服务（127.0.0.1 / localhost），已拒绝地址：\(Self.endpointText(endpoint))。照片图像不会发送到远端。"
        case let .modelNotFound(model):
            return "本机模型服务里没有「\(model)」这个模型，请先执行 ollama pull \(model)，或用 --model 指定已安装的模型"
        case .imageUnavailable:
            return "读不出这张照片：原件可能被移动，或还在 iCloud 上没下载"
        case let .requestFailed(message):
            return "本机模型服务返回了异常：\(message)"
        case .emptyAnswer:
            return "本机模型没有给出可用的描述"
        }
    }

    private static func endpointText(_ url: URL) -> String {
        guard let host = url.host else { return url.absoluteString }
        guard let port = url.port else { return host }
        return "\(host):\(port)"
    }
}

// MARK: - 引擎

/// 用本机视觉模型给照片生成一句中文描述，结果写进 `asset_ai`（kind = caption）。
/// 不下载模型、不联网到本机以外的地址；服务没起来就报错退出，不重试、不阻塞。
public final class CaptionEngine: @unchecked Sendable {
    private let db: PhotoDatabase
    private let lock = NSLock()
    private var lastErrorMessage: String?

    public init(db: PhotoDatabase) {
        self.db = db
    }

    /// 最近一次运行里第一条失败原因：命令行和界面直接用它提示用户。
    public var lastError: String? {
        lock.lock(); defer { lock.unlock() }
        return lastErrorMessage
    }

    /// 本机模型服务是否在运行。2 秒超时：没装的时候不该让调用方等。
    /// 非本机地址直接视为不可用，绝不发探测请求。
    public static func probe(settings: CaptionSettings) async -> Bool {
        guard CaptionSettings.isLocalEndpoint(settings.endpoint) else { return false }
        var request = URLRequest(url: settings.endpoint.appendingPathComponent("api/tags"))
        request.timeoutInterval = 2
        let session = makeSession(timeout: 2)
        defer { session.invalidateAndCancel() }
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    /// 逐张生成描述。默认串行：本机模型一次只吃一两个请求，排满反而更慢。
    /// 失败的照片不写库，下次重跑会再试；单次运行里每张只试一次，不会卡在坏图上。
    @discardableResult
    public func run(settings: CaptionSettings = .default,
                    limit: Int? = nil,
                    concurrency: Int = 1,
                    onProgress: (AIProgress) -> Void = { _ in },
                    shouldStop: () -> Bool = { false }) async -> AIProgress {
        resetError()

        var pending = db.assetsNeedingAI(kind: .caption)
        if let limit, limit > 0 { pending = Array(pending.prefix(limit)) }
        var progress = AIProgress(kind: .caption, scanned: 0, total: pending.count)
        onProgress(progress)
        guard CaptionSettings.isLocalEndpoint(settings.endpoint) else {
            let message = CaptionError.remoteEndpointNotAllowed(endpoint: settings.endpoint).localizedDescription
            record(error: message)
            progress.scanned = pending.count
            progress.failed = pending.count
            onProgress(progress)
            return progress
        }
        guard !pending.isEmpty else { return progress }

        var processed = 0
        var failed = 0
        let width = max(1, min(concurrency, 2))

        while processed < pending.count {
            if shouldStop() { break }
            let end = min(processed + width, pending.count)
            let slice = Array(pending[processed..<end])

            let outcomes = await withTaskGroup(
                of: (id: Int64, caption: String?, error: String?).self
            ) { group in
                for item in slice {
                    group.addTask {
                        do {
                            let caption = try await Self.describe(item: item, settings: settings)
                            return (item.id, caption, nil)
                        } catch {
                            return (item.id, nil, error.localizedDescription)
                        }
                    }
                }
                var collected: [(id: Int64, caption: String?, error: String?)] = []
                for await outcome in group { collected.append(outcome) }
                return collected
            }

            var results: [AIResult] = []
            for outcome in outcomes {
                guard let caption = outcome.caption else {
                    failed += 1
                    record(error: outcome.error)
                    continue
                }
                results.append(AIResult(assetID: outcome.id, kind: .caption, payload: caption))
            }
            db.saveAIResults(results)

            processed = end
            progress.scanned = processed
            progress.failed = failed
            onProgress(progress)
        }

        return progress
    }

    // MARK: - 单张

    private func record(error message: String?) {
        guard let message else { return }
        lock.lock()
        if lastErrorMessage == nil { lastErrorMessage = message }
        lock.unlock()
    }

    /// 每次开跑前清掉上一轮的提示，免得把旧原因挂在新结果上。
    private func resetError() {
        lock.lock()
        lastErrorMessage = nil
        lock.unlock()
    }

    private static func describe(item: AIPendingAsset, settings: CaptionSettings) async throws -> String {
        guard CaptionSettings.isLocalEndpoint(settings.endpoint) else {
            throw CaptionError.remoteEndpointNotAllowed(endpoint: settings.endpoint)
        }
        guard let image = await loadImage(for: item) else { throw CaptionError.imageUnavailable }
        guard let jpeg = jpegData(image) else { throw CaptionError.imageUnavailable }

        var request = URLRequest(url: settings.endpoint.appendingPathComponent("api/chat"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 首次加载模型要几十秒，给足 120 秒；超时就算这一张失败，不重试。
        request.timeoutInterval = 120
        let body: [String: Any] = [
            "model": settings.model,
            "messages": [[
                "role": "user",
                "content": settings.prompt,
                "images": [jpeg.base64EncodedString()],
            ]],
            "stream": false,
            "options": ["temperature": 0.2, "num_predict": 96],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await chatSession.data(for: request)
        } catch {
            throw CaptionError.serviceUnavailable(endpoint: settings.endpoint, model: settings.model)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if let failure = errorMessage(from: data) {
            if status == 404 || failure.contains("not found") {
                throw CaptionError.modelNotFound(model: settings.model)
            }
            throw CaptionError.requestFailed(failure)
        }
        guard (200..<300).contains(status) else {
            throw CaptionError.requestFailed("HTTP \(status)")
        }
        guard let raw = content(from: data), let caption = sanitize(raw) else {
            throw CaptionError.emptyAnswer
        }
        return caption
    }

    /// 文件来源读原图缩略图，照片图库按需再取一次本机大图，都压到 768px 再编码。
    private static func loadImage(for item: AIPendingAsset) async -> CGImage? {
        let maxPixel = 768
        let image: CGImage?
        if item.isFromPhotos, let photoID = item.photoID {
            image = await PhotosScanner.localPreview(identifier: photoID, maxPixel: maxPixel)
                ?? AIEngine.loadImage(for: item, maxPixel: maxPixel)
        } else {
            image = AIEngine.loadImage(for: item, maxPixel: maxPixel)
        }
        guard let image else { return nil }
        return bounded(image, maxPixel: maxPixel)
    }

    /// 长边超过 768 再缩一次；缩完才编码，整个过程的峰值内存只有这一张小图。
    static func bounded(_ image: CGImage, maxPixel: Int) -> CGImage {
        let longest = max(image.width, image.height)
        guard longest > maxPixel else { return image }
        let scale = Double(maxPixel) / Double(longest)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return image }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    /// 描述引擎和问答引擎共用这条编码路径；参数不变，行为不变。
    static func downsampledJPEG(_ image: CGImage, maxPixel: Int = 768) -> Data? {
        jpegData(bounded(image, maxPixel: maxPixel))
    }

    static func jpegData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image,
                                   [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    // MARK: - 响应解析

    private static func content(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = root["message"] as? [String: Any] else { return nil }
        return message["content"] as? String
    }

    private static func errorMessage(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return root["error"] as? String
    }

    /// 模型爱给整句加引号、写成一串列表；这里压成一行一句话。
    /// 明显是「抱歉，我无法…」的拒答当作失败处理，否则会把免责声明写进索引。
    private static func sanitize(_ raw: String) -> String? {
        var text = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let pairs = [("\"", "\""), ("“", "”"), ("「", "」"), ("『", "』")]
        for (open, close) in pairs where text.hasPrefix(open) && text.hasSuffix(close) && text.count >= 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            break
        }
        while text.contains("  ") {
            text = text.replacingOccurrences(of: "  ", with: " ")
        }
        guard !text.isEmpty, !text.contains("抱歉"), !text.contains("无法") else { return nil }
        return text.count > 200 ? String(text.prefix(200)) + "…" : text
    }

    private static func makeSession(timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 5
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }

    /// 描述请求固定 120 秒超时，复用一个会话，避免每张照片新建连接池。
    private static let chatSession = makeSession(timeout: 120)
}
