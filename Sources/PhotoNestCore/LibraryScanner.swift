import Foundation

/// 只读扫描器：枚举 → 读元数据 → 生成缩略图 → 写索引 → 清理失效记录。
/// 全程不移动、不改名、不删除任何原始照片。
public final class LibraryScanner: @unchecked Sendable {
    private struct PendingFile: Sendable {
        let url: URL
        let path: String
        let rootID: Int64
        let size: Int64
        let mtime: Date
    }

    private let db: PhotoDatabase
    /// 同时解码的图片数量。Neural Engine 之外的部分是 CPU 解码，4 路足够且不会把机器拖卡。
    private let concurrency: Int

    public init(db: PhotoDatabase, concurrency: Int = 4) {
        self.db = db
        self.concurrency = concurrency
    }

    public func scan(roots: [LibraryRoot],
                     onProgress: @escaping @Sendable (ScanProgress) -> Void,
                     shouldStop: @escaping @Sendable () -> Bool) async {
        let fileManager = FileManager.default
        var pending: [PendingFile] = []
        var pathsByRoot: [Int64: Set<String>] = [:]

        // 阶段零：照片图库来源走 PhotoKit。未授权时它自己会跳过，不会清掉已有记录。
        for root in roots where root.isPhotosLibrary {
            if shouldStop() { return }
            await PhotosScanner(db: db).scan(root: root, onProgress: onProgress, shouldStop: shouldStop)
        }

        // 阶段一：枚举，和已有指纹比对，只留下新增或改动过的文件。
        for root in roots where !root.isPhotosLibrary {
            let result = enumerate(root: root,
                                   fingerprints: db.fingerprints(forRoot: root.id),
                                   onProgress: onProgress,
                                   shouldStop: shouldStop)
            if shouldStop() { return }
            pending.append(contentsOf: result.files)
            // 只有枚举完整成功时才允许按"没看见"清理，否则拔盘会误删整库记录。
            if result.complete {
                pathsByRoot[root.id] = result.seen
            }
        }

        // 阶段二：读取元数据并补缩略图，分批并发。
        var processed = 0
        var added = 0
        let total = pending.count
        onProgress(ScanProgress(phase: .indexing, scanned: 0, total: total))

        while processed < total {
            if shouldStop() { return }
            let end = min(processed + concurrency, total)
            let slice = pending[processed..<end]
            let records = await withTaskGroup(of: AssetRecord?.self) { group -> [AssetRecord] in
                for file in slice {
                    group.addTask {
                        guard let probe = ImageInspector.probe(url: file.url,
                                                               fileSize: file.size,
                                                               mtime: file.mtime)
                        else { return nil }
                        return AssetRecord(path: file.path,
                                           rootID: file.rootID,
                                           fileSize: file.size,
                                           mtime: file.mtime,
                                           width: probe.width,
                                           height: probe.height,
                                           takenAt: probe.takenAt,
                                           camera: probe.camera,
                                           lens: probe.lens,
                                           iso: probe.iso,
                                           gpsLat: probe.gpsLat,
                                           gpsLon: probe.gpsLon,
                                           thumbKey: probe.thumbKey,
                                           fNumber: probe.fNumber,
                                           focalLength: probe.focalLength)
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
                try? fileManager.removeItem(at: Storage.thumbnailURL(for: key))
            }
            added += records.count
            processed = end
            onProgress(ScanProgress(phase: .indexing, scanned: processed, total: total, added: added))
        }

        // 阶段三：清理已经不存在的文件记录。
        var removed = 0
        for root in roots {
            guard let seen = pathsByRoot[root.id] else { continue }
            let stale = db.assetPaths(forRoot: root.id).filter { !seen.contains($0.path) }
            guard !stale.isEmpty else { continue }
            let maskKeys = db.editMaskKeys(forAssetIDs: stale.map(\.id))
            db.deleteAssets(ids: stale.map(\.id))
            for item in stale {
                try? fileManager.removeItem(at: Storage.thumbnailURL(for: item.thumbKey))
            }
            for key in maskKeys {
                Storage.removeMask(key: key)
                EditEngine.loadMaskCacheEvict(key: key)
            }
            removed += stale.count
        }

        onProgress(ScanProgress(phase: .finished, scanned: total, total: total, added: added, removed: removed))
    }

    /// 同步枚举一个根目录。抽成非 async 函数，避免在异步上下文里迭代 NSEnumerator。
    /// `complete` 为 false 表示目录打不开（比如外接盘没挂载），此时不能据此清理旧记录。
    private func enumerate(root: LibraryRoot,
                           fingerprints: [String: (size: Int64, mtime: Double)],
                           onProgress: (ScanProgress) -> Void,
                           shouldStop: () -> Bool) -> (files: [PendingFile], seen: Set<String>, complete: Bool) {
        var files: [PendingFile] = []
        var seen = Set<String>()
        var complete = true
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        // 枚举出错（子目录打不开、拔盘、权限变化）时把 complete 置 false，
        // 否则「没看见」会被误当成「已删除」，清理阶段会误删整段索引。
        guard let enumerator = FileManager.default.enumerator(
            at: root.url,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in
                complete = false
                return true
            })
        else { return ([], [], false) }

        var discovered = 0
        for case let fileURL as URL in enumerator {
            if shouldStop() { break }
            guard SupportedMedia.imageExtensions.contains(fileURL.pathExtension.lowercased()) else { continue }
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else {
                // 这一条读不到属性，就无法保证它只是被跳过而不是已消失。
                complete = false
                continue
            }

            let path = fileURL.standardizedFileURL.path
            seen.insert(path)
            discovered += 1

            let size = Int64(values.fileSize ?? 0)
            let mtime = values.contentModificationDate ?? .distantPast
            if let existing = fingerprints[path],
               existing.size == size,
               abs(existing.mtime - mtime.timeIntervalSince1970) < 0.5 {
                continue
            }
            files.append(PendingFile(url: fileURL, path: path, rootID: root.id, size: size, mtime: mtime))
            if discovered % 40 == 0 {
                onProgress(ScanProgress(phase: .enumerating, scanned: discovered))
            }
        }
        onProgress(ScanProgress(phase: .enumerating, scanned: discovered))
        return (files, seen, complete)
    }
}
