import Foundation
import Vision
import ImageIO
import CoreGraphics
import CoreImage

/// 协作式停止信号：界面点「停止」后，引擎在下一批结束时退出，已写入的结果保留。
public final class AIStopSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    public init() {}

    public func requestStop() {
        lock.lock(); stopped = true; lock.unlock()
    }

    public var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }
}

/// 后台 AI 分析引擎：读取缩略图 → 跑系统 Vision 请求 → 把结果写回索引。
/// 原图只读，结果只进 SQLite，可中断、可重算。
public final class AIEngine: @unchecked Sendable {
    private let db: PhotoDatabase

    public init(db: PhotoDatabase) {
        self.db = db
    }

    /// 处理所有还没有结果（或结果版本过旧）的照片。
    @discardableResult
    public func run(kind: AIKind,
                    concurrency: Int = 4,
                    onProgress: (AIProgress) -> Void,
                    shouldStop: () -> Bool) async -> AIProgress {
        let pending = db.assetsNeedingAI(kind: kind)
        var progress = AIProgress(kind: kind, scanned: 0, total: pending.count)
        onProgress(progress)
        guard !pending.isEmpty else { return progress }

        var processed = 0
        var failed = 0
        let width = max(1, min(concurrency, 8))

        while processed < pending.count {
            if shouldStop() { break }
            let end = min(processed + width, pending.count)
            let slice = Array(pending[processed..<end])

            let results = await withTaskGroup(of: AIResult?.self) { group -> [AIResult] in
                for item in slice {
                    group.addTask {
                        // OCR 用小字更稳的大图；人脸要看清小脸；其余看整体画面，缩略图就够。
                        let maxPixel: Int
                        switch kind {
                        case .ocr: maxPixel = 2048
                        case .faces: maxPixel = 1600
                        case .featurePrint: maxPixel = 1024
                        default: maxPixel = 768
                        }
                        // 照片图库的索引里只有 512px 缩略图：人脸看不清小脸、OCR 看不清小字，
                        // 这两类按需再取一次本机大图；取不到再退回缩略图。
                        let image: CGImage?
                        if (kind == .faces || kind == .ocr), item.isFromPhotos, let photoID = item.photoID {
                            image = await PhotosScanner.localPreview(identifier: photoID, maxPixel: maxPixel)
                                ?? Self.loadImage(for: item, maxPixel: maxPixel)
                        } else {
                            image = Self.loadImage(for: item, maxPixel: maxPixel)
                        }
                        guard let image else { return nil }
                        var payload: String?
                        var facePrints: [FacePrint] = []
                        var featureVector: [Float] = []
                        switch kind {
                        case .ocr:
                            payload = Self.recognizeText(in: image)
                        case .classify:
                            payload = Self.recognizeContent(in: image)
                        case .aesthetics:
                            payload = Self.scoreAesthetics(in: image)
                        case .faces:
                            guard let analysis = Self.analyzeFaces(assetID: item.id, in: image) else { return nil }
                            payload = analysis.count
                            facePrints = analysis.faces
                        case .quality:
                            payload = Self.measureQuality(image)?.payload
                        case .featurePrint:
                            guard let vector = Self.imageFeatureVector(image) else { return nil }
                            payload = String(vector.count)
                            featureVector = vector
                        case .caption:
                            // 描述由 CaptionEngine 走本机模型服务生成，不经过 Vision 通道。
                            return nil
                        }
                        guard let payload else { return nil }
                        return AIResult(assetID: item.id, kind: kind,
                                        payload: payload, faces: facePrints,
                                        featureVector: featureVector)
                    }
                }
                var collected: [AIResult] = []
                for await result in group {
                    if let result { collected.append(result) }
                }
                return collected
            }

            db.saveAIResults(results)
            processed = end
            failed += slice.count - results.count
            progress.scanned = processed
            progress.failed = failed
            onProgress(progress)
        }

        return progress
    }

    // MARK: - 图片与识别

