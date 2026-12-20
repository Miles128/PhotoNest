import Foundation
import CoreGraphics

// MARK: - 配置

/// 一次问答的模型与安全配置。云端发送默认全关：用户不显式打开，问题之外的任何东西都不出去。
public struct AssistantConfig: Sendable {
    public var text: LLMSettings
    public var vision: LLMSettings
    public var allowRemoteText: Bool
    public var allowRemoteImages: Bool
    public var maxInspect: Int
    public var maxRounds: Int

    public init(text: LLMSettings = .textDefault,
                vision: LLMSettings = .visionDefault,
                allowRemoteText: Bool = false,
                allowRemoteImages: Bool = false,
                maxInspect: Int = 6,
                maxRounds: Int = 3) {
        self.text = text
        self.vision = vision
        self.allowRemoteText = allowRemoteText
        self.allowRemoteImages = allowRemoteImages
        self.maxInspect = maxInspect
        self.maxRounds = maxRounds
    }
}

/// 一次问答的结果。`usedAssetIDs` 是回答里实际引用到的照片，方便界面跳转高亮。
public struct AssistantAnswer: Sendable {
    public let text: String
    public let usedAssetIDs: [Int64]
    public let inspectedAssetIDs: [Int64]
    public let rounds: Int

    public init(text: String, usedAssetIDs: [Int64], inspectedAssetIDs: [Int64], rounds: Int) {
        self.text = text
        self.usedAssetIDs = usedAssetIDs
        self.inspectedAssetIDs = inspectedAssetIDs
        self.rounds = rounds
    }
}

public enum AssistantError: LocalizedError {
    case emptyQuestion
    case remoteTextDisabled
    case libraryUnavailable

    public var errorDescription: String? {
        switch self {
        case .emptyQuestion:
            return "问题不能为空，请先输入想问的内容。"
        case .remoteTextDisabled:
            return "未开启云端文本发送，请在设置里允许，或改用本机模型。"
        case .libraryUnavailable:
            return "照片索引还没打开，暂时无法检索。"
        }
    }
}

// MARK: - 编排

/// 两阶段问答：先只在本地检索描述，再由模型决定要不要真的看图。
/// 全程只读：不写索引、不动文件、不导出。
public final class PhotoAssistant: @unchecked Sendable {
    /// 由调用方注入的取图闭包：返回长边不超过指定像素的 JPEG。
    /// Core 不直接依赖调用方怎么取图，CLI 和 App 各自复用已有的加载方式。
    public typealias ImageLoader = @Sendable (PhotoAsset, Int) async -> Data?

    private let assets: [PhotoAsset]
    private let peopleByAsset: [Int64: [String]]
    private let placesByAsset: [Int64: String]
    private let imageLoader: ImageLoader

    public init(assets: [PhotoAsset], peopleByAsset: [Int64: [String]],
                placesByAsset: [Int64: String] = [:], imageLoader: @escaping ImageLoader) {
        self.assets = assets
        self.peopleByAsset = peopleByAsset
        self.placesByAsset = placesByAsset
        self.imageLoader = imageLoader
    }

    /// 本地 768px 预览图 → JPEG。文件来源读原图缩略图，照片图库按需取一次本机大图。
    public static func jpegPreview(for asset: PhotoAsset, maxPixel: Int = 768) async -> Data? {
        let item = AIPendingAsset(id: asset.id, path: asset.path, thumbKey: asset.thumbKey,
                                  isFromPhotos: asset.isFromPhotos, photoID: asset.photoID)
        let image: CGImage?
        if asset.isFromPhotos, let photoID = asset.photoID {
            image = await PhotosScanner.localPreview(identifier: photoID, maxPixel: maxPixel)
                ?? AIEngine.loadImage(for: item, maxPixel: maxPixel)
        } else {
            image = AIEngine.loadImage(for: item, maxPixel: maxPixel)
        }
        guard let image else { return nil }
        return CaptionEngine.downsampledJPEG(image, maxPixel: maxPixel)
    }

    public func ask(_ question: String, config: AssistantConfig,
                    onStage: (@Sendable (String) -> Void)? = nil) async throws -> AssistantAnswer {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AssistantError.emptyQuestion }
        if !config.text.isLocal, !config.allowRemoteText { throw AssistantError.remoteTextDisabled }

        let found = LibrarySearch.search(query: trimmed, assets: assets,
                                        peopleByAsset: peopleByAsset,
                                        placesByAsset: placesByAsset,
                                        limit: LibrarySearch.candidateLimit)
        onStage?("已从本地描述中筛出 \(found.count) 张候选")
        guard !found.isEmpty else {
            return AssistantAnswer(
                text: "索引里没有找到和这个问题相关的照片描述。可以先用 `photonest caption` 为照片生成描述，或换一种说法再问。",
                usedAssetIDs: [], inspectedAssetIDs: [], rounds: 0)
        }

