import Foundation
import Darwin
import PhotoNestCore

/// 无界面的命令行入口，方便验证扫描链路和在终端里批量建索引。
@main
struct PhotoNestCLI {
    static func main() async {
        var arguments = Array(CommandLine.arguments.dropFirst())
        let command = arguments.isEmpty ? "help" : arguments.removeFirst()

        switch command {
        case "scan":
            await runScan(paths: arguments)
        case "ai":
            // 画面描述走本机模型服务，和 Vision 那批分析不是一条通道。
            let kind = parseKind(arguments)
            if kind == .caption {
                await runCaption(arguments)
            } else {
                await runAI(kind: kind)
            }
        case "caption":
            await runCaption(arguments)
        case "ask":
            await runAsk(arguments)
        case "list":
            runList()
        case "roots":
            runRoots()
        case "help", "--help", "-h":
            printUsage()
        default:
            printUsage()
            exit(1)
        }
    }

    /// 统一失败出口：错误写 stderr，退出码非 0，方便脚本管道判断。
    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }

    /// `--kind=ocr`，缺省是 OCR；写错直接报错退出，不静默退回 OCR 跑错整库。
    private static func parseKind(_ arguments: [String]) -> AIKind {
        guard let raw = arguments.first(where: { $0.hasPrefix("--kind=") })?
            .split(separator: "=", maxSplits: 1).last
        else { return .ocr }
        let value = String(raw)
        guard let kind = AIKind(rawValue: value), value != AIKind.caption.rawValue else {
            fail("未知的 --kind=\(value)。可选值：" + AIKind.allCases.filter { $0 != .caption }.map(\.rawValue).joined(separator: " | "))
        }
        return kind
    }

    private static func runAI(kind: AIKind) async {
        guard let library = try? PhotoLibrary() else {
            fail("失败：无法打开索引（\(Storage.databaseURL.path)）")
        }
        let pending = library.pendingAICount(kind: kind)
        guard pending > 0 else {
            print("\(kind.title)：没有待处理的照片")
            return
        }

        print("\(kind.title)：待处理 \(pending) 张")
        let engine = library.makeAIEngine()
        let started = Date()
        let result = await engine.run(kind: kind, onProgress: { progress in
            let percent = String(format: "%5.1f%%", progress.fraction * 100)
            print("\r[\(kind.title)] \(percent)  \(progress.scanned)/\(progress.total)", terminator: "")
            fflush(stdout)
        }, shouldStop: { false })

        let elapsed = Date().timeIntervalSince(started)
        print("")
        // 人脸识别写完后与 App 保持一致：立刻整理人物分组。
        if kind == .faces, result.scanned > result.failed {
            for _ in 0..<2 {
                let clusters = PersonClusterer.clusters(from: library.faces())
                if library.applyPersonClusters(clusters) { break }
            }
        }
        print("完成：\(result.scanned - result.failed) 张成功，\(result.failed) 张失败，用时 \(String(format: "%.1f", elapsed)) 秒")
        print("索引：\(Storage.databaseURL.path)")
        if result.failed > 0 { exit(1) }
    }

    /// 用本机视觉模型生成画面描述。服务没起来就说明原因后退出，不重试、不挂起。
    private static func runCaption(_ arguments: [String]) async {
        var settings = CaptionSettings.default
        if let raw = argument("--model=", in: arguments), !raw.isEmpty {
            settings.model = raw
        }
        if let raw = argument("--endpoint=", in: arguments) {
            guard let url = URL(string: raw), CaptionSettings.isLocalEndpoint(url) else {
                fail(CaptionError.remoteEndpointNotAllowed(endpoint: URL(string: raw) ?? CaptionSettings.defaultEndpoint).localizedDescription)
            }
            settings.endpoint = url
        }
        let limit = argument("--limit=", in: arguments).flatMap(Int.init)

        guard let library = try? PhotoLibrary() else {
            fail("失败：无法打开索引（\(Storage.databaseURL.path)）")
        }

        guard await CaptionEngine.probe(settings: settings) else {
            fail(CaptionError.serviceUnavailable(endpoint: settings.endpoint,
                                                 model: settings.model).localizedDescription)
        }

        let pending = min(limit ?? Int.max, library.pendingAICount(kind: .caption))
        guard pending > 0 else {
            print("生成描述：没有待处理的照片")
            return
        }

        print("生成描述：待处理 \(pending) 张，模型 \(settings.model)")
        let engine = CaptionEngine(db: library.db)
        let started = Date()
        let result = await engine.run(settings: settings, limit: limit, onProgress: { progress in
            let percent = String(format: "%5.1f%%", progress.fraction * 100)
            print("\r[生成描述] \(percent)  \(progress.scanned)/\(progress.total)", terminator: "")
            fflush(stdout)
        }, shouldStop: { false })

        let elapsed = Date().timeIntervalSince(started)
        print("")
        print("完成：\(result.scanned - result.failed) 张成功，\(result.failed) 张失败，用时 \(String(format: "%.1f", elapsed)) 秒")
        if let message = engine.lastError {
            print("提示：\(message)")
        }
        print("索引：\(Storage.databaseURL.path)")
        if result.failed > 0 { exit(1) }
    }

    /// `photonest ask "问题"`：先本地检索，再让模型决定要不要看图。
    /// 只读：不写库、不动文件，模型只看得到候选描述（以及用户允许时的缩略图）。
    private static func runAsk(_ arguments: [String]) async {
        guard let question = arguments.first(where: { !$0.hasPrefix("--") }) else {
            print("用法：photonest ask \"问题\" [--text-model=] [--text-endpoint=] [--vision-model=] [--vision-endpoint=] [--key=] [--allow-remote-text] [--allow-remote-images] [--inspect=6] [--dry-run] [--json]")
            return
        }

        var text = LLMSettings.textDefault
        var vision = LLMSettings.visionDefault
        if let raw = argument("--text-model=", in: arguments), !raw.isEmpty { text.model = raw }
        if let raw = argument("--text-endpoint=", in: arguments), let url = URL(string: raw) {
            text.endpoint = url
        }
        if let raw = argument("--vision-model=", in: arguments), !raw.isEmpty { vision.model = raw }
        if let raw = argument("--vision-endpoint=", in: arguments), let url = URL(string: raw) {
            vision.endpoint = url
        }
        if let raw = argument("--key=", in: arguments), !raw.isEmpty {
            text.apiKey = raw
            vision.apiKey = raw
        } else {
            // 旧版统一环境变量：仅在端点不冲突时补上，避免把 A 的 Key 发给 B。
            let shared = ProcessInfo.processInfo.environment["PHOTONEST_LLM_KEY"] ?? ""
            LLMSettings.applySharedKey(shared, text: &text, vision: &vision)
        }

        var config = AssistantConfig(text: text, vision: vision,
                                     allowRemoteText: arguments.contains("--allow-remote-text"),
                                     allowRemoteImages: arguments.contains("--allow-remote-images"))
        if let raw = argument("--inspect=", in: arguments), let count = Int(raw) {
            config.maxInspect = max(1, min(12, count))
        }
        let wantsJSON = arguments.contains("--json")
        let dryRun = arguments.contains("--dry-run")

        guard let library = try? PhotoLibrary() else {
            fail("失败：无法打开索引（\(Storage.databaseURL.path)）")
        }
        let assets = library.assets()
        let people = LibrarySearch.peopleIndex(people: library.people(),
                                               assetIDs: library.personAssetIDs())

        if dryRun {
            runAskDryRun(question: question, assets: assets, people: people, json: wantsJSON)
            return
        }

        let textReady = await LLMClient.probe(text)
        let visionReady = await LLMClient.probe(vision)
        print("文本模型：\(describe(text))  \(textReady ? "可用" : "连不上")")
        print("视觉模型：\(describe(vision))  \(visionReady ? "可用" : "连不上")")
        guard textReady else {
            fail(failureHint(for: text))
        }
        if !visionReady {
            print("提示：视觉模型不可用，需要看图时会跳过识图，只用本地描述回答。")
        }

        let assistant = PhotoAssistant(assets: assets, peopleByAsset: people,
                                       imageLoader: { asset, maxPixel in
            await PhotoAssistant.jpegPreview(for: asset, maxPixel: maxPixel)
        })
        do {
            let answer = try await assistant.ask(question, config: config, onStage: { stage in
                reportStage(stage)
            })
            if wantsJSON {
                let payload: [String: Any] = [
                    "answer": answer.text,
                    "used": answer.usedAssetIDs,
                    "inspected": answer.inspectedAssetIDs,
                ]
                if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                          options: [.prettyPrinted, .sortedKeys]),
                   let text = String(data: data, encoding: .utf8) {
                    print(text)
                }
            } else {
                print(answer.text)
            }
        } catch {
            fail("失败：\(error.localizedDescription)")
        }
    }

    /// `--dry-run`：只跑本地检索，方便在没有模型时验证检索质量。
    private static func runAskDryRun(question: String, assets: [PhotoAsset],
                                     people: [Int64: [String]], json: Bool) {
        let started = Date()
        let candidates = LibrarySearch.search(query: question, assets: assets, peopleByAsset: people)
        let elapsed = Date().timeIntervalSince(started) * 1000

        if json {
            let items: [[String: Any]] = candidates.map { candidate in
                [
                    "label": candidate.label,
                    "date": candidate.date.map(Fmt.dayKey) ?? "",
                    "caption": candidate.caption ?? "",
                    "labels": candidate.labels,
                    "score": candidate.score,
                    "path": candidate.path,
                ]
            }
            let payload: [String: Any] = [
                "query": question,
                "total": assets.count,
                "elapsedMs": Int(elapsed.rounded()),
                "candidates": items,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload,
                                                      options: [.prettyPrinted, .sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                print(text)
            }
            return
        }

        print("本地检索：\(assets.count) 张里命中 \(candidates.count) 张，用时 \(String(format: "%.1f", elapsed)) 毫秒")
        guard !candidates.isEmpty else {
            print("没有命中任何描述。可以先用 photonest caption 生成画面描述，或换一种说法。")
            return
        }
        for candidate in candidates {
            let date = candidate.date.map(Fmt.dayKey) ?? "无日期"
            let description = candidate.caption
                ?? (candidate.labels.isEmpty ? "（无描述）" : "标签：" + candidate.labels.prefix(3).joined(separator: "、"))
            print("\(candidate.label)  \(date)  \(candidate.orientation)  得分\(candidate.score)  \(description)")
            print("     文件：\(candidate.path)")
        }
    }

    /// 探活结果的短描述：本机/云端 + 地址 + 模型名。
    private static func describe(_ settings: LLMSettings) -> String {
        let host = settings.endpoint.host ?? settings.endpoint.absoluteString
        let port = settings.endpoint.port.map { ":\($0)" } ?? ""
        let kind = settings.isLocal ? "本机" : "云端"
        return "\(kind) \(host)\(port) / \(settings.model)"
    }

    private static func failureHint(for settings: LLMSettings) -> String {
        if settings.isLocal {
            return "本机模型服务不可用。请安装 Ollama，运行 ollama serve，并执行 ollama pull \(settings.model)；"
                + "也可以用 --text-endpoint / --text-model 指向其他 OpenAI 兼容服务。"
        }
        return "云端模型服务不可用。请检查 endpoint 地址、模型名和 API Key（--key，或 PHOTONEST_TEXT_API_KEY / PHOTONEST_VISION_API_KEY）。"
    }

    /// 过程信息打到 stderr，stdout 只留最终答案，方便脚本管道使用。
    private static func reportStage(_ stage: String) {
        FileHandle.standardError.write(Data("[阶段] \(stage)\n".utf8))
    }

    /// `--key=值` 形式的参数。缺省返回 nil，交给调用方用默认值。
    private static func argument(_ prefix: String, in arguments: [String]) -> String? {
        arguments.first(where: { $0.hasPrefix(prefix) })?
            .split(separator: "=", maxSplits: 1).last.map(String.init)
    }

    private static func runScan(paths: [String]) async {
        guard !paths.isEmpty else {
            fail("用法：photonest scan <文件夹> [更多文件夹…]")
        }
        do {
            let library = try PhotoLibrary()
            var addedAny = false
            var hadInvalid = false
            for path in paths {
                let expanded = (path as NSString).expandingTildeInPath
                var isDirectory: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory)
                guard exists, isDirectory.boolValue else {
                    FileHandle.standardError.write(Data("跳过：路径不存在或不是文件夹：\(path)\n".utf8))
                    hadInvalid = true
                    continue
                }
                guard let root = library.addRoot(URL(fileURLWithPath: expanded)) else {
                    FileHandle.standardError.write(Data("跳过：无法添加到索引：\(path)\n".utf8))
                    hadInvalid = true
                    continue
                }
                addedAny = true
                print("添加来源：\(root.path)")
            }
            guard addedAny else { fail("失败：没有可扫描的有效文件夹") }

            let scanner = library.makeScanner()
            let started = Date()
            reportPhotosAccess(library: library)
            await scanner.scan(roots: library.roots(), onProgress: { progress in
                let percent = progress.total > 0
                    ? String(format: "%5.1f%%", progress.fraction * 100)
                    : "    —"
                print("\r[\(progress.phase.rawValue)] \(percent)  \(progress.scanned)/\(progress.total)", terminator: "")
                fflush(stdout)
            }, shouldStop: { false })

            let elapsed = Date().timeIntervalSince(started)
            let assets = library.assets()
            let bytes = assets.reduce(Int64(0)) { $0 + $1.fileSize }
            print("")
            print("完成：\(assets.count) 张，\(Fmt.bytes(bytes))，用时 \(String(format: "%.1f", elapsed)) 秒")
            print("索引：\(Storage.databaseURL.path)")
            if hadInvalid { exit(1) }
        } catch {
            fail("失败：\(error.localizedDescription)")
        }
    }

    /// 命令行没有 app bundle，PhotoKit 无法申请授权；这里只负责把情况说清楚。
    private static func reportPhotosAccess(library: PhotoLibrary) {
        guard library.roots().contains(where: \.isPhotosLibrary) else { return }
        switch PhotosScanner.authorizationStatus() {
        case .authorized, .limited:
            print("照片图库：已授权，一起扫描")
        default:
            print("照片图库：命令行无法申请授权，本次跳过。请在 PhotoNest.app 里扫描。")
        }
    }

    private static func runList() {
        guard let library = try? PhotoLibrary() else {
            fail("失败：无法打开索引（\(Storage.databaseURL.path)）")
        }
        let assets = library.assets()
        print("共 \(assets.count) 张，\(Fmt.bytes(assets.reduce(0) { $0 + $1.fileSize }))")
        for asset in assets.prefix(20) {
            let date = Fmt.stamp(asset.displayDate)
            let albums = asset.albumNames.isEmpty ? "" : "  [\(asset.albumNames.joined(separator: "、"))]"
            print("  \(date)  \(asset.pixelText)  \(Fmt.bytes(asset.fileSize))  \(asset.fileName)\(albums)")
        }
    }

    private static func runRoots() {
        guard let library = try? PhotoLibrary() else {
            fail("失败：无法打开索引（\(Storage.databaseURL.path)）")
        }
        let roots = library.roots()
        guard !roots.isEmpty else { print("还没有添加任何文件夹"); return }
        for root in roots {
            let kind = root.isPhotosLibrary ? "照片图库" : "文件夹"
            print("\(root.id)\t[\(kind)]\t\(root.path)")
        }
    }

    private static func printUsage() {
        print("""
        PhotoNest 命令行

          photonest scan <文件夹>…   添加到库并扫描（只读）
          photonest ai [--kind=ocr|classify|aesthetics|faces|quality|featurePrint]
                                     识别文字、内容、美感、人脸、清晰度或相似特征（只写索引）
          photonest caption [--model=名称] [--endpoint=URL] [--limit=N]
                                     用本机视觉模型生成画面描述（需要本机跑着 Ollama）
          photonest ask "问题" [--text-model=] [--text-endpoint=]
                     [--vision-model=] [--vision-endpoint=] [--key=]
                     [--allow-remote-text] [--allow-remote-images]
                     [--inspect=6] [--dry-run] [--json]
                                     问照片库：先本地检索描述，再按需识图（只读）
          photonest list             列出索引里的照片
          photonest roots            列出已添加的来源
        """)
    }
}
