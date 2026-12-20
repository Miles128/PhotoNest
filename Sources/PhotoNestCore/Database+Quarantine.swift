import Foundation
import SQLite3

extension PhotoDatabase {
    // MARK: - 隔离区

    /// 记录一批已移到隔离区的文件。assets 里的记录保留，移回后即可恢复显示。
    public func markQuarantined(_ entries: [QuarantineEntry]) {
        guard !entries.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return }
        var ok = true
        let sql = """
        INSERT OR REPLACE INTO quarantine(asset_id, batch, original_path, quarantine_path, file_size, moved_at)
        VALUES(?1, ?2, ?3, ?4, ?5, ?6);
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK {
            for entry in entries {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, entry.assetID)
                sqlite3_bind_text(stmt, 2, entry.batch, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, entry.originalPath, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 4, entry.quarantinePath, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(stmt, 5, entry.fileSize)
                sqlite3_bind_double(stmt, 6, entry.movedAt.timeIntervalSince1970)
                if sqlite3_step(stmt) != SQLITE_DONE { ok = false; break }
            }
            sqlite3_finalize(stmt)
        } else {
            ok = false
        }
        _ = finishTransaction(ok)
    }

    /// 某一批的隔离记录，按原路径排序，还原时顺序稳定。
    public func quarantineEntries(batch: String) -> [QuarantineEntry] {
        lock.lock(); defer { lock.unlock() }
        var out: [QuarantineEntry] = []
        let sql = """
        SELECT asset_id, batch, original_path, quarantine_path, file_size, moved_at
        FROM quarantine WHERE batch = ?1 ORDER BY original_path;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, batch, -1, SQLITE_TRANSIENT)
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(QuarantineEntry(
                assetID: sqlite3_column_int64(stmt, 0),
                batch: text(stmt, 1) ?? "",
                originalPath: text(stmt, 2) ?? "",
                quarantinePath: text(stmt, 3) ?? "",
                fileSize: sqlite3_column_int64(stmt, 4),
                movedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))))
        }
        return out
    }

    /// 最近一批隔离的概况；没有隔离过时为 nil。
    public func latestQuarantineSummary() -> QuarantineSummary? {
        quarantineBatches().first
    }

    /// 所有仍保留隔离文件的批次，从新到旧。
    public func quarantineBatches() -> [QuarantineSummary] {
        lock.lock(); defer { lock.unlock() }
        var out: [QuarantineSummary] = []
        let sql = """
        SELECT batch, COUNT(*), COALESCE(SUM(file_size), 0), MAX(moved_at)
        FROM quarantine GROUP BY batch ORDER BY MAX(moved_at) DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(QuarantineSummary(batch: text(stmt, 0) ?? "",
                                         count: Int(sqlite3_column_int64(stmt, 1)),
                                         bytes: sqlite3_column_int64(stmt, 2),
                                         movedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))))
        }
        return out
    }

    /// 文件已经移回原位，删掉对应的隔离记录。
    public func clearQuarantine(assetIDs: [Int64]) {
        guard !assetIDs.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return }
        var ok = true
        var index = 0
        let chunk = 400
        while index < assetIDs.count {
            let slice = assetIDs[index..<min(index + chunk, assetIDs.count)]
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, "DELETE FROM quarantine WHERE asset_id IN (\(placeholders));",
                                  -1, &stmt, nil) == SQLITE_OK {
                for (offset, id) in slice.enumerated() {
                    sqlite3_bind_int64(stmt, Int32(offset + 1), id)
                }
                if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                sqlite3_finalize(stmt)
            } else {
                ok = false
            }
            index += chunk
        }
        _ = finishTransaction(ok)
    }
}
