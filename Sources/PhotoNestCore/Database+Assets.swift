import Foundation
import SQLite3

extension PhotoDatabase {
    // MARK: - Assets

    // AI 结果按 kind 预连接：每种 kind 在 asset_ai 里至多一行（主键 asset_id + kind），
    // 比在 SELECT 里为每行跑 9 个相关子查询省掉大量重复扫描。
    private static let assetColumns = """
    assets.id, assets.path, assets.file_name, assets.file_size, assets.mtime, assets.width, assets.height,
    assets.taken_at, assets.camera, assets.lens, assets.iso, assets.gps_lat, assets.gps_lon, assets.thumb_key,
    assets.f_number, assets.focal_length, assets.rating, assets.source, assets.photo_id, assets.favorite,
    (SELECT group_concat(al.name, char(31)) FROM album_assets aa JOIN albums al ON al.id = aa.album_id
     WHERE aa.asset_path = assets.path),
    ai_ocr.payload,
    ai_ocr.asset_id,
    ai_cls.payload,
    ai_aes.payload,
    ai_face.payload,
    ai_cls.asset_id,
    ai_quality.payload,
    ai_caption.payload
    """

    private static let assetAIJoins = """
    LEFT JOIN asset_ai ai_ocr ON ai_ocr.asset_id = assets.id
        AND ai_ocr.kind = '\(AIKind.ocr.rawValue)' AND ai_ocr.version = \(AIKind.ocr.version)
    LEFT JOIN asset_ai ai_cls ON ai_cls.asset_id = assets.id
        AND ai_cls.kind = '\(AIKind.classify.rawValue)' AND ai_cls.version = \(AIKind.classify.version)
    LEFT JOIN asset_ai ai_aes ON ai_aes.asset_id = assets.id
        AND ai_aes.kind = '\(AIKind.aesthetics.rawValue)' AND ai_aes.version = \(AIKind.aesthetics.version)
    LEFT JOIN asset_ai ai_face ON ai_face.asset_id = assets.id
        AND ai_face.kind = '\(AIKind.faces.rawValue)' AND ai_face.version = \(AIKind.faces.version)
    LEFT JOIN asset_ai ai_quality ON ai_quality.asset_id = assets.id
        AND ai_quality.kind = '\(AIKind.quality.rawValue)' AND ai_quality.version = \(AIKind.quality.version)
    LEFT JOIN asset_ai ai_caption ON ai_caption.asset_id = assets.id
        AND ai_caption.kind = '\(AIKind.caption.rawValue)' AND ai_caption.version = \(AIKind.caption.version)
    """

