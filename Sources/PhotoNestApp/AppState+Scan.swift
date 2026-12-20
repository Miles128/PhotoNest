import AppKit
import PhotoNestCore

extension AppState {
    func addFolder() {
        guard let library else { return }
        // 扫描/AI 进行中不要改来源：当前任务拿着旧 roots 快照，新来源会被漏扫或写回无主记录。
        guard !isScanning, !isAnalyzing, !isAnalyzingEdits else {
            errorMessage = "当前正在扫描或分析照片，请等任务结束后再添加来源。"
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = "选择要管理的照片文件夹。只读扫描，不会移动或删除任何文件。"
        panel.prompt = "添加"
        guard panel.runModal() == .OK else { return }
        var rejected = false
        for url in panel.urls where library.addRoot(url) == nil {
            rejected = true
        }
        if rejected {
            errorMessage = "有文件夹与已有来源重叠（相同、上级或下级目录），未重复添加。请先移除旧来源，再添加新的文件夹。"
        }
        reload()
        startScan()
    }

    func removeRoot(_ root: LibraryRoot) {
        guard let library else { return }
        // 任务进行中移除来源会被后台扫描的旧 rootID 重新写回，必须先等待任务结束。
        guard !isScanning, !isAnalyzing, !isAnalyzingEdits else {
            errorMessage = "当前正在扫描或分析照片，请等任务结束后再移除来源。"
            return
        }
        guard library.removeRoot(root) else {
            Self.log.error("移除照片来源失败: \(root.path, privacy: .public)")
            errorMessage = "移除照片来源失败，请稍后重试。"
            return
        }
        reload()
    }

    /// 启动时补一次授权申请：已经接入过照片图库、但系统授权是「未询问」（比如在设置里被移除）时，
    /// 打开 App 直接弹系统授权框，不用用户再去找菜单。
    /// `swift run` 没有 app bundle，PhotoKit 申请授权会让进程被系统终止，所以跳过。
    func requestPhotosAccessOnLaunch() async {
        guard let library,
              Bundle.main.bundleIdentifier != nil,
              Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryUsageDescription") != nil,
              library.roots().contains(where: \.isPhotosLibrary),
              PhotosScanner.authorizationStatus() == .notDetermined else { return }
        _ = await PhotosScanner.requestAuthorization()
        reload()
    }

    /// 接入系统照片图库：先申请授权，再登记来源并扫描。
    func addPhotosLibrary() async {
        guard let library else { return }
        guard !isScanning, !isAnalyzing, !isAnalyzingEdits else {
            errorMessage = "当前正在扫描或分析照片，请等任务结束后再导入照片图库。"
            return
        }
        // `swift run` 没有 app bundle，PhotoKit 无法申请授权，直接调用会让进程被系统终止。
        guard Bundle.main.bundleIdentifier != nil,
              Bundle.main.object(forInfoDictionaryKey: "NSPhotoLibraryUsageDescription") != nil else {
            errorMessage = "通过 `swift run` 启动时系统不会授予照片图库权限。请用 Scripts/build-app.sh 打包后，从 PhotoNest.app 里导入。"
            return
        }

        var access = PhotosScanner.authorizationStatus()
        if access == .notDetermined {
            access = await PhotosScanner.requestAuthorization()
        }
        switch access {
        case .authorized, .limited:
            library.addPhotosRoot()
            reload()
            startScan()
        case .denied:
            errorMessage = "没有照片图库的访问权限。请到「系统设置 › 隐私与安全性 › 照片」里允许 PhotoNest 访问。"
        case .restricted:
            errorMessage = "系统限制了照片图库的访问，无法导入。"
        case .notDetermined:
            errorMessage = "没有获得照片图库的访问权限。"
        }
    }

    func startScan() {
        guard let library, !isScanning, !isAnalyzing else { return }
        let roots = library.roots()
        guard !roots.isEmpty else { return }

        isScanning = true
        progress = ScanProgress(phase: .enumerating)
        let stop = AIStopSignal()
        scanStop = stop
        scanTask = Task.detached(priority: .utility) {
            let scanner = library.makeScanner()
            await scanner.scan(roots: roots, onProgress: { update in
                Task { @MainActor in
                    guard self.scanStop === stop else { return }
                    self.progress = update
                }
            }, shouldStop: { stop.isStopped })

            await MainActor.run {
                guard self.scanStop === stop else { return }
                self.isScanning = false
                self.progress = nil
                self.scanTask = nil
                self.scanStop = nil
                self.reload()
            }
        }
    }

    /// 请求停止当前扫描：当前批处理完后退出，已写入的索引保留。
    func stopScan() {
        scanStop?.requestStop()
    }

    /// 后台识别照片里的文字。只处理还没有结果的照片，重复点不会重算。
    func startOCR() {
        startAI(.ocr)
    }

    /// 后台识别照片内容，识别结果会同时写成标签。
    func startClassify() {
        startAI(.classify)
    }

    /// 后台评估照片美感，结果用于「按美感」排序。
    func startAesthetics() {
        startAI(.aesthetics)
    }

    /// 后台识别人脸，结果用于检查器展示和「人脸数」规则条件。
    func startFaces() {
        startAI(.faces)
    }

    /// 后台评估画面清晰度，结果用于「疑似废片」里的模糊与纯色判据。
    func startQuality() {
        startAI(.quality)
    }

    /// 后台提取整图特征，建好之后「查找相似」才能在全库范围里搜。
    func startFeatureIndex() {
        startAI(.featurePrint)
    }

    /// 基础分析的固定顺序：先文字与内容（清理与截图依赖），再美感、人脸、清晰度与相似特征。
    static let basicAnalysisOrder: [AIKind] = [.ocr, .classify, .aesthetics, .faces, .quality, .featurePrint]

    /// 还没做完的基础分析总张数（不含画面描述）。
    var basicPendingTotal: Int {
        ocrPendingCount + classifyPendingCount + aestheticPendingCount
            + facePendingCount + qualityPendingCount + featurePendingCount
    }

    private func pendingCount(for kind: AIKind) -> Int {
        switch kind {
        case .ocr: return ocrPendingCount
        case .classify: return classifyPendingCount
        case .aesthetics: return aestheticPendingCount
        case .faces: return facePendingCount
        case .quality: return qualityPendingCount
        case .featurePrint: return featurePendingCount
        case .caption: return captionPendingCount
        }
    }

    /// 一键补齐所有待处理的基础分析：按固定顺序一项项跑，进度条显示合并进度。
    /// 人脸识别完成后顺手整理一次人物；任何已有结果都不重算。
    func startBasicAnalysis() {
        guard let library, !isAnalyzing, !isScanning else { return }
        let kinds = Self.basicAnalysisOrder.filter { pendingCount(for: $0) > 0 }
        guard !kinds.isEmpty else { return }
        let total = kinds.reduce(0) { $0 + pendingCount(for: $1) }
        guard total > 0 else { return }

        let stop = AIStopSignal()
        isAnalyzing = true
        aiProgress = AIProgress(kind: kinds[0], scanned: 0, total: total)
        aiStop = stop
        aiTask = Task.detached(priority: .utility) {
            let engine = library.makeAIEngine()
            var processed = 0
            var failed = 0
            for kind in kinds {
                if stop.isStopped { break }
                let offset = processed
                let progress = await engine.run(kind: kind, onProgress: { update in
                    Task { @MainActor in
                        guard self.aiStop === stop else { return }
                        self.aiProgress = AIProgress(kind: kind,
                                                     scanned: offset + update.scanned,
                                                     total: total,
                                                     failed: failed + update.failed)
                    }
                }, shouldStop: { stop.isStopped })
                processed += progress.scanned
                failed += progress.failed
                if kind == .faces, progress.scanned > progress.failed {
                    for _ in 0..<2 {
                        let clusters = PersonClusterer.clusters(from: library.faces())
                        if library.applyPersonClusters(clusters) { break }
                    }
                }
            }

            await MainActor.run {
                guard self.aiStop === stop else { return }
                self.isAnalyzing = false
                self.aiProgress = nil
                self.aiStop = nil
                self.aiTask = nil
                self.reload()
            }
        }
    }

    /// 用本机视觉模型给照片写一句描述。
    /// 模型服务不在时只提示原因，不进分析状态：否则进度条会闪一下再消失，看起来像出错。
    func startCaptionGeneration() {
        guard let library, !isAnalyzing, !isScanning, captionPendingCount > 0 else { return }
        let pending = captionPendingCount
        let settings = CaptionSettings.default
        let stop = AIStopSignal()
        // 探测模型的数秒也立即进入分析态并绑定本次 stop：连点不会产生两个任务，
        // 停止按钮也不会因为旧任务覆盖 aiStop 而失效。
        isAnalyzing = true
        aiProgress = AIProgress(kind: .caption, scanned: 0, total: pending)
        aiStop = stop
        aiTask = Task.detached(priority: .utility) {
            guard await CaptionEngine.probe(settings: settings) else {
                await MainActor.run {
                    guard self.aiStop === stop else { return }
                    self.isAnalyzing = false
                    self.aiProgress = nil
                    self.aiStop = nil
                    self.aiTask = nil
                    self.errorMessage = CaptionError.serviceUnavailable(endpoint: settings.endpoint,
                                                                       model: settings.model)
                        .localizedDescription
                }
                return
            }
            guard !stop.isStopped else {
                await MainActor.run {
                    guard self.aiStop === stop else { return }
                    self.isAnalyzing = false
                    self.aiProgress = nil
                    self.aiStop = nil
                    self.aiTask = nil
                }
                return
            }

            let engine = CaptionEngine(db: library.db)
            guard CaptionSettings.isLocalEndpoint(settings.endpoint) else {
                await MainActor.run {
                    guard self.aiStop === stop else { return }
                    self.isAnalyzing = false
                    self.aiProgress = nil
                    self.aiStop = nil
                    self.aiTask = nil
                    self.errorMessage = CaptionError.remoteEndpointNotAllowed(endpoint: settings.endpoint).localizedDescription
                }
                return
            }
            let result = await engine.run(settings: settings, onProgress: { update in
                Task { @MainActor in
                    guard self.aiStop === stop else { return }
                    self.aiProgress = update
                }
            }, shouldStop: { stop.isStopped })

            await MainActor.run {
                guard self.aiStop === stop else { return }
                self.isAnalyzing = false
                self.aiProgress = nil
                self.aiStop = nil
                self.aiTask = nil
                self.reload()
                // 一张都没成，多半是模型名不对或服务中途退出，把原因直接给用户。
                if result.scanned > 0, result.failed == result.scanned, let message = engine.lastError {
                    self.errorMessage = message
                }
            }
        }
    }

    private func startAI(_ kind: AIKind) {
        guard let library, !isAnalyzing, !isScanning else { return }
        let pending = pendingCount(for: kind)
        guard pending > 0 else { return }

        isAnalyzing = true
        aiProgress = AIProgress(kind: kind, scanned: 0, total: pending)
        let stop = AIStopSignal()
        aiStop = stop
        aiTask = Task.detached(priority: .utility) {
            let engine = library.makeAIEngine()
            _ = await engine.run(kind: kind, onProgress: { update in
                Task { @MainActor in
                    guard self.aiStop === stop else { return }
                    self.aiProgress = update
                }
            }, shouldStop: { stop.isStopped })

            await MainActor.run {
                guard self.aiStop === stop else { return }
                self.isAnalyzing = false
                self.aiProgress = nil
                self.aiStop = nil
                self.aiTask = nil
                self.reload()
                // 人脸识别刚把特征写进索引，顺手整理一次人物，用户不用再点一次。
                if kind == .faces {
                    self.clusterPeople()
                }
            }
        }
    }

    /// 请求停止当前分析，已写入的结果保留。
    func stopAI() {
        aiStop?.requestStop()
    }
}
