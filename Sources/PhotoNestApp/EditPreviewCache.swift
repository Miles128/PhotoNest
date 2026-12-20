import AppKit
import PhotoNestCore

/// 编辑预览的内存缓存。键里带配方指纹，参数一变旧键自然失效。
final class EditPreviewCache: @unchecked Sendable {
    static let shared = EditPreviewCache()

    private let cache = NSCache<NSString, NSImage>()
    /// 串行队列：避免拖动强度滑块时几十个大图渲染同时抢占内存与 Core ML 队列。
    private let queue = DispatchQueue(label: "photonest.edit-preview",
                                      qos: .userInitiated)

    private init() {
        cache.countLimit = 400
        // 1100px 预览单张约几 MB，按实际像素计成本，总预算封顶 128MB。
        cache.totalCostLimit = 128 * 1024 * 1024
    }

    /// 网格里的编辑缩略图：走已有的 512px 缩略图缓存，不重复解码原图。
    func load(asset: PhotoAsset, recipe: EditRecipe, maxPixel: Int) async -> NSImage? {
        let key = "\(asset.thumbKey)-\(maxPixel)-\(recipe.stableKey)"
        if let hit = cache.object(forKey: key as NSString) { return hit }

        let image: NSImage? = await withCheckedContinuation { continuation in
            queue.async {
                let rendered: CGImage? = maxPixel <= 512
                    ? EditEngine.shared.thumbnail(asset: asset, recipe: recipe, maxPixel: maxPixel)
                    : EditEngine.shared.renderPreview(asset: asset, recipe: recipe, maxPixel: maxPixel)
                continuation.resume(returning: rendered.map(Self.image(from:)))
            }
        }
        if let image {
            cache.setObject(image, forKey: key as NSString, cost: Self.cost(of: image))
        }
        return image
    }

    private static func cost(of image: NSImage) -> Int {
        guard let rep = image.representations.first else { return 4 * 1024 * 1024 }
        let pixels = max(1, rep.pixelsWide) * max(1, rep.pixelsHigh)
        return pixels * 4
    }

    /// 未编辑的原图预览，用于前后对比。
    func loadOriginal(asset: PhotoAsset, maxPixel: Int) async -> NSImage? {
        let key = "original-\(asset.thumbKey)-\(maxPixel)"
        if let hit = cache.object(forKey: key as NSString) { return hit }

        let image: NSImage? = await withCheckedContinuation { continuation in
            queue.async {
                let cg = EditEngine.shared.previewImage(asset: asset, maxPixel: maxPixel)
                continuation.resume(returning: cg.map(Self.image(from:)))
            }
        }
        if let image {
            cache.setObject(image, forKey: key as NSString, cost: Self.cost(of: image))
        }
        return image
    }

    private static func image(from cgImage: CGImage) -> NSImage {
        NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}