        var pool = found
        var nextLabelIndex = pool.count + 1
        let assetsByID = Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let textClient = LLMClient(settings: config.text)
        let visionClient = LLMClient(settings: config.vision)

        var messages: [LLMMessage] = [
            LLMMessage(role: "system", text: Self.systemMessage(pool)),
            LLMMessage(role: "user", text: trimmed),
        ]
        var rounds = 0
        var inspected: [Int64] = []
        var didSearch = false
        var didInspect = false
        let roundLimit = max(1, config.maxRounds)
        let inspectLimit = max(1, config.maxInspect)

        while rounds < roundLimit {
            rounds += 1
            let raw = try await textClient.complete(messages: messages, jsonMode: true)

            switch Self.parseAction(raw) {
            case .answer(let text):
                let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let final = answer.isEmpty ? raw : answer
                return AssistantAnswer(
                    text: final,
                    usedAssetIDs: Self.referencedAssetIDs(in: final, pool: pool, fallback: inspected),
                    inspectedAssetIDs: inspected,
                    rounds: rounds)

            case .search(let query):
                guard !didSearch else {
                    messages.append(LLMMessage(role: "user",
                                               text: "补充检索只能做一次，已经做过了。请基于现有候选直接回答，或请求识图。"))
                    continue
                }
                didSearch = true
                let extra = LibrarySearch.search(query: query, assets: assets,
                                                 peopleByAsset: peopleByAsset,
                                                 placesByAsset: placesByAsset,
                                                 limit: LibrarySearch.candidateLimit)
                var added = 0
                for candidate in extra where pool.count < LibrarySearch.candidateLimit {
                    guard !pool.contains(where: { $0.assetID == candidate.assetID }) else { continue }
                    var copy = candidate
                    copy.label = "P\(nextLabelIndex)"
                    nextLabelIndex += 1
                    pool.append(copy)
                    added += 1
                }
                pool.sort { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return (lhs.date ?? .distantPast) > (rhs.date ?? .distantPast)
                }
                onStage?("补充检索「\(query)」，新增 \(added) 张候选")
                messages[0] = LLMMessage(role: "system", text: Self.systemMessage(pool))

            case let .inspect(ids, question):
                guard !didInspect else {
                    messages.append(LLMMessage(role: "user",
                                               text: "识图只能做一次，已经做过了。请基于已有信息直接回答。"))
                    continue
                }

                let picked = ids.compactMap { label in pool.first { $0.label == label } }
                    .prefix(inspectLimit)
                guard !picked.isEmpty else {
                    messages.append(LLMMessage(role: "user",
                                               text: "给出的编号都不在候选里。请只引用候选列表里的 P 标签。"))
                    continue
                }
                didInspect = true

                // 图片出本机是单独的一次授权，和「发送文本」不共用开关。
                if !config.vision.isLocal, !config.allowRemoteImages {
                    onStage?("未开启云端识图，跳过识图直接回答")
                    messages.append(LLMMessage(
                        role: "user",
                        text: "识图已跳过：当前未开启云端识图。请只根据上面的本地描述回答，"
                            + "并在回答里说明「未开启云端识图」。"))
                    continue
                }

                onStage?("正在查看 \(picked.count) 张照片")
                var results: [String] = []
                for item in picked {
                    guard let asset = assetsByID[item.assetID] else {
                        results.append("\(item.label)：读不出这张照片")
                        continue
                    }
                    let maxPixel = 768
                    guard let jpeg = await imageLoader(asset, maxPixel) else {
                        results.append("\(item.label)：读不出这张照片（原件可能被移动或还在 iCloud 上）")
                        continue
                    }
                    inspected.append(asset.id)
                    let prompt = "用中文客观描述这张照片，重点回答：\(question)，不超过 80 字，不猜身份地点。"
                    do {
                        let description = try await visionClient.complete(
                            messages: [LLMMessage(role: "user", text: prompt, imageJPEGs: [jpeg])])
                        results.append("\(item.label)：\(Self.compact(description))")
                    } catch {
                        results.append("\(item.label)：识图失败（\(error.localizedDescription)）")
                    }
                }
                onStage?("识图完成，整理回答")
                messages.append(LLMMessage(
                    role: "user",
                    text: "【识图结果】\n" + results.joined(separator: "\n")
                        + "\n请结合这些结果回答用户的问题，只引用候选里的 P 标签；识图失败的照片不要臆测内容。"))
            }
        }