    /// 文件来源尽量读大一点的图，OCR 对小字更稳；照片图库没有原图路径，退回已缓存的缩略图。
    /// 描述引擎按 768px 取同一张图，所以这里只放开可见性，行为不变。
    static func loadImage(for item: AIPendingAsset, maxPixel: Int = 2048) -> CGImage? {
        if !item.isFromPhotos, FileManager.default.fileExists(atPath: item.path) {
            let url = URL(fileURLWithPath: item.path)
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                    kCGImageSourceShouldCacheImmediately: true,
                ]
                if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    return image
                }
            }
        }

        let thumbURL = Storage.thumbnailURL(for: item.thumbKey)
        guard let source = CGImageSourceCreateWithURL(thumbURL as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// 返回 nil 表示识别失败（下次重算）；空串表示图里确实没有文字（写入后不再重算）。
    private static func recognizeText(in image: CGImage) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "en-US"]

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        let lines = (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        // 限制长度，避免超大截图把索引撑大。
        return String(lines.joined(separator: "\n").prefix(20000))
    }

    /// 图像内容识别：先取外部分类模型的前几个标签，再用系统标签补足，换行分隔。
    /// 外部模型是用户主动放进 Models 目录的，标签更贴近他的用途，所以排在前面。
    /// 返回 nil 表示识别失败（下次重算）；空串表示画面里没有可用的标签（写入后不再重算）。
    private static func recognizeContent(in image: CGImage) -> String? {
        let request = VNClassifyImageRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        var seen = Set<String>()
        var names: [String] = []

        let extent = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        if let custom = CoreMLEnhancer.shared.classify(CIImage(cgImage: image), extent: extent, limit: 4) {
            for label in custom where label.confidence >= 0.3 {
                let name = VisionLabelCatalog.chineseName(for: label.label) ?? label.label
                guard seen.insert(name).inserted else { continue }
                names.append(name)
                if names.count == 3 { break }
            }
        }

        let observations = (request.results ?? []).sorted { $0.confidence > $1.confidence }
        for observation in observations {
            guard observation.confidence >= 0.4 else { break }
            guard let name = VisionLabelCatalog.chineseName(for: observation.identifier),
                  seen.insert(name).inserted else { continue }
            names.append(name)
            if names.count == 6 { break }
        }
        return names.joined(separator: "\n")
    }

    /// 系统美学分（0–1），数值以点号十进制写入索引。
    /// 返回 nil 表示识别失败（下次重算）；空串表示系统给不出分数（写入后不再重算）。
    private static func scoreAesthetics(in image: CGImage) -> String? {
        // 美学评估是 macOS 15 起才有的系统能力；旧系统上当作「无评分」，不影响其他识别。
        guard #available(macOS 15.0, *) else { return "" }
        let request = VNCalculateImageAestheticsScoresRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let observation = request.results?.first else { return "" }
        return String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"),
                      observation.overallScore)
    }

    /// 人脸分析：数出人脸，并给每张脸算一个本地特征向量，供人物聚类使用。
    /// 特征向量只写本机索引，不带出设备；小头像缓存用于人物面板展示。
    /// 返回 nil 表示识别失败（下次重算）；faces 为空表示画面里没有可用的人脸。
    private struct FaceAnalysis {
        let count: String
        let faces: [FacePrint]
    }

    private static func analyzeFaces(assetID: Int64, in image: CGImage) -> FaceAnalysis? {
        let request = VNDetectFaceCaptureQualityRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        let allFaces = request.results.flatMap { $0 } ?? []
        let significant = allFaces
            .filter { $0.boundingBox.width * $0.boundingBox.height >= 0.008 }
            .sorted {
                $0.boundingBox.width * $0.boundingBox.height
                    > $1.boundingBox.width * $1.boundingBox.height
            }

        var prints: [FacePrint] = []
        for face in significant.prefix(12) {
            let quality = face.faceCaptureQuality.map { min(1, max(0, Double($0))) }
            // 明显拍糊或严重侧脸的脸聚起来只会制造噪音，但阈值放低一点，避免人物面板大片空白。
            if let quality, quality < 0.12 { continue }
            guard let crop = faceCrop(from: image, box: face.boundingBox) else { continue }
            // 先按双眼把脸摆正、裁到只剩五官再提特征：同一个人换角度也认得出，
            // 同时把背景和衣服裁掉，避免「同一个场景」被当成「同一个人」。
            let portrait = alignedFace(from: crop) ?? crop
            // 有本机人脸模型就用它算身份特征；没有才退回系统整图特征（只能按画面相似凑）。
            let extent = CGRect(x: 0, y: 0, width: portrait.width, height: portrait.height)
            let embedding = CoreMLEnhancer.shared.faceEmbedding(CIImage(cgImage: portrait), extent: extent)
            let vector: [Float]
            let descriptor: FaceDescriptor
            if let embedding {
                vector = embedding
                descriptor = .face
            } else if let scene = imageFeatureVector(portrait) {
                vector = scene
                descriptor = .scene
            } else {
                continue
            }
            let key = Storage.hashKey(String(
                format: "face|%lld|%.4f|%.4f|%.4f|%.4f",
                locale: Locale(identifier: "en_US_POSIX"),
                assetID,
                face.boundingBox.origin.x, face.boundingBox.origin.y,
                face.boundingBox.width, face.boundingBox.height))
            saveFaceThumbnail(portrait, key: key)
            prints.append(FacePrint(box: face.boundingBox,
                                    quality: quality ?? 0.5,
                                    vector: vector,
                                    faceKey: key,
                                    descriptor: descriptor))
        }
        return FaceAnalysis(count: String(allFaces.count), faces: prints)
    }

    /// 从原图裁出人脸附近的方形区域，统一缩到 256×256，供后续对齐与提特征。
    /// 余量只留一点：余量越大，背景和衣服占比越高，越容易把场景相似当成同一个人。
    /// Vision 的人脸框原点在左下，CGImage 的裁切原点在左上，这里做一次 y 翻转。
    static func faceCrop(from image: CGImage, box: CGRect) -> CGImage? {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let pixelWidth = box.width * width
        let pixelHeight = box.height * height
        guard pixelWidth >= 8, pixelHeight >= 8 else { return nil }

        // 余量留够：五点对齐要旋转，余量太小的话转过来的角会露黑边；余量也不会进特征。
        let side = max(pixelWidth, pixelHeight) * 1.7
        let centerX = box.midX * width
        let centerY = (1 - box.midY) * height
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var rect = CGRect(x: centerX - side / 2, y: centerY - side / 2,
                          width: side, height: side)
        rect = rect.intersection(bounds).integral.intersection(bounds)
        guard rect.width >= 8, rect.height >= 8,
              let cropped = image.cropping(to: rect) else { return nil }
        return squareResize(cropped, side: 256)
    }

    /// 标准 ArcFace 112×112 五点模板（左上原点），y 换算成 CG 的左下原点。
    private static let faceTemplate: [CGPoint] = [
        CGPoint(x: 38.2946, y: 112 - 51.6963),
        CGPoint(x: 73.5318, y: 112 - 51.5014),
        CGPoint(x: 56.0252, y: 112 - 71.7366),
        CGPoint(x: 41.5493, y: 112 - 92.3655),
        CGPoint(x: 70.7299, y: 112 - 92.2041),
    ]
    /// 对齐后输出 224（模板 ×2）：头像够清晰，模型再按自己的输入尺寸缩到 112。
    private static let alignedSide = 224

    /// 五点（双眼、鼻尖、嘴角）仿射对齐到 ArcFace 标准模板。人脸模型对姿态很敏感，
    /// 眼睛只决定旋转和缩放，鼻尖和嘴角才管得住侧脸；缺关键点时退回双眼两点。
    /// 这样同一张脸不同角度、不同距离拍出来的裁片几乎重合，特征才可比。
    /// 一张脸都没有关键点时返回 nil，调用方退回未对齐的裁片。
    static func alignedFace(from crop: CGImage) -> CGImage? {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: crop, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observation = (request.results ?? [])
                .max(by: {
                    $0.boundingBox.width * $0.boundingBox.height
                        < $1.boundingBox.width * $1.boundingBox.height
                }),
              let landmarks = observation.landmarks
        else { return nil }

        let box = observation.boundingBox
        let size = CGSize(width: crop.width, height: crop.height)
        // 关键点是脸框内的归一化坐标，换成裁片像素坐标（原点仍在左下）。
        func imagePoint(_ point: CGPoint) -> CGPoint {
            CGPoint(x: (box.minX + point.x * box.width) * size.width,
                    y: (box.minY + point.y * box.height) * size.height)
        }
        func centroid(_ region: VNFaceLandmarkRegion2D?) -> CGPoint? {
            guard let points = region?.normalizedPoints, !points.isEmpty else { return nil }
            var x: CGFloat = 0
            var y: CGFloat = 0
            for point in points {
                x += point.x
                y += point.y
            }
            return imagePoint(CGPoint(x: x / CGFloat(points.count), y: y / CGFloat(points.count)))
        }

        var source: [CGPoint] = []
        if let leftEye = centroid(landmarks.leftEye),
           let rightEye = centroid(landmarks.rightEye),
           let nose = centroid(landmarks.nose),
           let lips = landmarks.outerLips?.normalizedPoints, lips.count >= 2 {
            // Vision 的左右眼是「人的左右」，画面里顺序会反，统一按 x 排再对模板。
            let eyes = leftEye.x <= rightEye.x ? [leftEye, rightEye] : [rightEye, leftEye]
            let lipPoints = lips.map(imagePoint)
            if let leftMouth = lipPoints.min(by: { $0.x < $1.x }),
               let rightMouth = lipPoints.max(by: { $0.x < $1.x }) {
                source = [eyes[0], eyes[1], nose, leftMouth, rightMouth]
            }
        }
        if source.isEmpty,
           let leftEye = centroid(landmarks.leftEye),
           let rightEye = centroid(landmarks.rightEye) {
            source = leftEye.x <= rightEye.x ? [leftEye, rightEye] : [rightEye, leftEye]
        }
        guard source.count >= 2,
              hypot(source[1].x - source[0].x, source[1].y - source[0].y) >= 10 else { return nil }

        let sideScale = CGFloat(alignedSide) / 112
        let target = faceTemplate.prefix(source.count).map {
            CGPoint(x: $0.x * sideScale, y: $0.y * sideScale)
        }
        guard let transform = similarity(from: source, to: Array(target)) else { return nil }

        guard let context = CGContext(data: nil, width: alignedSide, height: alignedSide,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: alignedSide, height: alignedSide))
        context.concatenate(transform)
        context.draw(crop, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return context.makeImage()
    }

    /// 最小二乘相似变换（旋转 + 等比缩放 + 平移），把 source 对齐到 target。
    private static func similarity(from source: [CGPoint], to target: [CGPoint]) -> CGAffineTransform? {
        guard source.count == target.count, source.count >= 2 else { return nil }
        var sx: CGFloat = 0, sy: CGFloat = 0, tx: CGFloat = 0, ty: CGFloat = 0
        for index in source.indices {
            sx += source[index].x
            sy += source[index].y
            tx += target[index].x
            ty += target[index].y
        }
        let count = CGFloat(source.count)
        sx /= count
        sy /= count
        tx /= count
        ty /= count

        var a: CGFloat = 0, b: CGFloat = 0, variance: CGFloat = 0
        for index in source.indices {
            let x = source[index].x - sx
            let y = source[index].y - sy
            let u = target[index].x - tx
            let v = target[index].y - ty
            a += x * u + y * v
            b += x * v - y * u
            variance += x * x + y * y
        }
        guard variance > 1 else { return nil }
        let scale = sqrt(a * a + b * b) / variance
        let rotation = atan2(b, a)
        let cosR = cos(rotation)
        let sinR = sin(rotation)
        let mappedX = scale * (cosR * sx - sinR * sy)
        let mappedY = scale * (sinR * sx + cosR * sy)
        return CGAffineTransform(a: scale * cosR, b: scale * sinR,
                                 c: -scale * sinR, d: scale * cosR,
                                 tx: tx - mappedX, ty: ty - mappedY)
    }

    /// 等比铺满方形画布，居中裁切；不同尺寸的人脸裁片最终都是同一规格。
    private static func squareResize(_ image: CGImage, side: Int) -> CGImage? {
        guard let context = CGContext(data: nil, width: side, height: side,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let scale = max(CGFloat(side) / CGFloat(image.width),
                        CGFloat(side) / CGFloat(image.height))
        let drawWidth = CGFloat(image.width) * scale
        let drawHeight = CGFloat(image.height) * scale
        context.draw(image, in: CGRect(x: (CGFloat(side) - drawWidth) / 2,
                                       y: (CGFloat(side) - drawHeight) / 2,
                                       width: drawWidth, height: drawHeight))
        return context.makeImage()
    }

    /// 系统图像特征向量（与「以图搜图」同一套模型），不依赖任何外部模型。
    private static func imageFeatureVector(_ image: CGImage) -> [Float]? {
        let request = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observation = request.results?.first,
              !observation.data.isEmpty else { return nil }
        let count = observation.data.count / MemoryLayout<Float>.size
        guard count >= 8 else { return nil }
        var vector = [Float](repeating: 0, count: count)
        _ = vector.withUnsafeMutableBytes { raw in
            observation.data.copyBytes(to: raw, count: count * MemoryLayout<Float>.size)
        }
        return vector
    }

    /// 单张照片的整图特征，供「查找相似」在索引里还没有这张时补算一次。
    public func featureVector(for asset: PhotoAsset) -> [Float]? {
        let item = AIPendingAsset(id: asset.id, path: asset.path,
                                  thumbKey: asset.thumbKey, isFromPhotos: asset.isFromPhotos)
        guard let image = Self.loadImage(for: item, maxPixel: 1024) else { return nil }
        return Self.imageFeatureVector(image)
    }

    private static func saveFaceThumbnail(_ image: CGImage, key: String) {
        let url = Storage.faceURL(for: key)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image,
                                   [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        CGImageDestinationFinalize(destination)
    }

    /// 画面质量：缩到长边 256 的灰度图，算平均梯度（清晰度）与强边缘占比。
    /// 两个值都不依赖系统模型，模糊图和纯色图能直接看出来。
    /// 连拍选优也按需调用同一份度量，避免两套阈值。
    /// 返回 nil 表示解码失败。
    static func measureQuality(_ image: CGImage) -> ImageQuality? {
        let target = 256
        let width = image.width
        let height = image.height
        guard width > 1, height > 1 else { return nil }
        let scale = min(1.0, Double(target) / Double(max(width, height)))
        let w = max(2, Int((Double(width) * scale).rounded()))
        let h = max(2, Int((Double(height) * scale).rounded()))

        var pixels = [UInt8](repeating: 0, count: w * h)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress,
                  let context = CGContext(data: base, width: w, height: h,
                                          bitsPerComponent: 8, bytesPerRow: w,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }

        var gradientSum = 0.0
        var edgeCount = 0
        var samples = 0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let index = y * w + x
                let dx = abs(Int(pixels[index + 1]) - Int(pixels[index - 1]))
                let dy = abs(Int(pixels[index + w]) - Int(pixels[index - w]))
                let gradient = Double(dx + dy) / 255.0
                gradientSum += gradient
                if gradient > 0.12 { edgeCount += 1 }
                samples += 1
            }
        }
        guard samples > 0 else { return nil }
        return ImageQuality(sharpness: gradientSum / Double(samples),
                            edgeDensity: Double(edgeCount) / Double(samples))
    }
}