    public func assets() -> [PhotoAsset] {
        lock.lock(); defer { lock.unlock() }
        let sql = """
        SELECT \(Self.assetColumns) FROM assets
        \(Self.assetAIJoins)
        WHERE assets.id NOT IN (SELECT asset_id FROM quarantine)
        ORDER BY COALESCE(assets.taken_at, assets.mtime) DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [PhotoAsset] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(asset(from: stmt))
        }
        return out
    }

    /// 当前可见（未被隔离）的照片数，口径与 `assets()` 一致。
    public func assetCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        let sql = "SELECT COUNT(*) FROM assets WHERE id NOT IN (SELECT asset_id FROM quarantine);"
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    /// 已索引文件的 (大小, 修改时间)，用于跳过未变化的文件。
    public func fingerprints(forRoot rootID: Int64) -> [String: (size: Int64, mtime: Double)] {
        lock.lock(); defer { lock.unlock() }
        var out: [String: (size: Int64, mtime: Double)] = [:]
        var stmt: OpaquePointer?
        let sql = "SELECT path, file_size, mtime FROM assets WHERE root_id = ?1;"
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, rootID)
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let path = text(stmt, 0) else { continue }
            out[path] = (sqlite3_column_int64(stmt, 1), sqlite3_column_double(stmt, 2))
        }
        return out
    }

    /// 批量写入（单事务）。返回被本次覆盖掉的旧缩略图键，供调用方清理孤儿缓存文件。
    @discardableResult
    public func upsert(_ records: [AssetRecord]) -> [String] {
        guard !records.isEmpty else { return [] }
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return [] }
        var ok = true
        var replacedThumbKeys: [String] = []
        var lookupStmt: OpaquePointer?
        let lookupSQL = "SELECT thumb_key FROM assets WHERE path = ?1;"
        let lookupReady = sqlite3_prepare_v2(handle, lookupSQL, -1, &lookupStmt, nil) == SQLITE_OK
        defer { sqlite3_finalize(lookupStmt) }
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO assets(path, root_id, file_name, file_size, mtime, width, height,
                           taken_at, camera, lens, iso, gps_lat, gps_lon, thumb_key,
                           f_number, focal_length, source, photo_id, favorite)
        VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19)
        ON CONFLICT(path) DO UPDATE SET
            root_id = CASE WHEN EXISTS(SELECT 1 FROM roots WHERE roots.id = assets.root_id)
                            THEN assets.root_id ELSE excluded.root_id END,
            file_name = excluded.file_name,
            file_size = excluded.file_size,
            mtime = excluded.mtime,
            width = excluded.width,
            height = excluded.height,
            taken_at = excluded.taken_at,
            camera = excluded.camera,
            lens = excluded.lens,
            iso = excluded.iso,
            gps_lat = excluded.gps_lat,
            gps_lon = excluded.gps_lon,
            thumb_key = excluded.thumb_key,
            f_number = excluded.f_number,
            focal_length = excluded.focal_length,
            source = excluded.source,
            photo_id = excluded.photo_id,
            favorite = excluded.favorite;
        """
        if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK {
            for record in records {
                if lookupReady {
                    sqlite3_reset(lookupStmt)
                    sqlite3_clear_bindings(lookupStmt)
                    sqlite3_bind_text(lookupStmt, 1, record.path, -1, SQLITE_TRANSIENT)
                    if sqlite3_step(lookupStmt) == SQLITE_ROW,
                       let oldKey = text(lookupStmt, 0), !oldKey.isEmpty, oldKey != record.thumbKey {
                        replacedThumbKeys.append(oldKey)
                    }
                }
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, record.path, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(stmt, 2, record.rootID)
                sqlite3_bind_text(stmt, 3, record.fileName ?? (record.path as NSString).lastPathComponent, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(stmt, 4, record.fileSize)
                sqlite3_bind_double(stmt, 5, record.mtime.timeIntervalSince1970)
                sqlite3_bind_int(stmt, 6, Int32(record.width))
                sqlite3_bind_int(stmt, 7, Int32(record.height))
                bindDouble(stmt, 8, record.takenAt?.timeIntervalSince1970)
                bindText(stmt, 9, record.camera)
                bindText(stmt, 10, record.lens)
                if let iso = record.iso { sqlite3_bind_int(stmt, 11, Int32(iso)) } else { sqlite3_bind_null(stmt, 11) }
                bindDouble(stmt, 12, record.gpsLat)
                bindDouble(stmt, 13, record.gpsLon)
                sqlite3_bind_text(stmt, 14, record.thumbKey, -1, SQLITE_TRANSIENT)
                bindDouble(stmt, 15, record.fNumber)
                bindDouble(stmt, 16, record.focalLength)
                sqlite3_bind_text(stmt, 17, record.source.rawValue, -1, SQLITE_TRANSIENT)
                bindText(stmt, 18, record.photoID)
                sqlite3_bind_int(stmt, 19, record.favorite ? 1 : 0)
                if sqlite3_step(stmt) != SQLITE_DONE { ok = false; break }
            }
            sqlite3_finalize(stmt)
        } else {
            ok = false
        }
        return finishTransaction(ok) ? replacedThumbKeys : []
    }

    /// 删除某根目录下已不存在的文件（按 id 分块，避免超长 IN 子句）。
    public func deleteAssets(ids: [Int64]) {
        guard !ids.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return }
        var ok = true
        let faceKeys = faceKeysLocked(sortedIDs: ids)
        var index = 0
        let chunk = 400
        while index < ids.count {
            let slice = ids[index..<min(index + chunk, ids.count)]
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            // 相册成员按资产路径关联，删照片时先清掉，避免相册里残留幽灵照片直到下次扫描重建。
            var albumStmt: OpaquePointer?
            if sqlite3_prepare_v2(handle,
                                  "DELETE FROM album_assets WHERE asset_path IN (SELECT path FROM assets WHERE id IN (\(placeholders)));",
                                  -1, &albumStmt, nil) == SQLITE_OK {
                for (offset, id) in slice.enumerated() {
                    sqlite3_bind_int64(albumStmt, Int32(offset + 1), id)
                }
                if sqlite3_step(albumStmt) != SQLITE_DONE { ok = false }
                sqlite3_finalize(albumStmt)
            } else {
                ok = false
            }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, "DELETE FROM assets WHERE id IN (\(placeholders));", -1, &stmt, nil) == SQLITE_OK {
                for (offset, id) in slice.enumerated() {
                    sqlite3_bind_int64(stmt, Int32(offset + 1), id)
                }
                if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                sqlite3_finalize(stmt)
            } else {
                ok = false
            }
            for table in Self.assetChildTables {
                if !deleteRowsLocked(table, assetIDs: Array(slice)) { ok = false }
            }
            index += chunk
        }
        // 照片没了，所属人物可能已经没有任何脸，顺手清掉空人物。
        if (try? execute("""
        DELETE FROM people WHERE id NOT IN
            (SELECT DISTINCT person_id FROM asset_face WHERE person_id IS NOT NULL);
        """)) == nil { ok = false }
        let committed = finishTransaction(ok)
        if committed { removeFaceThumbnails(faceKeys) }
    }

    /// 某来源下的资产清单。默认跳过已隔离记录，避免扫描清理把隔离照片当“磁盘上已删除”删掉。
    public func assetPaths(forRoot rootID: Int64,
                           includingQuarantined: Bool = false) -> [(id: Int64, path: String, thumbKey: String)] {
        lock.lock(); defer { lock.unlock() }
        var out: [(Int64, String, String)] = []
        var stmt: OpaquePointer?
        let quarantineClause = includingQuarantined ? "" : " AND id NOT IN (SELECT asset_id FROM quarantine)"
        let sql = "SELECT id, path, thumb_key FROM assets WHERE root_id = ?1\(quarantineClause);"
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, rootID)
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((sqlite3_column_int64(stmt, 0), text(stmt, 1) ?? "", text(stmt, 2) ?? ""))
        }
        return out
    }
}
