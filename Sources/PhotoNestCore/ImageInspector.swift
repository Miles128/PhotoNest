import Foundation
import ImageIO
import UniformTypeIdentifiers
import CoreGraphics

/// 一次只读检查的结果：EXIF 元数据 + 缩略图是否落盘。
public struct ImageProbe: Sendable {
    public var width: Int
    public var height: Int
    public var takenAt: Date?
    public var camera: String?
    public var lens: String?
    public var iso: Int?
    public var gpsLat: Double?
    public var gpsLon: Double?
    public var thumbKey: String
    public var fNumber: Double?
    public var focalLength: Double?
}

public enum ImageInspector {
    /// EXIF 时间没有时区，按本地时间解析。
    private static let exifFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }()

    /// 读取元数据并在需要时生成缩略图。整个函数不修改原始文件。
    public static func probe(url: URL, fileSize: Int64, mtime: Date, thumbnailMaxPixel: Int = 512) -> ImageProbe? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        return probe(source: source, identity: url.path,
                     fileSize: fileSize, mtime: mtime, thumbnailMaxPixel: thumbnailMaxPixel)
    }

    /// 从内存里的图片数据读取元数据。照片图库来源没有稳定文件路径，只能走这条路。
    public static func probe(data: Data, identity: String, fileSize: Int64, mtime: Date,
                             thumbnailMaxPixel: Int = 512) -> ImageProbe? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        return probe(source: source, identity: identity,
                     fileSize: fileSize, mtime: mtime, thumbnailMaxPixel: thumbnailMaxPixel)
    }

    /// 文件与内存数据共用的解析主体。`identity` 参与缩略图缓存键的计算。
    private static func probe(source: CGImageSource, identity: String, fileSize: Int64, mtime: Date,
                              thumbnailMaxPixel: Int) -> ImageProbe? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }

        let width = (properties[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let height = (properties[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any]

        var takenAt: Date?
        if let raw = exif?[kCGImagePropertyExifDateTimeOriginal] as? String {
            takenAt = exifFormatter.date(from: raw)
        }
        if takenAt == nil, let raw = exif?[kCGImagePropertyExifDateTimeDigitized] as? String {
            takenAt = exifFormatter.date(from: raw)
        }
        if takenAt == nil, let raw = tiff?[kCGImagePropertyTIFFDateTime] as? String {
            takenAt = exifFormatter.date(from: raw)
        }

        let make = (tiff?[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespaces)
        let model = (tiff?[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespaces)
        let camera: String? = {
            switch (make, model) {
            case let (m?, d?) where !m.isEmpty && !d.isEmpty:
                return d.lowercased().hasPrefix(m.lowercased()) ? d : "\(m) \(d)"
            case let (nil, d?): return d
            case let (m?, nil): return m
            default: return nil
            }
        }()

        let lens = (exif?[kCGImagePropertyExifLensModel] as? String)?.trimmingCharacters(in: .whitespaces)
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first
        let fNumber = positiveDouble(exif?[kCGImagePropertyExifFNumber])
        let focalLength = positiveDouble(exif?[kCGImagePropertyExifFocalLength])
        let latitude = coordinate(gps?[kCGImagePropertyGPSLatitude] as? Double,
                                  ref: gps?[kCGImagePropertyGPSLatitudeRef] as? String,
                                  positive: "N")
        let longitude = coordinate(gps?[kCGImagePropertyGPSLongitude] as? Double,
                                   ref: gps?[kCGImagePropertyGPSLongitudeRef] as? String,
                                   positive: "E")

        let key = thumbnailKey(identity: identity, fileSize: fileSize, mtime: mtime)
        let thumbnailURL = Storage.thumbnailURL(for: key)
        if !FileManager.default.fileExists(atPath: thumbnailURL.path) {
            // 缩略图写失败时不返回探针结果：宁可本次不建记录，下一次扫描再补，
            // 也不能把不存在的 thumbKey 写进库后被指纹判定"未变化"而永远缺图。
            guard writeThumbnail(source: source, to: thumbnailURL, maxPixel: thumbnailMaxPixel) else {
                return nil
            }
        }

        return ImageProbe(width: width, height: height, takenAt: takenAt,
                          camera: camera, lens: (lens?.isEmpty == true ? nil : lens), iso: iso,
                          gpsLat: latitude, gpsLon: longitude, thumbKey: key,
                          fNumber: fNumber, focalLength: focalLength)
    }

    /// 缩略图缓存键。identity 是文件路径或照片图库的稳定标识。
    /// 修改时间用微秒精度：只取整秒时，同一秒内两次不同版本的修改若指纹判为变化、key 却相同，
    /// 会因旧缩略图文件已存在而跳过重写，导致元数据更新了但图还是旧的。
    public static func thumbnailKey(identity: String, fileSize: Int64, mtime: Date) -> String {
        let micros = Int64((mtime.timeIntervalSince1970 * 1_000_000).rounded())
        return Storage.hashKey("\(identity)|\(micros)|\(fileSize)")
    }

    /// 直接写入一张已解码的缩略图。照片图库取不到原图数据时用它兜底。
    @discardableResult
    public static func writeThumbnail(image: CGImage, key: String) -> Bool {
        let url = Storage.thumbnailURL(for: key)
        guard !FileManager.default.fileExists(atPath: url.path) else { return true }
        return writeJPEG(image, to: url)
    }

    /// EXIF 数值常常是 NSNumber，统一转成 Double；0 视为缺失。
    private static func positiveDouble(_ value: Any?) -> Double? {
        let number: Double?
        if let value = value as? Double { number = value }
        else if let value = value as? NSNumber { number = value.doubleValue }
        else { number = nil }
        guard let number, number > 0 else { return nil }
        return number
    }

    private static func coordinate(_ value: Double?, ref: String?, positive: String) -> Double? {
        guard let value else { return nil }
        guard let ref, !ref.isEmpty else { return value }
        return ref.uppercased() == positive ? value : -value
    }

    @discardableResult
    private static func writeThumbnail(source: CGImageSource, to url: URL, maxPixel: Int) -> Bool {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return false }
        return writeJPEG(thumbnail, to: url)
    }

    @discardableResult
    private static func writeJPEG(_ image: CGImage, to url: URL) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination,
                                   image,
                                   [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        let ok = CGImageDestinationFinalize(destination)
        if !ok { try? FileManager.default.removeItem(at: url) }
        return ok
    }
}