/// Vision 分类结果（英文标识）到中文标签的映射。
/// 只收录常见画面词：未收录的标签直接丢弃，避免标签表被生僻词淹没；同义词合并成同一个标签。
enum VisionLabelCatalog {
    static func chineseName(for identifier: String) -> String? {
        map[identifier.lowercased()]
    }

    private static let map: [String: String] = [
        // 动物
        "animal": "动物", "bird": "鸟", "cat": "猫", "kitten": "猫", "dog": "狗", "puppy": "狗",
        "fish": "鱼", "shark": "鲨鱼", "whale": "鲸鱼", "dolphin": "海豚", "turtle": "乌龟",
        "snake": "蛇", "lizard": "蜥蜴", "frog": "青蛙", "insect": "昆虫", "butterfly": "蝴蝶",
        "bee": "蜜蜂", "spider": "蜘蛛", "owl": "猫头鹰", "eagle": "老鹰", "parrot": "鹦鹉",
        "penguin": "企鹅", "swan": "天鹅", "peacock": "孔雀", "duck": "鸭子", "chicken": "鸡",
        "horse": "马", "cow": "牛", "bull": "牛", "sheep": "羊", "goat": "山羊", "pig": "猪",
        "rabbit": "兔子", "deer": "鹿", "bear": "熊", "fox": "狐狸", "wolf": "狼",
        "lion": "狮子", "tiger": "老虎", "elephant": "大象", "giraffe": "长颈鹿",
        "zebra": "斑马", "monkey": "猴子", "panda": "熊猫", "koala": "考拉",
        "kangaroo": "袋鼠", "camel": "骆驼", "seal": "海豹", "otter": "水獭",
        "wildlife": "野生动物", "pet": "宠物",

        // 自然
        "sky": "天空", "cloud": "云", "sun": "太阳", "moon": "月亮", "star": "星空",
        "sunset": "日落", "sunrise": "日出", "dusk": "黄昏", "dawn": "清晨", "night": "夜景",
        "landscape": "风景", "nature": "自然", "mountain": "山", "hill": "山丘", "valley": "山谷",
        "canyon": "峡谷", "cliff": "悬崖", "forest": "森林", "jungle": "丛林", "tree": "树",
        "bamboo": "竹林", "palm": "棕榈树", "cactus": "仙人掌", "bush": "灌木", "grass": "草地",
        "field": "田野", "meadow": "草原", "flower": "花", "rose": "玫瑰", "tulip": "郁金香",
        "sunflower": "向日葵", "plant": "植物", "leaves": "树叶", "autumn": "秋天",
        "snow": "雪", "ice": "冰", "glacier": "冰川", "rain": "雨", "fog": "雾",
        "storm": "风暴", "lightning": "闪电", "rainbow": "彩虹", "desert": "沙漠",
        "sand": "沙滩", "dune": "沙丘", "rock": "岩石", "cave": "洞穴", "volcano": "火山",
        "water": "水面", "sea": "大海", "ocean": "海洋", "wave": "海浪", "beach": "海滩",
        "coast": "海岸", "island": "岛屿", "lake": "湖泊", "pond": "池塘", "river": "河流",
        "stream": "溪流", "waterfall": "瀑布", "reef": "珊瑚礁", "underwater": "水下",
        "garden": "花园", "park": "公园", "farm": "农场", "barn": "谷仓",

        // 建筑与场所
        "building": "建筑", "house": "房屋", "room": "室内", "indoor": "室内", "outdoor": "户外",
        "kitchen": "厨房", "bedroom": "卧室", "bathroom": "浴室", "office": "办公室",
        "restaurant": "餐厅", "cafe": "咖啡馆", "hotel": "酒店", "school": "学校",
        "library": "图书馆", "museum": "博物馆", "church": "教堂", "temple": "寺庙",
        "castle": "城堡", "palace": "宫殿", "tower": "塔", "bridge": "桥", "tunnel": "隧道",
        "street": "街道", "road": "道路", "city": "城市", "harbor": "港口", "dock": "码头",
        "lighthouse": "灯塔", "stadium": "体育场", "gym": "健身房", "pool": "泳池",
        "zoo": "动物园", "market": "市场", "shop": "商店", "airport": "机场",
        "station": "车站", "factory": "工厂", "ruins": "废墟", "statue": "雕像",
        "fountain": "喷泉", "plaza": "广场",

        // 人物与活动
        "people": "人物", "person": "人物", "man": "男人", "woman": "女人",
        "boy": "男孩", "girl": "女孩", "child": "儿童", "baby": "婴儿", "crowd": "人群",
        "portrait": "人像", "selfie": "自拍", "wedding": "婚礼", "party": "聚会",
        "concert": "演唱会", "festival": "节日", "parade": "游行", "fireworks": "烟花",
        "sports": "运动", "soccer": "足球", "basketball": "篮球", "baseball": "棒球",
        "football": "橄榄球", "tennis": "网球", "golf": "高尔夫", "skiing": "滑雪",
        "surfing": "冲浪", "swimming": "游泳", "cycling": "骑行", "running": "跑步",
        "yoga": "瑜伽", "dancing": "舞蹈", "music": "音乐", "guitar": "吉他",
        "piano": "钢琴", "drums": "架子鼓",

        // 物品与交通
        "car": "汽车", "truck": "卡车", "bus": "公交车", "bicycle": "自行车",
        "motorcycle": "摩托车", "train": "火车", "airplane": "飞机", "helicopter": "直升机",
        "boat": "船", "ship": "轮船", "sign": "招牌", "traffic light": "红绿灯",
        "umbrella": "雨伞", "tent": "帐篷", "camping": "露营", "hiking": "徒步",
        "travel": "旅行", "luggage": "行李", "map": "地图", "book": "书",
        "art": "艺术", "painting": "绘画", "sculpture": "雕塑", "camera": "相机",
        "phone": "手机", "laptop": "笔记本电脑", "computer": "电脑", "screen": "屏幕",
        "television": "电视", "clock": "时钟", "bottle": "瓶子", "cup": "杯子",
        "table": "桌子", "chair": "椅子", "bed": "床", "sofa": "沙发", "lamp": "灯",
        "window": "窗户", "door": "门", "stairs": "楼梯", "fence": "栅栏", "wall": "墙",
        "fireplace": "壁炉", "candle": "蜡烛", "mirror": "镜子", "bag": "包",
        "shoe": "鞋", "hat": "帽子", "dress": "裙子", "shirt": "衬衫",
        "jewelry": "珠宝", "watch": "手表", "glasses": "眼镜",

        // 食物
        "food": "美食", "meal": "餐食", "breakfast": "早餐", "lunch": "午餐",
        "dinner": "晚餐", "snack": "零食", "dessert": "甜点", "cake": "蛋糕",
        "cookie": "饼干", "chocolate": "巧克力", "ice cream": "冰淇淋",
        "fruit": "水果", "apple": "苹果", "orange": "橙子", "banana": "香蕉",
        "grape": "葡萄", "watermelon": "西瓜", "strawberry": "草莓", "lemon": "柠檬",
        "vegetable": "蔬菜", "tomato": "番茄", "carrot": "胡萝卜", "salad": "沙拉",
        "rice": "米饭", "noodle": "面条", "pasta": "意面", "pizza": "披萨",
        "burger": "汉堡", "sandwich": "三明治", "sushi": "寿司", "seafood": "海鲜",
        "meat": "肉", "steak": "牛排", "soup": "汤", "bread": "面包",
        "cheese": "奶酪", "egg": "鸡蛋", "coffee": "咖啡", "tea": "茶",
        "juice": "果汁", "wine": "葡萄酒", "beer": "啤酒", "drink": "饮品",

        // 其他
        "pattern": "图案", "abstract": "抽象",
    ]
}