        // 轮次用完还没给出答案：把本地候选摘要直接交给用户，比让他等着不回应强。
        onStage?("模型没有在限定轮次内给出答案，改用本地候选摘要")
        let summary = LibrarySearch.describeCandidates(pool)
        return AssistantAnswer(
            text: "模型这次没有在 \(roundLimit) 轮内给出答案。本地检索到的候选如下：\n" + summary,
            usedAssetIDs: pool.map(\.assetID),
            inspectedAssetIDs: inspected,
            rounds: rounds)
    }

    // MARK: - 提示词

    public static func systemPrompt() -> String {
        """
        你是照片库的检索助手。用户在自己的 Mac 上问关于本机照片库的问题。
        规则：
        1. 只读。你只能描述和推荐照片，不能修改、删除、移动、导出任何照片，也不要建议用户这样做。
        2. 只引用候选列表里出现过的 P 标签，绝不编造候选之外的照片编号、文件名或内容。
        3. 描述来自本机的视觉模型，可能不准确。看不清、拿不准就直说不确定，不要猜人物身份、姓名、地点或事件。
        4. 回答用简体中文，简洁直接。推荐照片时要点明 P 标签（例：P3、P7），并说清为什么符合用户的问题。
        5. 如果候选中没有符合要求的照片，就明确说没有找到，不要凑数。
        """
    }

    public static func actionSchemaHint() -> String {
        """
        你每次只输出一个 JSON 对象，不要输出多余文字。可选动作：
        {"action":"search","query":"更精确的检索词"}
          当候选不够、需要换个说法重新在本地检索时用（最多用一次）。
        {"action":"inspect","ids":["P1","P3"],"question":"想确认的画面细节"}
          当需要真的看图才能判断时用（最多用一次），ids 只能取候选里的 P 标签。
        {"action":"answer","text":"给用户的中文回答"}
          信息够用时直接回答。
        不确定就用 answer 说明不确定，不要编造照片内容。
        """
    }

    private static func systemMessage(_ pool: [LibraryCandidate]) -> String {
        let description = LibrarySearch.describeCandidates(pool)
        return systemPrompt() + "\n\n" + actionSchemaHint()
            + "\n\n候选照片（每行格式：编号 | 日期 | 方向 | 人物数 | 描述 | 标签 | 人物）：\n"
            + description
    }

    // MARK: - 动作解析

    private enum Action {
        case answer(String)
        case search(String)
        case inspect(ids: [String], question: String)
    }

    /// 模型经常把 JSON 包在 ```json 围栏里，前后还带客套话；
    /// 解析失败时整段当回答，宁可回答粗糙也不能让一次提问直接报错。
    private static func parseAction(_ raw: String) -> Action {
        guard let dict = jsonObject(in: raw),
              let name = (dict["action"] as? String)?.lowercased() else {
            return .answer(raw)
        }
        switch name {
        case "search":
            let query = (dict["query"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return query.isEmpty ? .answer(raw) : .search(query)
        case "inspect":
            let ids = (dict["ids"] as? [Any])?.compactMap(normalizedLabel) ?? []
            let question = (dict["question"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !ids.isEmpty else { return .answer(raw) }
            return .inspect(ids: ids, question: question.isEmpty ? "画面里有什么" : question)
        case "answer":
            let text = (dict["text"] as? String) ?? (dict["answer"] as? String)
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .answer(raw)
            }
            return .answer(text)
        default:
            return .answer(raw)
        }
    }

    private static func jsonObject(in raw: String) -> [String: Any]? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = text.firstIndex(of: "{"),
           let end = text.lastIndex(of: "}"), start <= end {
            text = String(text[start...end])
        }
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return root
    }

    /// 模型可能回 "p1"、"1" 或 "P01"；统一成候选里用的 "P1" 形式。
    private static func normalizedLabel(_ value: Any) -> String? {
        let raw: String
        if let string = value as? String {
            raw = string
        } else if let number = value as? Int {
            raw = "P\(number)"
        } else {
            return nil
        }
        var digits = String(raw.uppercased().filter(\.isNumber))
        while digits.hasPrefix("0") { digits.removeFirst() }
        guard !digits.isEmpty else { return nil }
        return "P\(digits)"
    }

    // MARK: - 引用与截断

    /// 从回答里认出提到的 P 标签，换算成照片 id；一张都没提到就退回识图过的照片。
    private static func referencedAssetIDs(in text: String, pool: [LibraryCandidate],
                                           fallback: [Int64]) -> [Int64] {
        var byLabel: [String: Int64] = [:]
        for candidate in pool { byLabel[candidate.label] = candidate.assetID }

        var ids: [Int64] = []
        var seen = Set<Int64>()
        let characters = Array(text.uppercased())
        var index = 0
        while index < characters.count {
            guard characters[index] == "P" else { index += 1; continue }
            var cursor = index + 1
            var digits = ""
            while cursor < characters.count, characters[cursor].isNumber {
                digits.append(characters[cursor])
                cursor += 1
            }
            if !digits.isEmpty, let id = byLabel["P\(digits)"], !seen.contains(id) {
                ids.append(id)
                seen.insert(id)
            }
            index = max(cursor, index + 1)
        }
        return ids.isEmpty ? fallback : ids
    }

    private static func compact(_ text: String) -> String {
        let line = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return line.count > 120 ? String(line.prefix(120)) + "…" : line
    }
}
