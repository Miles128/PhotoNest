import AppKit
import ImageIO
import Photos
import PhotoNestCore

/// 缩略图内存缓存 + 后台解码，避免滚动时在主线程读盘。
final class ThumbnailCache: @unchecked Sendable {
    static let shared = ThumbnailCache()

    private let cache = NSCache<NSString, NSImage>()
    private let queue = DispatchQueue(label: "photonest.thumbnail-load", qos: .userInitiated, attributes: .concurrent)

    private init() {
        cache.countLimit = 900
        // 只按张数限制时，高分辨率缩略图仍可能吃掉几百 MB；再按像素成本设个上限。
        cache.totalCostLimit = 192 * 1024 * 1024
    }

    func cached(_ key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func load(_ asset: PhotoAsset) async -> NSImage? {
        if let image = cache.object(forKey: asset.thumbKey as NSString) { return image }
        let url = Storage.thumbnailURL(for: asset.thumbKey)
        let image: NSImage? = await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: NSImage(contentsOf: url))
            }
        }
        if let image {
            let cost = Int(max(1, image.size.width * image.size.height * 4))
            cache.setObject(image, forKey: asset.thumbKey as NSString, cost: cost)
        }
        return image
    }

    /// 大图预览用的整张照片。文件按长边 4096px 解码，照片图库则向 PhotoKit 要一张长边约 3200px 的版本。
    /// 不直接 NSImage(contentsOf:) 全解码：原图动辄上亿像素，连看几张就会把内存顶起来。
    func loadFull(_ asset: PhotoAsset) async -> NSImage? {
        if asset.isFromPhotos, let identifier = asset.photoID {
            return await Self.loadPhotosImage(identifier, maxPixel: 3200)
        }
        let url = asset.fileURL
        return await withCheckedContinuation { continuation in
            queue.async {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                    continuation.resume(returning: nil)
                    return
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 4096,
                    kCGImageSourceShouldCacheImmediately: true,
                ]
                guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: NSImage(cgImage: cgImage,
                                                      size: NSSize(width: cgImage.width, height: cgImage.height)))
            }
        }
    }

    /// 审片用的大图：按长边解码，不把整张原图读进内存，连看几百张也不会堆内存。
    func loadStage(_ asset: PhotoAsset, maxPixel: Int = 2048) async -> NSImage? {
        if asset.isFromPhotos, let identifier = asset.photoID {
            return await Self.loadPhotosImage(identifier, maxPixel: maxPixel)
        }
        let url = asset.fileURL
        return await withCheckedContinuation { continuation in
            queue.async {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                    continuation.resume(returning: nil)
                    return
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                    kCGImageSourceShouldCacheImmediately: true,
                ]
                guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: NSImage(cgImage: cgImage,
                                                      size: NSSize(width: cgImage.width, height: cgImage.height)))
            }
        }
    }

    private static func loadPhotosImage(_ identifier: String, maxPixel: Int) async -> NSImage? {
        guard let phAsset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
        else { return nil }
        return await withCheckedContinuation { continuation in
            let ticket = OnceTicket()
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            options.resizeMode = .fast
            let size = CGSize(width: maxPixel, height: maxPixel)
            PHImageManager.default().requestImage(for: phAsset, targetSize: size,
                                                  contentMode: .aspectFit, options: options) { image, _ in
                guard ticket.claim() else { return }
                continuation.resume(returning: image)
            }
        }
    }
}
