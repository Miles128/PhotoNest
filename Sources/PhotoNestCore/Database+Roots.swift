import Foundation
import SQLite3

extension PhotoDatabase {
    // MARK: - Roots

    public func roots() -> [LibraryRoot] {
        lock.lock(); defer { lock.unlock() }
        var out: [LibraryRoot] = []
        let sql = "SELECT id, path FROM roots ORDER BY added_at ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(LibraryRoot(id: sqlite3_column_int64(stmt, 0), path: text(stmt, 1) ?? ""))
        }
        return out
    }

    @discardableResult
    public func addRoot(path: String) -> LibraryRoot? {
        lock.lock(); defer { lock.unlock() }
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        let sql = "INSERT OR IGNORE INTO roots(path, added_at) VALUES(?1, ?2);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, normalized, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        guard ok else { return nil }
        return rootsLocked().first { $0.path == normalized }
    }

    /// 注册系统照片图库来源。占位路径不做文件系统标准化，它只是一个稳定标识。
    @discardableResult
    public func addPhotosRoot() -> LibraryRoot? {
        lock.lock(); defer { lock.unlock() }
        let sql = "INSERT OR IGNORE INTO roots(path, added_at) VALUES(?1, ?2);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, LibraryRoot.photosLibraryPath, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        guard ok else { return nil }
        return rootsLocked().first(where: \.isPhotosLibrary)
    }

    @discardableResult
    public func removeRoot(id: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return false }
        var stmt: OpaquePointer?
        var ids: [Int64] = []
        var ok = true
        var rootPath: String?
        if sqlite3_prepare_v2(handle, "SELECT path FROM roots WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int64(stmt, 1, id)
            if sqlite3_step(stmt) == SQLITE_ROW { rootPath = text(stmt, 0) }
            sqlite3_finalize(stmt)
        }
        if sqlite3_prepare_v2(handle, "SELECT id FROM assets WHERE root_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int64(stmt, 1, id)
            while sqlite3_step(stmt) == SQLITE_ROW {
                ids.append(sqlite3_column_int64(stmt, 0))
            }
            sqlite3_finalize(stmt)
        } else {
            ok = false
        }
        let faceKeys = faceKeysLocked(sortedIDs: ids)
        for table in Self.assetChildTables {
            if !deleteRowsLocked(table, assetIDs: ids) { ok = false }
        }
        if sqlite3_prepare_v2(handle, "DELETE FROM assets WHERE root_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int64(stmt, 1, id)
            if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
            sqlite3_finalize(stmt)
        } else {
            ok = false
        }
        if sqlite3_prepare_v2(handle, "DELETE FROM roots WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int64(stmt, 1, id)
            if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
            sqlite3_finalize(stmt)
        } else {
            ok = false
        }
        // 移除照片图库来源时，派生出来的相册归属也一并清掉。
        if rootPath == LibraryRoot.photosLibraryPath {
            if (try? execute("DELETE FROM album_assets;")) == nil { ok = false }
            if (try? execute("DELETE FROM albums;")) == nil { ok = false }
        }
        let committed = finishTransaction(ok)
        if committed { removeFaceThumbnails(faceKeys) }
        return committed
    }

    private func rootsLocked() -> [LibraryRoot] {
        var out: [LibraryRoot] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT id, path FROM roots ORDER BY added_at ASC;", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(LibraryRoot(id: sqlite3_column_int64(stmt, 0), path: text(stmt, 1) ?? ""))
        }
        return out
    }
}
