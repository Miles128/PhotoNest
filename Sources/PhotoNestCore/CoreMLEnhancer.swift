import Foundation
import CoreML
import CoreImage
import CoreVideo
import CoreGraphics

/// 外部 Core ML 通道：App 本身不打包、不下载任何模型。
/// 用户把编译好的 `.mlmodelc`（或 `.mlmodel` / `.mlpackage`）放进
/// `Application Support/PhotoNest/Models` 后自动接上，分两类：
/// - 图片进、图片出：当作增强模型，约定是「同一个构图、更干净的细节」；
/// - 图片进、字典出：当作分类模型，给「识别内容」补标签。
public final class CoreMLEnhancer: @unchecked Sendable {
    public static let shared = CoreMLEnhancer()

    public struct ModelInfo: Sendable {
        public let name: String
        public let url: URL
    }

    private struct Loaded {
        let info: ModelInfo
        let model: MLModel
        let inputName: String
        let outputName: String
        /// 模型固定输入尺寸；0 表示可以吃任意尺寸。
        let inputWidth: Int
        let inputHeight: Int
    }

    /// 用户自备的图像分类器：图片进、标签概率字典出。
    private struct LoadedClassifier {
        let info: ModelInfo
        let model: MLModel
        let inputName: String
        let outputName: String
        let inputWidth: Int
        let inputHeight: Int
    }

    /// 用户自备的人脸特征模型：图片进、一维特征向量出。
    private struct LoadedEmbedder {
        let info: ModelInfo
        let model: MLModel
        let inputName: String
        let outputName: String
        let inputWidth: Int
        let inputHeight: Int
    }

    private let lock = NSLock()
    private var scanned = false
    private var loaded: Loaded?
    private var classifierScanned = false
    private var classifier: LoadedClassifier?
    private var embedderScanned = false
    private var embedder: LoadedEmbedder?
    private let context = CIContext(options: [.cacheIntermediates: true])

    private init() {}

    public var modelsDirectory: URL { Storage.modelsDirectory }

    /// 当前可用的外部增强模型名；nil 表示目录里没有能用的模型。
    public func availableModelName() -> String? {
        loadIfNeeded()?.info.name
    }

    /// 当前可用的外部分类模型名；nil 表示目录里没有分类模型。
    public func availableClassifierName() -> String? {
        loadClassifierIfNeeded()?.info.name
    }

    /// 当前是否装上了人脸特征模型。装上后「人物」按模型算出的身份特征分组。
    public var hasFaceEmbedder: Bool { loadEmbedderIfNeeded() != nil }

    /// 当前可用的人脸特征模型名；nil 表示没放模型。
    public var faceEmbedderName: String? { loadEmbedderIfNeeded()?.info.name }

    /// 换过模型后重新扫描（下次渲染 / 识别生效）。
    public func reload() {
        lock.lock()
        scanned = false
        loaded = nil
        classifierScanned = false
        classifier = nil
        embedderScanned = false
        embedder = nil
        lock.unlock()
    }

    /// 对整幅画面做一次增强。任何一步失败都返回 nil，渲染管线原样继续，不影响其他调整。
    public func enhance(_ image: CIImage, extent: CGRect, strength: Double) -> CIImage? {
        guard strength > 0.005, extent.width >= 1, extent.height >= 1,
              let loaded = loadIfNeeded() else { return nil }

        // 大部分照片模型都是固定输入尺寸：等比缩放居中放进画布，四周补黑边，避免拉伸变形。
        let fixed = loaded.inputWidth > 0 && loaded.inputHeight > 0
        let width: Int
        let height: Int
        if fixed {
            width = loaded.inputWidth
            height = loaded.inputHeight
        } else {
            let maxSide = 1024.0
            let scale = min(1, maxSide / max(extent.width, extent.height))
            width = max(16, Int((extent.width * scale).rounded()))
            height = max(16, Int((extent.height * scale).rounded()))
        }

        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                  kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }

        let normalized = image.cropped(to: extent)
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let canvas = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        let scale = min(canvas.width / extent.width, canvas.height / extent.height)
        let content = CGRect(x: (canvas.width - extent.width * scale) / 2,
                             y: (canvas.height - extent.height * scale) / 2,
                             width: extent.width * scale,
                             height: extent.height * scale)
        let placed = normalized
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: content.minX, y: content.minY))
        let background = CIImage(color: .black).cropped(to: canvas)
        context.render(placed.composited(over: background), to: buffer,
                       bounds: canvas,
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB))

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [
            loaded.inputName: MLFeatureValue(pixelBuffer: buffer),
        ]),
              let prediction = try? loaded.model.prediction(from: provider),
              let outputBuffer = prediction.featureValue(for: loaded.outputName)?.imageBufferValue
        else { return nil }

        let enhanced = CIImage(cvPixelBuffer: outputBuffer)
        guard enhanced.extent.width > 1, enhanced.extent.height > 1 else { return nil }

        // 超分模型常放大 2x/4x：先按「输出 / 画布」比例裁出真正的内容区，再缩回原尺寸。
        // 注意 cropped(to:) 保留原坐标原点（非零），缩放前必须先把原点平移回 (0,0)，
        // 否则补边模型输出的画面会整体偏移并被裁掉一边。
        let ratioX = enhanced.extent.width / canvas.width
        let ratioY = enhanced.extent.height / canvas.height
        let contentInOutput = CGRect(x: content.minX * ratioX,
                                     y: content.minY * ratioY,
                                     width: content.width * ratioX,
                                     height: content.height * ratioY)
        let cropped = enhanced.cropped(to: contentInOutput)
        guard cropped.extent.width > 1, cropped.extent.height > 1 else { return nil }
        let normalizedOutput = cropped
            .transformed(by: CGAffineTransform(translationX: -cropped.extent.minX,
                                               y: -cropped.extent.minY))
        let fitted = normalizedOutput
            .transformed(by: CGAffineTransform(scaleX: extent.width / normalizedOutput.extent.width,
                                               y: extent.height / normalizedOutput.extent.height))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .cropped(to: extent)

        // 按强度混合：模型色彩和原图不一致时不会整幅跳变。
        return image.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: fitted,
            kCIInputTimeKey: min(max(strength, 0), 1),
        ]).cropped(to: extent)
    }

    /// 用外部分类模型给画面打标签。返回按置信度降序的 (标签, 置信度)；失败返回 nil。
    /// 分类模型通常按完整画面训练，所以这里做「等比铺满 + 居中裁切」，不补黑边。
    public func classify(_ image: CIImage, extent: CGRect,
                         limit: Int = 4) -> [(label: String, confidence: Double)]? {
        guard extent.width >= 8, extent.height >= 8,
              let loaded = loadClassifierIfNeeded() else { return nil }

        let fixed = loaded.inputWidth > 0 && loaded.inputHeight > 0
        let width: Int
        let height: Int
        if fixed {
            width = loaded.inputWidth
            height = loaded.inputHeight
        } else {
            let maxSide = 1024.0
            let scale = min(1, maxSide / max(extent.width, extent.height))
            width = max(16, Int((extent.width * scale).rounded()))
            height = max(16, Int((extent.height * scale).rounded()))
        }

        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                  kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }

        let canvas = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        let normalized = image.cropped(to: extent)
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let scale = max(canvas.width / extent.width, canvas.height / extent.height)
        var filled = normalized.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        filled = filled.transformed(by: CGAffineTransform(
            translationX: (canvas.width - filled.extent.width) / 2 - filled.extent.minX,
            y: (canvas.height - filled.extent.height) / 2 - filled.extent.minY))
        context.render(filled, to: buffer, bounds: canvas,
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB))

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [
            loaded.inputName: MLFeatureValue(pixelBuffer: buffer),
        ]),
              let prediction = try? loaded.model.prediction(from: provider),
              let value = prediction.featureValue(for: loaded.outputName)
        else { return nil }
        let dictionary = value.dictionaryValue

        var scores: [(label: String, confidence: Double)] = []
        for (key, number) in dictionary {
            guard let label = key as? String else { continue }
            scores.append((label, number.doubleValue))
        }
        return scores
            .filter { $0.confidence >= 0.25 }
            .sorted { $0.confidence > $1.confidence }
            .prefix(max(1, limit))
            .map { $0 }
    }

    /// 用外部人脸模型算身份特征。向量已做 L2 归一化，点积即余弦相似度；失败返回 nil。
    /// 输入是已经摆正的人脸裁片，模型通常自己带缩放预处理，这里只负责铺满并居中。
    /// 原图和镜像各跑一次取平均（ArcFace 常规做法）：侧脸、侧光时更像同一个人。
    public func faceEmbedding(_ image: CIImage, extent: CGRect) -> [Float]? {
        guard extent.width >= 8, extent.height >= 8,
              let loaded = loadEmbedderIfNeeded(),
              let original = embedOnce(loaded, image: image, extent: extent) else { return nil }

        let local = image.cropped(to: extent)
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let mirrored = local
            .transformed(by: CGAffineTransform(scaleX: -1, y: 1))
            .transformed(by: CGAffineTransform(translationX: extent.width, y: 0))
        guard mirrored.extent.width >= 8,
              let flipped = embedOnce(loaded, image: mirrored, extent: mirrored.extent),
              flipped.count == original.count else { return original }

        var vector = original
        var norm: Float = 0
        for index in vector.indices {
            vector[index] += flipped[index]
            norm += vector[index] * vector[index]
        }
        norm = sqrt(norm)
        guard norm > 0.0001 else { return original }
        return vector.map { $0 / norm }
    }

    /// 把裁片铺满模型输入尺寸后跑一次推理，输出已做 L2 归一化。
    private func embedOnce(_ loaded: LoadedEmbedder, image: CIImage, extent: CGRect) -> [Float]? {
        let width = loaded.inputWidth > 0 ? loaded.inputWidth : 112
        let height = loaded.inputHeight > 0 ? loaded.inputHeight : 112
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                  kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }

        let canvas = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        let normalized = image.cropped(to: extent)
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let scale = max(canvas.width / extent.width, canvas.height / extent.height)
        var filled = normalized.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        filled = filled.transformed(by: CGAffineTransform(
            translationX: (canvas.width - filled.extent.width) / 2 - filled.extent.minX,
            y: (canvas.height - filled.extent.height) / 2 - filled.extent.minY))
        context.render(filled, to: buffer, bounds: canvas,
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB))

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [
            loaded.inputName: MLFeatureValue(pixelBuffer: buffer),
        ]),
              let prediction = try? loaded.model.prediction(from: provider),
              let array = prediction.featureValue(for: loaded.outputName)?.multiArrayValue,
              array.count >= 64
        else { return nil }

        var vector = [Float](repeating: 0, count: array.count)
        var norm: Float = 0
        for index in 0..<array.count {
            let value = array[index].floatValue
            vector[index] = value
            norm += value * value
        }
        norm = sqrt(norm)
        guard norm > 0.0001 else { return nil }
        return vector.map { $0 / norm }
    }

    // MARK: - 模型发现

    private func loadIfNeeded() -> Loaded? {
        lock.lock()
        defer { lock.unlock() }
        if scanned { return loaded }
        scanned = true
        loaded = discover()
        return loaded
    }

    /// 校验并取出唯一的图片输入：
    /// - 只接受 32BGRA（管线写缓冲的格式），其它像素格式会在 prediction 时静默失败；
    /// - 不允许多余的必填输入（scale/tile 等），否则同样拿不到输出；
    /// - 只有 `sizeConstraint` 限定为固定尺寸时才按固定画布补边；
    ///   `.unspecified` 表示任意尺寸均可，绝不能把默认尺寸当成硬要求去缩放整张图。
    private static func imageInput(of description: MLModelDescription)
        -> (name: String, width: Int, height: Int)? {
        let inputs = description.inputDescriptionsByName
        guard let entry = inputs.first(where: { $0.value.type == .image }),
              let constraint = entry.value.imageConstraint
        else { return nil }
        if inputs.contains(where: { $0.key != entry.key && !$0.value.isOptional }) { return nil }
        if constraint.pixelFormatType != 0 && constraint.pixelFormatType != kCVPixelFormatType_32BGRA {
            return nil
        }
        let defaultWidth = Int(constraint.pixelsWide)
        let defaultHeight = Int(constraint.pixelsHigh)
        switch constraint.sizeConstraint.type {
        case .enumerated:
            let sizes = constraint.sizeConstraint.enumeratedImageSizes
            if let exact = sizes.first(where: { Int($0.pixelsWide) == defaultWidth && Int($0.pixelsHigh) == defaultHeight }) {
                return (entry.key, Int(exact.pixelsWide), Int(exact.pixelsHigh))
            }
            if let first = sizes.first {
                return (entry.key, Int(first.pixelsWide), Int(first.pixelsHigh))
            }
            return (entry.key, defaultWidth, defaultHeight)
        case .range:
            // 默认尺寸落在允许范围内，按默认尺寸送模型即可（不做任意放大缩放）。
            return (entry.key, defaultWidth, defaultHeight)
        default:
            // 任意尺寸：交给调用方按画面比例动态决定画布，不补边。
            return (entry.key, 0, 0)
        }
    }

    private func discover() -> Loaded? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: Storage.modelsDirectory,
                                                      includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles])
        else { return nil }

        let supported: Set<String> = ["mlmodelc", "mlmodel", "mlpackage"]
        let candidates = items
            .filter { supported.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        for url in candidates {
            guard let compiled = compiledURL(for: url) else { continue }
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .all
            guard let model = try? MLModel(contentsOf: compiled, configuration: configuration) else { continue }

            // 增强通道只接受「图片进、图片出」的模型；分类模型走 discoverClassifier()。
            let description = model.modelDescription
            guard let input = Self.imageInput(of: description),
                  let output = description.outputDescriptionsByName
                    .first(where: { $0.value.type == .image })?.key
            else { continue }

            return Loaded(info: ModelInfo(name: url.deletingPathExtension().lastPathComponent, url: url),
                          model: model, inputName: input.name, outputName: output,
                          inputWidth: input.width,
                          inputHeight: input.height)
        }
        return nil
    }

    private func loadClassifierIfNeeded() -> LoadedClassifier? {
        lock.lock()
        defer { lock.unlock() }
        if classifierScanned { return classifier }
        classifierScanned = true
        classifier = discoverClassifier()
        return classifier
    }

    /// 只认「图片进、标签概率字典出」的模型；同一个目录里可以同时放增强模型和分类模型。
    private func discoverClassifier() -> LoadedClassifier? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: Storage.modelsDirectory,
                                                      includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles])
        else { return nil }

        let supported: Set<String> = ["mlmodelc", "mlmodel", "mlpackage"]
        let candidates = items
            .filter { supported.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        for url in candidates {
            guard let compiled = compiledURL(for: url) else { continue }
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .all
            guard let model = try? MLModel(contentsOf: compiled, configuration: configuration) else { continue }

            let description = model.modelDescription
            guard let input = Self.imageInput(of: description),
                  let output = description.outputDescriptionsByName
                    .first(where: { $0.value.type == .dictionary })?.key
            else { continue }

            return LoadedClassifier(
                info: ModelInfo(name: url.deletingPathExtension().lastPathComponent, url: url),
                model: model, inputName: input.name, outputName: output,
                inputWidth: input.width,
                inputHeight: input.height)
        }
        return nil
    }

    private func loadEmbedderIfNeeded() -> LoadedEmbedder? {
        lock.lock()
        defer { lock.unlock() }
        if embedderScanned { return embedder }
        embedderScanned = true
        embedder = discoverEmbedder()
        return embedder
    }

    /// 只认「图片进、一维特征向量出」的模型。检测/分割模型同样输出多维数组，
    /// 所以用维度范围（64–2048）把它们挡掉：人脸特征通常是 128 / 256 / 512 / 1024 维。
    private func discoverEmbedder() -> LoadedEmbedder? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: Storage.modelsDirectory,
                                                      includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles])
        else { return nil }

        let supported: Set<String> = ["mlmodelc", "mlmodel", "mlpackage"]
        let candidates = items
            .filter { supported.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        for url in candidates {
            guard let compiled = compiledURL(for: url) else { continue }
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .all
            guard let model = try? MLModel(contentsOf: compiled, configuration: configuration) else { continue }

            let description = model.modelDescription
            guard let input = Self.imageInput(of: description),
                  let output = description.outputDescriptionsByName
                    .first(where: { Self.embeddingDimension(of: $0.value) != nil })?.key
            else { continue }

            return LoadedEmbedder(
                info: ModelInfo(name: url.deletingPathExtension().lastPathComponent, url: url),
                model: model, inputName: input.name, outputName: output,
                inputWidth: input.width,
                inputHeight: input.height)
        }
        return nil
    }

    /// 特征向量维度：只有一个维度有意义（[512] 或 [1,512]），更大的多维输出是检测结果。
    private static func embeddingDimension(of description: MLFeatureDescription) -> Int? {
        guard description.type == .multiArray,
              let shape = description.multiArrayConstraint?.shape else { return nil }
        guard shape.count <= 2 else { return nil }
        let dimension = shape.reduce(1) { $0 * $1.intValue }
        guard dimension >= 64, dimension <= 2048 else { return nil }
        return dimension
    }

    /// `.mlmodelc` 直接用；`.mlmodel` / `.mlpackage` 运行时编译并缓存到 `.compiled`。
    /// 缓存按源模型的最新修改时间判断是否失效：替换同名模型文件后必须重新编译。
    private func compiledURL(for url: URL) -> URL? {
        if url.pathExtension.lowercased() == "mlmodelc" { return url }
        let target = Storage.compiledModelsDirectory
            .appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".mlmodelc")
        let fm = FileManager.default
        let sourceDate = Self.latestModificationDate(of: url)
        if fm.fileExists(atPath: target.path) {
            let targetDate = (try? target.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            if let sourceDate, let targetDate, targetDate >= sourceDate {
                return target
            }
            if sourceDate == nil {
                return target
            }
            try? fm.removeItem(at: target)
        }
        guard let compiled = try? MLModel.compileModel(at: url) else { return nil }
        try? fm.removeItem(at: target)
        guard (try? fm.copyItem(at: compiled, to: target)) != nil,
              fm.fileExists(atPath: target.path) else { return nil }
        return target
    }

    /// 文件/包内最新的修改时间：`.mlpackage` 的改动可能发生在子文件上。
    private static func latestModificationDate(of url: URL) -> Date? {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        guard let rootValues = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
        var latest = rootValues.contentModificationDate
        if rootValues.isDirectory == true,
           let enumerator = FileManager.default.enumerator(at: url,
                                                           includingPropertiesForKeys: keys,
                                                           options: [],
                                                           errorHandler: { _, _ in false }) {
            for case let child as URL in enumerator {
                if let date = (try? child.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate, date > (latest ?? .distantPast) {
                    latest = date
                }
            }
        }
        return latest
    }
}
