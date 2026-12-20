import Foundation
import Photos
import AppKit

/// 照片图库的授权状态。界面层不直接依赖 Photos 框架。
public enum PhotosAccess: Sendable, Equatable {
    case notDetermined
    case authorized
    case limited
    case denied
    case restricted

    public var canRead: Bool { self == .authorized || self == .limited }
}

/// 一次从系统照片图库删除的结果。
public struct PhotosDeleteOutcome: Sendable, Equatable {
    /// 已从图库删除的数量（含索引里有、图库里已经不存在的）。
    public let deleted: Int
    /// 删除失败的数量（无权限、系统拒绝、受限授权范围外等）。
    public let failed: Int
    /// 失败原因，界面直接展示给用户；成功时为空。
    public let errorText: String?
    /// 确认已不在图库里的标识；调用方只清理这些标识对应的索引，受限授权下不能清范围外的。
    public let removedIdentifiers: [String]

    public init(deleted: Int, failed: Int, errorText: String? = nil,
                removedIdentifiers: [String] = []) {
        self.deleted = deleted
        self.failed = failed
        self.errorText = errorText
        self.removedIdentifiers = removedIdentifiers
    }
}

/// 系统「照片」图库（PhotoKit）来源的扫描器。
///
/// 与文件扫描器共用索引表，但身份、增量和清理都基于 `localIdentifier`：
/// 照片没有稳定文件路径，原件可能只存在 iCloud，所以不能用文件指纹那套逻辑。
/// 扫描全程只读；删除只通过 `deleteAssets` 单独发起，且只在用户明确勾选后调用。
public final class PhotosScanner: @unchecked Sendable {
    private struct Pending: Sendable {
        let identifier: String
        let path: String
        let mtime: Date
        let width: Int
        let height: Int
        let takenAt: Date?
        let latitude: Double?
        let longitude: Double?
        let favorite: Bool
    }

    private let db: PhotoDatabase
    private let concurrency: Int
    private let thumbnailMaxPixel: Int

    /// 取原图数据要等 iCloud 下载，并发开太大容易把网络和内存一起拖住。
    public init(db: PhotoDatabase, concurrency: Int = 3, thumbnailMaxPixel: Int = 512) {
        self.db = db
        self.concurrency = concurrency
        self.thumbnailMaxPixel = thumbnailMaxPixel
    }

    // MARK: - 授权

