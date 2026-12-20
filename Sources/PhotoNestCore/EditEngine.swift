import Foundation
import CoreImage
import CoreVideo
import Metal
import ImageIO
import UniformTypeIdentifiers
import Vision
import CoreGraphics

/// 自动分析与渲染引擎。所有处理都在本地 Core Image / Vision 里完成，不联网。
/// 分析产出一组具体参数（`EditRecipe`），渲染只按参数执行，结果可复现、可撤销。
public final class EditEngine: @unchecked Sendable {
    public static let shared = EditEngine()

    private let context: CIContext

    public init() {
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: [.cacheIntermediates: true])
        } else {
            context = CIContext(options: [.cacheIntermediates: true])
        }
    }

    // MARK: - 对外渲染接口

    /// 读原图（或缓存的缩略图）并套用配方，用于预览。
    public func renderPreview(asset: PhotoAsset, recipe: EditRecipe, maxPixel: Int = 1200) -> CGImage? {
        guard let base = Self.loadImage(for: asset, maxPixel: maxPixel) else { return nil }
        return render(cgImage: base, recipe: recipe)
    }

    /// 不套配方地读一张预览图，用于「原图」对照。
    public func previewImage(asset: PhotoAsset, maxPixel: Int = 1200) -> CGImage? {
        Self.loadImage(for: asset, maxPixel: maxPixel)
    }

    /// 网格缩略图：直接读已有的 512px 缓存，再套配方，避免重复解码原图。
    public func thumbnail(asset: PhotoAsset, recipe: EditRecipe, maxPixel: Int = 512) -> CGImage? {
        let url = Storage.thumbnailURL(for: asset.thumbKey)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return render(cgImage: image, recipe: recipe)
    }

    public func render(cgImage: CGImage, recipe: EditRecipe) -> CGImage? {
        let input = CIImage(cgImage: cgImage)
        let output = render(input, recipe: recipe)
        let rect = output.extent.integral
        guard rect.width >= 1, rect.height >= 1 else { return nil }
        // 保留源图的 RGB 色彩空间（如 Display P3）与位深：不要把广色域/高位深照片一律压回 8-bit sRGB。
        let sourceSpace = cgImage.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
        let colorSpace = sourceSpace ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard let colorSpace else { return nil }
        let format: CIFormat = cgImage.bitsPerComponent > 8 ? .RGBA16 : .RGBA8
        return context.createCGImage(output.cropped(to: rect), from: rect,
                                     format: format, colorSpace: colorSpace)
    }

    // MARK: - 分析

    /// 分析一张照片并给出配方。返回 nil 表示读不到图。
    public func analyze(asset: PhotoAsset, kind: EditKind,
                        options: EditOptions = EditOptions()) -> EditRecipe? {
        guard let original = Self.loadImage(for: asset, maxPixel: 640) else { return nil }

        var recipe = EditRecipe(kind: kind)
        let isRestore = kind == .restore
        var image = original

        // 1. 透视摆正：只对老照片做，翻拍/扫描的旧照片经常是歪的。
        let perspectiveCorrected: Bool
        if isRestore, let corners = Self.detectPhotoCorners(in: original) {
            recipe.corners = corners
            recipe.notes.append("按画面边缘摆正")
            perspectiveCorrected = true
        } else {
            perspectiveCorrected = false
        }

        // 1.5 地平线拉直：只处理肉眼能看出的歪斜，角度太大通常是刻意构图，不碰。
        if options.straighten, !perspectiveCorrected,
           let degrees = Self.detectHorizonTilt(in: original),
           let leveled = leveledImage(original, degrees: degrees) {
            recipe.rotationDegrees = degrees
            image = leveled
            recipe.notes.append(String(format: "按地平线拉直 %.1f°", abs(degrees)))
        }

        guard let stats = Self.statistics(of: image) else { return nil }

        // 2. 黑白场 + 通道增益。自动美化的原则是「只修明显问题」，绝不把好照片改坏。
        let mean = stats.meanChannel
        let averageMean = (mean[0] + mean[1] + mean[2]) / 3
        let cast = stats.cast
        let channelRange = (stats.channelP99[0] - stats.channelP1[0]
            + stats.channelP99[1] - stats.channelP1[1]
            + stats.channelP99[2] - stats.channelP1[2]) / 3

        // 老照片修复只对真正褪色的画面用大力度；现代照片套用修复时自动退回保守模式。
        let strongRestore = isRestore && !(channelRange > 0.85 && stats.meanSaturation > 0.30)

        if strongRestore {
            // 褪色老照片的黑场常常浮到 0.1 以上，这里需要真正拉回去。
            recipe.blackPoint = stats.channelP1.map { $0 > 0.03 ? Self.clamp($0, 0, 0.15) : 0 }
            recipe.whitePoint = stats.channelP99.map { $0 < 0.92 ? Self.clamp($0, 0.78, 1) : 1 }
            recipe.channelGain = (0..<3).map { index in
                Self.clamp(averageMean / max(mean[index], 0.03), 0.88, 1.12)
            }
        } else {
            // 用亮度分位而非分通道分位，避免把本来就少的某个通道硬拉上来造成偏色。
            // 阈值刻意设得很窄：只有明显发灰、欠曝的画面才动色阶，正常照片保持原样。
            let black = stats.lumaP5 > 0.14 ? min(0.015, stats.lumaP5 - 0.12) : 0
            let white = stats.lumaP95 < 0.80 ? min(0.95, stats.lumaP95 + 0.05) : 1
            recipe.blackPoint = [black, black, black]
            recipe.whitePoint = [white, white, white]
            // 灰世界白平衡只对接近中性的画面生效：日落、草地、霓虹这类色彩主导的场景，
            // 强行拉平只会把氛围色洗掉，这是「越修越丑」的主要来源。
            if stats.meanSaturation < 0.12, cast > 0.06 {
                recipe.channelGain = (0..<3).map { index in
                    Self.clamp(averageMean / max(mean[index], 0.03), 0.97, 1.03)
                }
            }
        }

        // 3. 曝光：只处理明显欠曝 / 过曝，正常范围一律不动。
        let range = stats.lumaP95 - stats.lumaP5
        if strongRestore {
            recipe.exposureEV = Self.clamp(log2(0.44 / max(stats.lumaMedian, 0.04)), -0.7, 0.7)
        } else if stats.lumaMedian < 0.20 {
            recipe.exposureEV = min(0.35, log2(0.38 / max(stats.lumaMedian, 0.04)))
        } else if stats.lumaMedian > 0.74 {
            recipe.exposureEV = max(-0.2, log2(0.55 / stats.lumaMedian))
        }

        // 4. 层次与色彩。
        if range < (strongRestore ? 0.55 : 0.35) {
            recipe.contrast = strongRestore ? 1.08 : 1.04
        }

        let isMonochrome = stats.meanSaturation < 0.05
        if isMonochrome {
            // 黑白老照片只恢复层次，不做「假上色」。
            recipe.notes.append("黑白照片，只恢复层次")
        } else if stats.meanSaturation < (strongRestore ? 0.20 : 0.12) {
            recipe.saturation = strongRestore ? 1.18 : 1.08
            recipe.vibrance = strongRestore ? 0.12 : 0.06
        }

        if strongRestore {
            recipe.shadowLift = stats.lumaP5 < 0.12 ? 0.25 : 0
            recipe.highlightRecovery = stats.lumaP95 > 0.95 ? 0.25 : 0
        } else {
            recipe.shadowLift = stats.lumaP5 < 0.04 ? 0.12 : 0
            recipe.highlightRecovery = stats.lumaP95 > 0.995 ? 0.15 : 0
        }

        // 5. 噪点与锐化：自动美化不做全局降噪，只有高 ISO 才轻推；锐化也很克制。
        let iso = asset.iso ?? 0
        if strongRestore {
            recipe.denoise = iso >= 1600 ? 0.025 : 0.020
            recipe.sharpen = 0.32
        } else {
            if iso >= 3200 { recipe.denoise = 0.020 }
            else if iso >= 1600 { recipe.denoise = 0.012 }
            recipe.sharpen = isRestore ? 0.20 : 0.10
        }
        if max(image.width, image.height) < 900 {
            recipe.sharpen *= 0.6
        }

        // 6. 人脸：蒙版用关键点轮廓，补光与磨皮都只落在脸上，不会糊到头发和背景。
        let wantsPortrait = options.portrait && !isRestore
        let darkFace = stats.lumaMedian < 0.40
        if !perspectiveCorrected, darkFace || wantsPortrait,
           let shapes = Self.detectFaceShapes(in: image) {
            recipe.faceRects = shapes.rects.flatMap {
                [Double($0.origin.x), Double($0.origin.y),
                 Double($0.size.width), Double($0.size.height)]
            }
            // 轮廓必须和人脸框一一对应才能用，缺一张就整体退回椭圆蒙版。
            if shapes.contours.count == shapes.rects.count,
               shapes.contours.allSatisfy({ $0.count >= 4 }) {
                let size = CGSize(width: image.width, height: image.height)
                recipe.faceContours = shapes.contours.map { points in
                    points.flatMap {
                        [Double($0.x / max(size.width, 1)), Double($0.y / max(size.height, 1))]
                    }
                }
            }
            if darkFace {
                recipe.faceLight = isRestore ? 0.12 : 0.10
                recipe.notes.append("检测到 \(shapes.rects.count) 张人脸，面部轻微补光")
            }
            if wantsPortrait {
                recipe.skinSmooth = 0.20
                recipe.notes.append("人脸很轻的磨皮")
            }
        }

        // 6.5 主体分离：只在自动美化里做；老照片修复保持原样，避免把主体分割误判成修复。
        // 优先用系统人像分割（边界更贴人），背景压暗之外再加一点虚化；画面里没人时退回通用前景分割。
        // 蒙版键必须包含旋转几何：拉直后的画面与未拉直画面的蒙版不能复用，否则会错位。
        let maskGeometry = String(format: "r%.3f", recipe.rotationDegrees)
        if wantsPortrait, let subject = subjectMask(in: image, asset: asset, geometryKey: maskGeometry) {
            recipe.subjectMaskKey = subject.key
            recipe.subjectLight = 0.10
            recipe.backgroundDim = 0.18
            if subject.isPerson {
                recipe.backgroundBlur = 0.45
                recipe.notes.append("人像分割，背景轻微虚化")
            } else {
                recipe.notes.append("主体与背景分离，背景轻微压暗")
            }
        }

        // 7. 文字说明，界面直接展示，用户能看懂改了什么。
        let gainChanged = recipe.channelGain.contains { abs($0 - 1) > 0.005 }
        if !isMonochrome, gainChanged {
            recipe.notes.append("校正偏色")
        }
        if range < (strongRestore ? 0.55 : 0.35) {
            recipe.notes.append(strongRestore ? "恢复对比层次" : "画面偏灰，轻微提对比")
        }
        if isRestore, strongRestore, channelRange < 0.62 {
            recipe.notes.append("褪色明显，已拉回黑场和白场")
        }
        if isRestore, !strongRestore {
            recipe.notes.append("画面不像老照片，按普通照片轻修")
        }
        if recipe.denoise > 0.001 {
            recipe.notes.append("高 ISO 照片，轻度降噪")
        }

        // 6.8 外部 Core ML：只有用户自己放了「图片进、图片出」的模型才接上。
        if options.coreML, recipe.isEffective,
           let modelName = CoreMLEnhancer.shared.availableModelName() {
            recipe.coreMLStrength = 0.35
            recipe.coreMLModel = modelName
            recipe.notes.append("外部模型「\(modelName)」细节增强")
        }

        // 7.5 美学分闭环：在几档强度里让系统美学模型挑一档，挑不出更好的就保持原样。
        // 只对自动美化跑；老照片修复的目标是「还原」，美学分反而偏爱泛黄的老味道。
        var keepOriginal = false
        if options.aesthetics, kind == .beautify, recipe.isEffective {
            // 用原始画面打分：渲染管线会自己再做一遍拉直，传分析用的拉直图会转两次。
            if let chosen = aestheticVariant(base: recipe, original: original) {
                recipe = chosen
            } else {
                recipe = EditRecipe(kind: kind)
                keepOriginal = true
            }
        }

        if !recipe.isEffective {
            recipe.notes = keepOriginal
                ? ["美学分判断原图更好，已保持原样"]
                : ["已经是好成片，基本没有改动"]
        } else if recipe.notes.isEmpty {
            recipe.notes = ["轻微校正曝光与层次"]
        }

        // 蒙版只在配方最终用到时才落盘，避免美学分砍掉主体分离后留下孤儿文件。
        let personKey = Self.subjectMaskKey(for: asset, kind: "person", geometry: maskGeometry)
        let instanceKey = Self.subjectMaskKey(for: asset, kind: "instance", geometry: maskGeometry)
        for key in [personKey, instanceKey] {
            if recipe.subjectMaskKey == key {
                Self.flushMask(key: key)
            } else {
                Self.discardMask(key: key)
            }
        }

        recipe.notes = Array(recipe.notes.prefix(5))
        return recipe
    }

    /// 用系统美学分在「全强度 / 轻强度 / 不做磨皮」里挑最优。
    /// 返回 nil 表示所有候选都不如原图，宁可不修；拉直这类几何修正不参与淘汰。
    private func aestheticVariant(base: EditRecipe, original: CGImage) -> EditRecipe? {
        guard #available(macOS 15.0, *) else { return base }
        let identity = EditRecipe(kind: base.kind)
        guard let originalImage = smallRender(original, recipe: identity, maxPixel: 640),
              let originalScore = Self.aestheticsScore(of: originalImage) else { return base }

        var candidates: [(recipe: EditRecipe, label: String)] = []
        for strength in [1.0, 0.75] {
            var candidate = base
            candidate.strength = strength
            // 外部模型跑一次要秒级，打分时先不算它；选完再把字段接回去。
            candidate.coreMLStrength = 0
            candidate.coreMLModel = ""
            candidates.append((candidate, "强度 \(Int(strength * 100))%"))
        }
        if base.skinSmooth > 0.01 {
            var noSmooth = base
            noSmooth.skinSmooth = 0
            noSmooth.coreMLStrength = 0
            noSmooth.coreMLModel = ""
            candidates.append((noSmooth, "不做磨皮"))
        }

        var best: (score: Double, recipe: EditRecipe, label: String)?
        for candidate in candidates {
            guard let rendered = smallRender(original, recipe: candidate.recipe, maxPixel: 640),
                  let score = Self.aestheticsScore(of: rendered) else { continue }
            if best == nil || score > best!.score {
                best = (score, candidate.recipe, candidate.label)
            }
        }

        if let best, best.score >= originalScore - 0.002 {
            var chosen = best.recipe
            // 打分时关掉的外部模型，这里接回最终配方。
            chosen.coreMLStrength = base.coreMLStrength
            chosen.coreMLModel = base.coreMLModel
            chosen.notes = notes(for: chosen, from: base.notes)
            // 只有真的换了档位或砍掉人像增强时才值得占一条说明。
            let changed = abs(chosen.strength - base.strength) > 0.01
                || abs(chosen.subjectLight - base.subjectLight) > 0.01
                || abs(chosen.skinSmooth - base.skinSmooth) > 0.01
            if changed {
                chosen.notes.append(String(format: "美学分选优：%@（%.2f → %.2f）",
                                           best.label, originalScore, best.score))
            }
            return chosen
        }

        // 画面是歪的：美学分对轻微旋转不敏感，不能因为分数没涨就把歪的照片留着。
        let hasGeometry = abs(base.rotationDegrees) > 0.1 || base.corners.count == 8
        guard hasGeometry else { return nil }
        var kept = EditRecipe(kind: base.kind)
        kept.rotationDegrees = base.rotationDegrees
        kept.corners = base.corners
        // 只保留几何校正时，其他调色/增强都不会执行，说明只能留几何相关的。
        kept.notes = base.notes.filter { $0.contains("拉直") || $0.contains("摆正") }
        kept.notes.append("美学分没提升，只保留几何校正")
        return kept
    }

    /// 候选可能去掉了主体分离 / 磨皮 / 外部模型，对应的说明也要一起撤掉，别自相矛盾。
    private func notes(for recipe: EditRecipe, from base: [String]) -> [String] {
        base.filter { note in
            if recipe.faceLight < 0.01, note.hasPrefix("检测到"), note.contains("面部轻微补光") {
                return false
            }
            if recipe.skinSmooth < 0.01, note == "人脸很轻的磨皮" { return false }
            if recipe.subjectLight < 0.01, note == "主体与背景分离，背景轻微压暗" { return false }
            if recipe.backgroundBlur < 0.01, note == "人像分割，背景轻微虚化" { return false }
            if recipe.coreMLStrength < 0.01, note.hasPrefix("外部模型") { return false }
            if recipe.denoise < 0.01, note.contains("高 ISO 照片，轻度降噪") { return false }
            if abs(recipe.channelGain[0] - 1) < 0.005,
               abs(recipe.channelGain[1] - 1) < 0.005,
               abs(recipe.channelGain[2] - 1) < 0.005,
               note == "校正偏色" { return false }
            return true
        }
    }

    /// 分析阶段的小图渲染：套完整配方后缩到指定长边，给美学分当输入。
    private func smallRender(_ image: CGImage, recipe: EditRecipe, maxPixel: Int) -> CGImage? {
        let output = render(CIImage(cgImage: image), recipe: recipe)
        let rect = output.extent
        guard rect.width >= 1, rect.height >= 1 else { return nil }
        let scale = min(1, Double(maxPixel) / Double(max(rect.width, rect.height)))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let target = scaled.extent.integral
        guard target.width >= 1, target.height >= 1 else { return nil }
        return context.createCGImage(scaled.cropped(to: target), from: target,
                                     format: .RGBA8,
                                     colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    private static func aestheticsScore(of image: CGImage) -> Double? {
        guard #available(macOS 15.0, *) else { return nil }
        let request = VNCalculateImageAestheticsScoresRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observation = request.results?.first else { return nil }
        return Double(observation.overallScore)
    }

    // MARK: - 渲染管线

    public func render(_ input: CIImage, recipe: EditRecipe) -> CIImage {
        let strength = Self.clamp(recipe.strength, 0, 1)
        guard strength > 0.001 else { return input }
        var image = input

        // 透视校正必须在所有像素处理之前，后面的参数都基于校正后的画面。
        if recipe.corners.count == 8 {
            let extent = image.extent
            let width = extent.width
            let height = extent.height
            func point(_ index: Int) -> CIVector {
                CIVector(x: extent.minX + recipe.corners[index] * width,
                         y: extent.minY + recipe.corners[index + 1] * height)
            }
            if let filter = CIFilter(name: "CIPerspectiveCorrection", parameters: [
                kCIInputImageKey: image,
                "inputTopLeft": point(0),
                "inputTopRight": point(2),
                "inputBottomRight": point(4),
                "inputBottomLeft": point(6),
            ]), let output = filter.outputImage {
                image = output
            }
        } else if abs(recipe.rotationDegrees) > 0.01 {
            // 平移 + 旋转 + 裁边必须在所有像素处理之前，和透视校正一样改变画面几何。
            // 这里不乘强度：蒙版是在拉直后的画面上算的，几何一变蒙版就对不上了。
            image = leveled(image, degrees: recipe.rotationDegrees)
        }

        // 分通道色阶 + 增益。identity 是黑场 0、白场 1、增益 1。
        image = applyLevels(image, recipe: recipe, strength: strength)

        if abs(recipe.exposureEV) > 0.005 {
            image = image.applyingFilter("CIExposureAdjust", parameters: [
                kCIInputEVKey: recipe.exposureEV * strength,
            ])
        }

        if recipe.shadowLift > 0.005 || recipe.highlightRecovery > 0.005 {
            image = image.applyingFilter("CIHighlightShadowAdjust", parameters: [
                "inputShadowAmount": recipe.shadowLift * strength,
                "inputHighlightAmount": 1 - recipe.highlightRecovery * 0.35 * strength,
            ])
        }

        let contrast = 1 + (recipe.contrast - 1) * strength
        let saturation = 1 + (recipe.saturation - 1) * strength
        if abs(contrast - 1) > 0.005 || abs(saturation - 1) > 0.005 {
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: contrast,
                kCIInputSaturationKey: saturation,
            ])
        }

        if abs(recipe.vibrance) > 0.005 {
            image = image.applyingFilter("CIVibrance", parameters: [
                "inputAmount": recipe.vibrance * strength,
            ])
        }

        // 人脸：补光和磨皮共用一份蒙版，避免同一个画面建两次蒙版。
        if recipe.faceLight > 0.005 || recipe.skinSmooth > 0.005,
           let mask = Self.faceMask(rects: recipe.faceRects,
                                    contours: recipe.faceContours,
                                    extent: image.extent) {
            if recipe.faceLight > 0.005 {
                image = applyFaceLight(image, mask: mask, recipe: recipe, strength: strength)
            }
            if recipe.skinSmooth > 0.005 {
                image = applySkinSmooth(image, mask: mask, extent: image.extent,
                                        amount: recipe.skinSmooth * strength)
            }
        }

        // 主体分离：前景轻提亮、背景压暗并轻微降饱和，用分割蒙版过渡。
        // 人像分割的蒙版还会给背景加一层虚化，让主体更突出。
        if (recipe.subjectLight > 0.005 || recipe.backgroundDim > 0.005
            || recipe.backgroundBlur > 0.005),
           let mask = Self.subjectMaskImage(key: recipe.subjectMaskKey, extent: image.extent) {
            if recipe.backgroundBlur > 0.005 {
                image = applyBackgroundBlur(image, mask: mask,
                                            amount: recipe.backgroundBlur * strength)
            }
            if recipe.subjectLight > 0.005 || recipe.backgroundDim > 0.005 {
                image = applySubjectSeparation(image, mask: mask, recipe: recipe, strength: strength)
            }
        }

        if recipe.denoise > 0.001 {
            image = image.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": recipe.denoise * strength,
                "inputSharpness": 0.4,
            ])
        }

        if recipe.sharpen > 0.005 {
            image = image.applyingFilter("CIUnsharpMask", parameters: [
                "inputRadius": 1.2,
                "inputIntensity": recipe.sharpen * strength,
            ])
        }

        // 外部 Core ML 放在最后：模型输出的已经是成品像素，前面的调色再混进去会打架。
        // 缩略图太小，跑模型既慢又看不出差别，只对预览 / 导出级别生效。
        if recipe.coreMLStrength > 0.005, max(image.extent.width, image.extent.height) >= 600 {
            image = CoreMLEnhancer.shared.enhance(image, extent: image.extent,
                                                  strength: recipe.coreMLStrength * strength) ?? image
        }

        return image
    }

    private func applyLevels(_ image: CIImage, recipe: EditRecipe, strength: Double) -> CIImage {
        guard recipe.blackPoint.count == 3, recipe.whitePoint.count == 3, recipe.channelGain.count == 3
        else { return image }

        var coefficients: [CIVector] = []
        for index in 0..<3 {
            let black = recipe.blackPoint[index] * strength
            let white = 1 - (1 - recipe.whitePoint[index]) * strength
            let gain = 1 + (recipe.channelGain[index] - 1) * strength
            let denominator = max(white - black, 0.05)
            let offset = -black * gain / denominator
            let scale = gain / denominator
            coefficients.append(CIVector(x: offset, y: scale, z: 0, w: 0))
        }

        return image.applyingFilter("CIColorPolynomial", parameters: [
            "inputRedCoefficients": coefficients[0],
            "inputGreenCoefficients": coefficients[1],
            "inputBlueCoefficients": coefficients[2],
            "inputAlphaCoefficients": CIVector(x: 0, y: 1, z: 0, w: 0),
        ])
    }

    private func applyFaceLight(_ image: CIImage, mask: CIImage,
                                recipe: EditRecipe, strength: Double) -> CIImage {
        let amount = recipe.faceLight * strength
        let brightened = image.applyingFilter("CIColorControls", parameters: [
            kCIInputBrightnessKey: 0.035 * amount,
            kCIInputContrastKey: 1 + 0.02 * amount,
        ])
        return brightened.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image,
            kCIInputMaskImageKey: mask,
        ])
    }

    /// 磨皮：蒙版内做小半径高斯，再按强度与原图混合。强度本来就低，只去掉皮肤的细小起伏。
    private func applySkinSmooth(_ image: CIImage, mask: CIImage,
                                 extent: CGRect, amount: Double) -> CIImage {
        let radius = max(2.5, min(18, Double(extent.width) / 180))
        let smoothed = image.applyingFilter("CIGaussianBlur", parameters: [
            kCIInputRadiusKey: radius,
        ]).cropped(to: extent)
        let scaledMask = mask.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: amount, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: amount, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: amount, w: 0),
        ])
        return smoothed.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image,
            kCIInputMaskImageKey: scaledMask,
        ])
    }

    /// 背景虚化：整幅高斯模糊，再用分割蒙版把清晰的主体盖回去。
    /// 半径随画面宽度与强度变化，预览和导出保持同一比例。
    private func applyBackgroundBlur(_ image: CIImage, mask: CIImage, amount: Double) -> CIImage {
        let extent = image.extent
        let radius = max(2, Double(extent.width) * 0.018 * min(1, max(0, amount)))
        let blurred = image.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            .cropped(to: extent)
        return image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: blurred,
            kCIInputMaskImageKey: mask,
        ])
    }

    /// 主体分离：前景轻提亮，背景压暗并轻微降饱和，用分割蒙版做过渡。
    private func applySubjectSeparation(_ image: CIImage, mask: CIImage,
                                        recipe: EditRecipe, strength: Double) -> CIImage {
        let light = recipe.subjectLight * strength
        let dim = recipe.backgroundDim * strength
        let foreground = image.applyingFilter("CIColorControls", parameters: [
            kCIInputBrightnessKey: 0.035 * light,
            kCIInputContrastKey: 1 + 0.03 * light,
            kCIInputSaturationKey: 1 + 0.04 * light,
        ])
        let background = image.applyingFilter("CIColorControls", parameters: [
            kCIInputBrightnessKey: -0.05 * dim,
            kCIInputSaturationKey: max(0.4, 1 - 0.30 * dim),
        ])
        return foreground.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: background,
            kCIInputMaskImageKey: mask,
        ])
    }

    /// 绕中心轻微旋转，再裁到最大内接矩形。角度已经在分析时限制在 5° 以内。
    private func leveled(_ input: CIImage, degrees: Double) -> CIImage {
        guard abs(degrees) > 0.001 else { return input }
        let angle = degrees * .pi / 180
        let extent = input.extent
        let center = CGPoint(x: extent.midX, y: extent.midY)
        let rotated = input.transformed(by: CGAffineTransform(translationX: center.x, y: center.y)
            .rotated(by: angle)
            .translatedBy(x: -center.x, y: -center.y))
        let cosine = abs(cos(angle))
        let sine = abs(sin(angle))
        let width = max(extent.width, 1)
        let height = max(extent.height, 1)
        let scale = min(width / (width * cosine + height * sine),
                        height / (width * sine + height * cosine))
        let rect = CGRect(x: center.x - width * scale / 2,
                          y: center.y - height * scale / 2,
                          width: width * scale,
                          height: height * scale)
        return rotated.cropped(to: rect)
    }

    /// 分析阶段用：把拉直后的像素取出来，后续的统计与 Vision 检测都基于这个画面。
    private func leveledImage(_ image: CGImage, degrees: Double) -> CGImage? {
        let output = leveled(CIImage(cgImage: image), degrees: degrees)
        let rect = output.extent.integral
        guard rect.width >= 1, rect.height >= 1 else { return nil }
        return context.createCGImage(output.cropped(to: rect), from: rect,
                                     format: .RGBA8,
                                     colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    /// 人脸关键点轮廓（优先）或人脸框 → 柔边灰度蒙版。坐标原点与 Vision 一致（左下）。
    private static func faceMask(rects: [Double], contours: [[Double]], extent: CGRect) -> CIImage? {
        let width = Int(max(extent.width, 1))
        let height = Int(max(extent.height, 1))
        guard width > 1, height > 1,
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }

        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(gray: 1, alpha: 1)

        if !contours.isEmpty {
            for contour in contours where contour.count >= 8 {
                var points: [CGPoint] = []
                for index in stride(from: 0, to: contour.count - 1, by: 2) {
                    points.append(CGPoint(x: contour[index] * Double(width),
                                          y: contour[index + 1] * Double(height)))
                }
                guard points.count >= 4 else { continue }
                let minX = points.map(\.x).min() ?? 0
                let maxX = points.map(\.x).max() ?? 0
                let minY = points.map(\.y).min() ?? 0
                let maxY = points.map(\.y).max() ?? 0
                // 关键点只到下颚和颊侧，向上补一块额头，让蒙版盖住整张脸。
                // 轮廓通常从右颊绕到左颊，按终点所在的一侧补顶边，避免多边形自交。
                let top = maxY + (maxY - minY) * 0.22
                if let first = points.first, let last = points.last, last.x < first.x {
                    points.append(CGPoint(x: minX, y: top))
                    points.append(CGPoint(x: maxX, y: top))
                } else {
                    points.append(CGPoint(x: maxX, y: top))
                    points.append(CGPoint(x: minX, y: top))
                }
                context.beginPath()
                context.addLines(between: points)
                context.closePath()
                context.fillPath()
            }
        } else {
            let expand = 1.05
            for index in stride(from: 0, to: rects.count - 3, by: 4) {
                let x = rects[index] * Double(width)
                let y = rects[index + 1] * Double(height)
                let rectWidth = rects[index + 2] * Double(width)
                let rectHeight = rects[index + 3] * Double(height)
                let rect = CGRect(x: x - rectWidth * (expand - 1) / 2,
                                  y: y - rectHeight * (expand - 1) / 2,
                                  width: rectWidth * expand,
                                  height: rectHeight * expand)
                context.fillEllipse(in: rect)
            }
        }

        guard let mask = context.makeImage() else { return nil }
        let blurRadius = max(6, Double(width) * 0.02)
        return CIImage(cgImage: mask)
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blurRadius])
            .cropped(to: extent)
    }

    // MARK: - 主体蒙版

    private struct SubjectMask {
        let key: String
        /// true 表示来自人像分割，可以额外做背景虚化。
        let isPerson: Bool
    }

    /// 蒙版按「内容 + 几何」哈希命名：缩略图缓存键或拉直角度一变，旧蒙版自然失效。
    /// 人像与通用前景各用一份键，缓存里是哪一种一看就知道。
    private static func subjectMaskKey(for asset: PhotoAsset, kind: String, geometry: String) -> String {
        Storage.hashKey("subject-v3-\(kind)|\(geometry)|\(asset.thumbKey)")
    }

    /// 优先系统人像分割，失败或画面里没人时退回通用前景实例分割。
    /// 两种结果都先只留在内存里，等配方最终用到才落盘。
    private func subjectMask(in image: CGImage, asset: PhotoAsset, geometryKey: String) -> SubjectMask? {
        let personKey = Self.subjectMaskKey(for: asset, kind: "person", geometry: geometryKey)
        let instanceKey = Self.subjectMaskKey(for: asset, kind: "instance", geometry: geometryKey)

        if let mask = Self.loadMask(key: personKey), Self.isUsableMask(mask) {
            return SubjectMask(key: personKey, isPerson: true)
        }
        if let mask = Self.loadMask(key: instanceKey), Self.isUsableMask(mask) {
            return SubjectMask(key: instanceKey, isPerson: false)
        }

        if let mask = personMask(in: image), Self.isUsableMask(mask) {
            Self.stashMask(mask, key: personKey)
            return SubjectMask(key: personKey, isPerson: true)
        }
        if let mask = instanceMask(in: image), Self.isUsableMask(mask) {
            Self.stashMask(mask, key: instanceKey)
            return SubjectMask(key: instanceKey, isPerson: false)
        }
        return nil
    }

    /// 主体几乎占满画面说明没找到明确的分离边界，硬套只会把整张图提亮。
    private static func isUsableMask(_ mask: CGImage) -> Bool {
        let coverage = maskCoverage(mask)
        return coverage >= 0.04 && coverage <= 0.65
    }

    /// 系统人像分割：只保留人，边界比通用前景更贴人物轮廓。
    private func personMask(in image: CGImage) -> CGImage? {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil,
              let buffer = request.results?.first?.pixelBuffer
        else { return nil }
        let maskImage = CIImage(cvPixelBuffer: buffer)
        return context.createCGImage(maskImage, from: maskImage.extent,
                                     format: .L8,
                                     colorSpace: CGColorSpaceCreateDeviceGray())
    }

    /// 通用前景实例分割：人、动物、物体都能分离，作为人像分割的兜底。
    private func instanceMask(in image: CGImage) -> CGImage? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observation = request.results?.first,
              !observation.allInstances.isEmpty,
              let buffer = try? observation.generateScaledMaskForImage(
                forInstances: observation.allInstances, from: handler)
        else { return nil }

        let maskImage = CIImage(cvPixelBuffer: buffer)
        return context.createCGImage(maskImage, from: maskImage.extent,
                                     format: .L8,
                                     colorSpace: CGColorSpaceCreateDeviceGray())
    }

    private final class MaskBox: NSObject {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    /// 蒙版内存缓存：NSCache 本身线程安全，pending 字典由 lock 保护。
    /// 包装成实例状态，避免 Swift 6 对静态可变全局状态的并发告警。
    private final class MaskStore: @unchecked Sendable {
        let cache: NSCache<NSString, MaskBox> = {
            let cache = NSCache<NSString, MaskBox>()
            cache.countLimit = 32
            return cache
        }()
        let lock = NSLock()
        var pending: [String: CGImage] = [:]
    }

    private static let maskStore = MaskStore()

    static func loadMask(key: String) -> CGImage? {
        guard !key.isEmpty else { return nil }
        if let hit = maskStore.cache.object(forKey: key as NSString) { return hit.image }
        maskStore.lock.lock()
        let pending = maskStore.pending[key]
        maskStore.lock.unlock()
        if let pending { return pending }
        guard let source = CGImageSourceCreateWithURL(Storage.maskURL(for: key) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        maskStore.cache.setObject(MaskBox(image), forKey: key as NSString)
        return image
    }

    private static func stashMask(_ image: CGImage, key: String) {
        maskStore.lock.lock()
        maskStore.pending[key] = image
        maskStore.lock.unlock()
        maskStore.cache.setObject(MaskBox(image), forKey: key as NSString)
    }

    /// 配方最终用了这张蒙版才写盘。
    private static func flushMask(key: String) {
        maskStore.lock.lock()
        let image = maskStore.pending.removeValue(forKey: key)
        maskStore.lock.unlock()
        if let image { saveMask(image, key: key) }
    }

    /// 配方最终没用这张蒙版，内存里的副本也扔掉。
    private static func discardMask(key: String) {
        maskStore.lock.lock()
        maskStore.pending.removeValue(forKey: key)
        maskStore.lock.unlock()
        maskStore.cache.removeObject(forKey: key as NSString)
    }

    /// 还原编辑时同时把内存缓存里的蒙版清掉，免得删了文件还留着旧像素。
    static func loadMaskCacheEvict(key: String) {
        guard !key.isEmpty else { return }
        maskStore.cache.removeObject(forKey: key as NSString)
    }

    static func saveMask(_ image: CGImage, key: String) {
        guard !key.isEmpty else { return }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
                data, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        if CGImageDestinationFinalize(destination) {
            // 原子写：批量分析被取消后重跑时，两个分析可能同时写同一个键。
            try? (data as Data).write(to: Storage.maskURL(for: key), options: .atomic)
        }
        maskStore.cache.setObject(MaskBox(image), forKey: key as NSString)
    }

    /// 蒙版覆盖比例：缩到 32×32 灰度图求平均，足够判断主体大小是否合理。
    private static func maskCoverage(_ mask: CGImage) -> Double {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress,
                  let context = CGContext(data: base, width: side, height: side,
                                          bitsPerComponent: 8, bytesPerRow: side,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .low
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            context.draw(mask, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return 0 }
        let sum = pixels.reduce(0) { $0 + Int($1) }
        return Double(sum) / Double(side * side) / 255
    }

    /// 读取主体蒙版，缩放并羽化到当前画面尺寸。
    private static func subjectMaskImage(key: String, extent: CGRect) -> CIImage? {
        guard let cgImage = loadMask(key: key) else { return nil }
        let mask = CIImage(cgImage: cgImage)
        let scaleX = extent.width / max(mask.extent.width, 1)
        let scaleY = extent.height / max(mask.extent.height, 1)
        let scaled = mask
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
        let radius = max(1.5, Double(extent.width) * 0.004)
        return scaled.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            .cropped(to: extent)
    }

    // MARK: - 读图与 Vision

    /// 文件来源读指定尺寸的图；照片图库没有原图路径，退回已缓存的 512px 缩略图。
    static func loadImage(for asset: PhotoAsset, maxPixel: Int) -> CGImage? {
        if !asset.isFromPhotos, FileManager.default.fileExists(atPath: asset.path) {
            let url = URL(fileURLWithPath: asset.path)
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

        let thumbURL = Storage.thumbnailURL(for: asset.thumbKey)
        guard let source = CGImageSourceCreateWithURL(thumbURL as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// 人脸框 + 关键点轮廓（轮廓是图像像素坐标，左下原点）。最多取最大的三张脸。
    private static func detectFaceShapes(in image: CGImage) -> (rects: [CGRect], contours: [[CGPoint]])? {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil else { return nil }

        let observations = (request.results ?? [])
            .filter { $0.boundingBox.width * $0.boundingBox.height > 0.004 }
            .sorted { $0.boundingBox.width * $0.boundingBox.height
                > $1.boundingBox.width * $1.boundingBox.height }
            .prefix(3)
        guard !observations.isEmpty else { return nil }

        let size = CGSize(width: image.width, height: image.height)
        var rects: [CGRect] = []
        var contours: [[CGPoint]] = []
        for observation in observations {
            rects.append(observation.boundingBox)
            // 侧脸或歪头时关键点是在脸部自身坐标系里给的，直接当图像坐标用会偏，
            // 这种情况交给椭圆蒙版兜底，轮廓只用在基本正对镜头的人脸上。
            let roll = observation.roll?.doubleValue ?? 0
            let yaw = observation.yaw?.doubleValue ?? 0
            let frontal = abs(roll) < 0.35 && abs(yaw) < 0.6
            let points = frontal
                ? (observation.landmarks?.faceContour?.pointsInImage(imageSize: size) ?? [])
                : []
            contours.append(points)
        }
        return (rects, contours)
    }

    /// 地平线角度（度），正值表示需要逆时针旋转。超过 5° 的歪斜多半是刻意构图，不碰。
    private static func detectHorizonTilt(in image: CGImage) -> Double? {
        let request = VNDetectHorizonRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observation = request.results?.first,
              observation.confidence >= 0.6
        else { return nil }

        let degrees = observation.angle * 180 / .pi
        guard abs(degrees) >= 0.7, abs(degrees) <= 5 else { return nil }
        return degrees
    }

    /// 找画面里最大的矩形（翻拍的照片纸边缘），并给出四个归一化角点。
    private static func detectPhotoCorners(in image: CGImage) -> [Double]? {
        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 1
        request.minimumConfidence = 0.6
        request.minimumAspectRatio = 0.4
        request.minimumSize = 0.5
        request.quadratureTolerance = 25

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil,
              let rectangle = request.results?.first
        else { return nil }

        let corners = [rectangle.topLeft, rectangle.topRight,
                       rectangle.bottomRight, rectangle.bottomLeft]
        guard corners.allSatisfy({ $0.x >= -0.02 && $0.x <= 1.02 && $0.y >= -0.02 && $0.y <= 1.02 })
        else { return nil }

        // 四个角都贴着画幅边缘时说明没有可校正的歪斜，避免无意义裁切。
        let deviation = corners.map { point in
            max(min(point.x, 1 - point.x), min(point.y, 1 - point.y))
        }.max() ?? 0
        guard deviation > 0.02 else { return nil }

        // 面积太小说明框到了别的东西。
        let area = polygonArea(corners)
        guard area > 0.5 else { return nil }

        return corners.flatMap { [Double($0.x), Double($0.y)] }
    }

    private static func polygonArea(_ points: [CGPoint]) -> Double {
        guard points.count >= 3 else { return 0 }
        var sum = 0.0
        for index in 0..<points.count {
            let current = points[index]
            let next = points[(index + 1) % points.count]
            sum += Double(current.x * next.y - next.x * current.y)
        }
        return abs(sum) / 2
    }

    // MARK: - 画面统计

    private struct PhotoStats {
        var channelP1: [Double]
        var channelP99: [Double]
        var meanChannel: [Double]
        var lumaMedian: Double
        var lumaP5: Double
        var lumaP95: Double
        var meanSaturation: Double

        var cast: Double {
            (meanChannel.max() ?? 0) - (meanChannel.min() ?? 0)
        }
    }

    private static func statistics(of image: CGImage) -> PhotoStats? {
        let maxSide = 384
        let longest = max(image.width, image.height)
        let scale = longest > maxSide ? Double(maxSide) / Double(longest) : 1
        let width = max(1, Int(Double(image.width) * scale))
        let height = max(1, Int(Double(image.height) * scale))

        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data
        else { return nil }

        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var redHistogram = [Int](repeating: 0, count: 256)
        var greenHistogram = [Int](repeating: 0, count: 256)
        var blueHistogram = [Int](repeating: 0, count: 256)
        var lumaHistogram = [Int](repeating: 0, count: 256)
        var saturationSum = 0.0
        var sampled = 0

        let pixelCount = width * height
        for index in 0..<pixelCount {
            let offset = index * 4
            let red = Int(pixels[offset])
            let green = Int(pixels[offset + 1])
            let blue = Int(pixels[offset + 2])
            redHistogram[red] += 1
            greenHistogram[green] += 1
            blueHistogram[blue] += 1
            let luma = min(255, max(0, Int(0.2126 * Double(red)
                + 0.7152 * Double(green) + 0.0722 * Double(blue))))
            lumaHistogram[luma] += 1
            let maximum = max(red, max(green, blue))
            let minimum = min(red, min(green, blue))
            if maximum > 0 {
                saturationSum += Double(maximum - minimum) / Double(maximum)
                sampled += 1
            }
        }

        let total = max(pixelCount, 1)
        func value(_ histogram: [Int], _ fraction: Double) -> Double {
            let target = Int(Double(total) * fraction)
            var accumulated = 0
            for index in 0..<histogram.count {
                accumulated += histogram[index]
                if accumulated >= target { return Double(index) / 255 }
            }
            return 1
        }
        func mean(_ histogram: [Int]) -> Double {
            var sum = 0.0
            for index in 0..<histogram.count {
                sum += Double(index) * Double(histogram[index])
            }
            return sum / Double(total) / 255
        }

        return PhotoStats(
            channelP1: [value(redHistogram, 0.01), value(greenHistogram, 0.01), value(blueHistogram, 0.01)],
            channelP99: [value(redHistogram, 0.99), value(greenHistogram, 0.99), value(blueHistogram, 0.99)],
            meanChannel: [mean(redHistogram), mean(greenHistogram), mean(blueHistogram)],
            lumaMedian: value(lumaHistogram, 0.5),
            lumaP5: value(lumaHistogram, 0.05),
            lumaP95: value(lumaHistogram, 0.95),
            meanSaturation: sampled > 0 ? saturationSum / Double(sampled) : 0
        )
    }

    private static func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
        min(upper, max(lower, value))
    }
}

// MARK: - 导出

/// 一次导出操作的结果。
public struct EditExportOutcome: Sendable {
    public let directory: URL
    public let exported: Int
    /// 照片图库来源或原文件已不存在的数量。
    public let skipped: Int
    public let failed: Int
    public let bytes: Int64
}

/// 把编辑结果另存为副本。始终写新文件，绝不覆盖原图。
public final class EditExporter: @unchecked Sendable {
    public static let shared = EditExporter()

    public init() {}

    public func export(_ items: [(asset: PhotoAsset, recipe: EditRecipe)],
                       format: EditExportFormat,
                       directory: URL,
                       onProgress: (Int, Int) -> Void) -> EditExportOutcome {
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        var exported = 0
        var skipped = 0
        var failed = 0
        var bytes: Int64 = 0

        for (index, item) in items.enumerated() {
            defer { onProgress(index + 1, items.count) }

            let asset = item.asset
            guard !asset.isFromPhotos, fileManager.fileExists(atPath: asset.path) else {
                skipped += 1
                continue
            }

            let sourceURL = URL(fileURLWithPath: asset.path)
            guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            else {
                failed += 1
                continue
            }

            let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? Int) ?? asset.width
            let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? Int) ?? asset.height
            let maxPixel = max(1, max(pixelWidth, pixelHeight))

            // 用 ImageIO 的缩略图接口顺带完成 EXIF 方向校正，避免出现倒置的导出。
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let fullImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else {
                failed += 1
                continue
            }

            guard let rendered = EditEngine.shared.render(cgImage: fullImage, recipe: item.recipe)
            else {
                failed += 1
                continue
            }

            let destinationURL = uniqueURL(for: asset.fileName, in: directory,
                                           format: format, fileManager: fileManager)
            let type = format == .heic ? UTType.heic.identifier : UTType.jpeg.identifier
            guard let destination = CGImageDestinationCreateWithURL(destinationURL as CFURL,
                                                                  type as CFString, 1, nil)
            else {
                failed += 1
                continue
            }

            var outputProperties = properties
            outputProperties[kCGImagePropertyOrientation] = 1
            outputProperties[kCGImagePropertyPixelWidth] = rendered.width
            outputProperties[kCGImagePropertyPixelHeight] = rendered.height
            outputProperties[kCGImageDestinationLossyCompressionQuality] = 0.92
            if var tiff = outputProperties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFOrientation] = 1
                outputProperties[kCGImagePropertyTIFFDictionary] = tiff
            }
            // 方向校正/旋转/裁切会改变实际像素尺寸，EXIF 里的宽高也要同步，避免与文件不符。
            if var exif = outputProperties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                exif[kCGImagePropertyExifPixelXDimension] = rendered.width
                exif[kCGImagePropertyExifPixelYDimension] = rendered.height
                outputProperties[kCGImagePropertyExifDictionary] = exif
            }

            CGImageDestinationAddImage(destination, rendered, outputProperties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                try? fileManager.removeItem(at: destinationURL)
                failed += 1
                continue
            }

            exported += 1
            if let attributes = try? fileManager.attributesOfItem(atPath: destinationURL.path),
               let size = attributes[.size] as? Int64 {
                bytes += size
            }
        }

        return EditExportOutcome(directory: directory, exported: exported,
                                 skipped: skipped, failed: failed, bytes: bytes)
    }

    /// 同名文件不覆盖：`名字_edit.jpg`、`名字_edit-2.jpg`……
    private func uniqueURL(for fileName: String, in directory: URL,
                           format: EditExportFormat, fileManager: FileManager) -> URL {
        let base = (fileName as NSString).deletingPathExtension
        var candidate = directory.appendingPathComponent("\(base)_edit.\(format.fileExtension)")
        var counter = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base)_edit-\(counter).\(format.fileExtension)")
            counter += 1
        }
        return candidate
    }
}