    public static func authorizationStatus() -> PhotosAccess {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: return .authorized
        case .limited: return .limited
        case .denied: return .denied
        case .restricted: return .restricted
        default: return .notDetermined
        }
    }

    /// 只在用户主动点击导入时调用，避免扫描器在无界面场景里弹授权框。
    /// PhotoKit 没有只读权限级别，读图库也必须申请 `.readWrite`；我们只调用读接口。
    public static func requestAuthorization() async -> PhotosAccess {
        let status: PHAuthorizationStatus = await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                continuation.resume(returning: status)
            }
        }
        switch status {
        case .authorized: return .authorized
        case .limited: return .limited
        case .denied: return .denied
        case .restricted: return .restricted
        default: return .notDetermined
        }
    }

    // MARK: - 删除

    /// 取图库资产时统一带上「已隐藏」：用户在照片 App 里隐藏的照片仍应被索引和删除。
    private static func fetchOptions() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        return options
    }

    /// 从系统照片图库删除照片。删除会同步到同一 Apple ID 的其他设备，
    /// 照片先进「最近删除」，30 天后才彻底消失。
    public static func deleteAssets(identifiers: [String]) async -> PhotosDeleteOutcome {
        let unique = Array(Set(identifiers))
        guard !unique.isEmpty else { return PhotosDeleteOutcome(deleted: 0, failed: 0) }
        let status = authorizationStatus()
        guard status.canRead else {
            return PhotosDeleteOutcome(deleted: 0,
                                       failed: unique.count,
                                       errorText: "没有照片图库的修改权限，请到「系统设置 → 隐私与安全性 → 照片」里允许 PhotoNest 访问")
        }
        let limited = status == .limited

        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: unique, options: fetchOptions())
        var fetchedIDs = Set<String>()
        fetched.enumerateObjects { asset, _, _ in
            fetchedIDs.insert(asset.localIdentifier)
        }
        let missing = unique.filter { !fetchedIDs.contains($0) }
        // 完全授权下没取到说明照片确实已不在图库（可能已在别的设备删掉）；
        // 受限授权下没取到也可能只是不在勾选范围内，绝不能当删除成功，更不能清索引。
        let alreadyGone = limited ? [] : missing
        let limitedScopeNote = limited && !missing.isEmpty
            ? "有 \(missing.count) 张照片不在当前受限授权的范围内，未执行删除"
            : nil

        guard fetched.count > 0 else {
            if limited, !missing.isEmpty {
                return PhotosDeleteOutcome(deleted: 0, failed: unique.count,
                                           errorText: limitedScopeNote,
                                           removedIdentifiers: [])
            }
            return PhotosDeleteOutcome(deleted: alreadyGone.count, failed: 0,
                                       removedIdentifiers: alreadyGone)
        }

        let result: (success: Bool, error: String?) = await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(fetched)
            } completionHandler: { success, error in
                continuation.resume(returning: (success, error?.localizedDescription))
            }
        }
        let removed = Array(fetchedIDs) + alreadyGone
        if result.success {
            let failed = unique.count - removed.count
            return PhotosDeleteOutcome(deleted: removed.count,
                                       failed: failed,
                                       errorText: failed > 0 ? limitedScopeNote : nil,
                                       removedIdentifiers: removed)
        }
        let failed = fetched.count + (limited ? missing.count : 0)
        return PhotosDeleteOutcome(deleted: alreadyGone.count,
                                   failed: failed,
                                   errorText: result.error ?? limitedScopeNote,
                                   removedIdentifiers: alreadyGone)
    }

    // MARK: - 扫描

    public func scan(root: LibraryRoot,
                     onProgress: @escaping @Sendable (ScanProgress) -> Void,
                     shouldStop: @escaping @Sendable () -> Bool) async {
        // 未授权时什么都不做：既不能新增，也绝不能把已有的照片记录当成"已删除"清掉。
        let access = Self.authorizationStatus()
        guard access.canRead else { return }
        // 只有完全授权时「没被枚举到」才等于「图库里已不存在」；
        // 受限授权只返回勾选子集，不能据此清理索引、覆盖相册，否则会误删整库数据。
        let canPrune = access == .authorized

        let fetched = PHAsset.fetchAssets(with: .image, options: Self.fetchOptions())
        onProgress(ScanProgress(phase: .enumerating, scanned: fetched.count))

        // 阶段一：枚举并和已有指纹比对，只留下新增或改动过的照片。
        let fingerprints = db.fingerprints(forRoot: root.id)
        var pending: [Pending] = []
        var seen = Set<String>()
        fetched.enumerateObjects { asset, _, stop in
            let path = PhotoAsset.photosPath(for: asset.localIdentifier)
            seen.insert(path)
            if shouldStop() {
                stop.pointee = true
                return
            }

            let mtime = asset.modificationDate ?? asset.creationDate ?? Date(timeIntervalSince1970: 0)
            // 文件来源有大小可比；照片图库拿不到原始字节数，所以只比修改时间。
            if let existing = fingerprints[path],
               existing.size > 0,
               abs(existing.mtime - mtime.timeIntervalSince1970) < 0.5 {
                return
            }
            pending.append(Pending(identifier: asset.localIdentifier,
                                   path: path,
                                   mtime: mtime,
                                   width: asset.pixelWidth,
                                   height: asset.pixelHeight,
                                   takenAt: asset.creationDate,
                                   latitude: asset.location?.coordinate.latitude,
                                   longitude: asset.location?.coordinate.longitude,
                                   favorite: asset.isFavorite))
        }

        // 阶段二：逐张取原图数据，解析 EXIF 并落缩略图。取不到数据的跳过，下次再试。
        let total = pending.count
        let rootID = root.id
        let maxPixel = thumbnailMaxPixel
        var processed = 0
        var added = 0
        onProgress(ScanProgress(phase: .indexing, scanned: 0, total: total))

        while processed < total {
            if shouldStop() { return }
            let end = min(processed + concurrency, total)
            let slice = Array(pending[processed..<end])

            let records = await withTaskGroup(of: AssetRecord?.self) { group -> [AssetRecord] in
                for item in slice {
                    group.addTask {
                        await Self.record(for: item, rootID: rootID, maxPixel: maxPixel)
                    }
                }
                var collected: [AssetRecord] = []
                for await record in group {
                    if let record { collected.append(record) }
                }
                return collected
            }

            let replacedThumbKeys = db.upsert(records)
            for key in replacedThumbKeys {
                try? FileManager.default.removeItem(at: Storage.thumbnailURL(for: key))
            }
            added += records.count
            processed = end
            onProgress(ScanProgress(phase: .indexing, scanned: processed, total: total, added: added))
        }

        // 阶段三：图库里已经不存在的照片，删掉索引与缩略图。
        // 只在完全授权下清理：受限授权看到的只是勾选子集；完全授权下 fetch 为空就是图库真的空了。
        if canPrune {
            let stale = db.assetPaths(forRoot: rootID).filter { !seen.contains($0.path) }
            if !stale.isEmpty {
                let maskKeys = db.editMaskKeys(forAssetIDs: stale.map(\.id))
                db.deleteAssets(ids: stale.map(\.id))
                for item in stale {
                    try? FileManager.default.removeItem(at: Storage.thumbnailURL(for: item.thumbKey))
                }
                for key in maskKeys {
                    Storage.removeMask(key: key)
                    EditEngine.loadMaskCacheEvict(key: key)
                }
            }
            // 阶段四：相册归属。独立的派生数据，每次整体重建。
            if !shouldStop() {
                db.replaceAlbums(Self.albumSnapshots(shouldStop: shouldStop))
            }
        }

        onProgress(ScanProgress(phase: .finished, scanned: total, total: total, added: added))
    }

    /// 只取用户自己建的相册（`.albumRegular`）。智能相册能由其他字段表达，共享相册不属于本机图库。
    private static func albumSnapshots(shouldStop: @escaping () -> Bool) -> [AlbumSnapshot] {
        var snapshots: [AlbumSnapshot] = []
        let collections = PHAssetCollection.fetchAssetCollections(with: .album,
                                                                  subtype: .albumRegular,
                                                                  options: nil)
        collections.enumerateObjects { collection, _, stop in
            if shouldStop() {
                stop.pointee = true
                return
            }
            guard let title = collection.localizedTitle, !title.isEmpty else { return }
            var paths: [String] = []
            PHAsset.fetchAssets(in: collection, options: Self.fetchOptions()).enumerateObjects { asset, _, innerStop in
                if shouldStop() {
                    innerStop.pointee = true
                    return
                }
                paths.append(PhotoAsset.photosPath(for: asset.localIdentifier))
            }
            snapshots.append(AlbumSnapshot(collectionID: collection.localIdentifier,
                                           name: title,
                                           assetPaths: paths))
        }
        return snapshots
    }

    // MARK: - 单张处理

    private static func record(for item: Pending, rootID: Int64, maxPixel: Int) async -> AssetRecord? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [item.identifier],
                                              options: fetchOptions()).firstObject
        else { return nil }

        let fileName = PHAssetResource.assetResources(for: asset).first?.originalFilename

        if let data = await imageData(for: asset),
           let probe = ImageInspector.probe(data: data,
                                            identity: item.path,
                                            fileSize: Int64(data.count),
                                            mtime: item.mtime,
                                            thumbnailMaxPixel: maxPixel) {
            return AssetRecord(path: item.path,
                               rootID: rootID,
                               fileSize: Int64(data.count),
                               mtime: item.mtime,
                               width: probe.width > 0 ? probe.width : item.width,
                               height: probe.height > 0 ? probe.height : item.height,
                               takenAt: probe.takenAt ?? item.takenAt,
                               camera: probe.camera,
                               lens: probe.lens,
                               iso: probe.iso,
                               gpsLat: probe.gpsLat ?? item.latitude,
                               gpsLon: probe.gpsLon ?? item.longitude,
                               thumbKey: probe.thumbKey,
                               fNumber: probe.fNumber,
                               focalLength: probe.focalLength,
                               fileName: fileName,
                               source: .photos,
                               photoID: item.identifier,
                               favorite: item.favorite)
        }

        // 原件暂时取不到（离线 / iCloud 未登录 / 空间不足）：用图库本地已有的缩略图占位，
        // 基础信息先入库，原件补齐后下次扫描会覆盖。fileSize 记 0，表示"元数据待补"。
        guard let image = await previewImage(for: asset, maxPixel: maxPixel) else { return nil }
        let key = ImageInspector.thumbnailKey(identity: item.path, fileSize: 0, mtime: item.mtime)
        guard ImageInspector.writeThumbnail(image: image, key: key) else { return nil }
        return AssetRecord(path: item.path,
                           rootID: rootID,
                           fileSize: 0,
                           mtime: item.mtime,
                           width: item.width,
                           height: item.height,
                           takenAt: item.takenAt,
                           camera: nil,
                           lens: nil,
                           iso: nil,
                           gpsLat: item.latitude,
                           gpsLon: item.longitude,
                           thumbKey: key,
                           fileName: fileName,
                           source: .photos,
                           photoID: item.identifier,
                           favorite: item.favorite)
    }

    /// 取本机已有的原图数据。默认不触发 iCloud 下载：扫描只是一次只读索引，
    /// 不应该因为整库有云上照片就拉下几百 GB；原件不在本地时退回缩略图占位。
    private static func imageData(for asset: PHAsset) async -> Data? {
        await withCheckedContinuation { continuation in
            let ticket = OnceTicket()
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = false
            options.version = .current
            options.resizeMode = .none
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                guard ticket.claim() else { return }
                continuation.resume(returning: data)
            }
        }
    }

    /// 人脸分析专用：按标识取本机已有版本的大图，不触发 iCloud 下载。
    /// 索引里的 512px 缩略图看不清小脸，直接用会让特征向量变成噪音。
    static func localPreview(identifier: String, maxPixel: Int) async -> CGImage? {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: fetchOptions())
        guard let asset = fetched.firstObject else { return nil }
        return await previewImage(for: asset, maxPixel: maxPixel)
    }

    /// 只用本地已有的版本生成一张小图，不触发 iCloud 下载。
    private static func previewImage(for asset: PHAsset, maxPixel: Int) async -> CGImage? {
        let image: NSImage? = await withCheckedContinuation { continuation in
            let ticket = OnceTicket()
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = false
            options.resizeMode = .fast
            let size = CGSize(width: maxPixel, height: maxPixel)
            PHImageManager.default().requestImage(for: asset, targetSize: size,
                                                  contentMode: .aspectFill, options: options) { image, _ in
                guard ticket.claim() else { return }
                continuation.resume(returning: image)
            }
        }
        guard let image else { return nil }
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }
}
