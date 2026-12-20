import Foundation
import SQLite3

extension PhotoDatabase {
    // MARK: - Tags

    public func tags() -> [PhotoTag] {
        lock.lock(); defer { lock.unlock() }
        return tagsLocked()
    }

    /// 每个标签下的照片数。
    public func tagCounts() -> [Int64: Int] {
        lock.lock(); defer { lock.unlock() }
        var out: [Int64: Int] = [:]
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT tag_id, COUNT(*) FROM asset_tag GROUP BY tag_id;", -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out[sqlite3_column_int64(stmt, 0)] = Int(sqlite3_column_int64(stmt, 1))
        }
        return out
    }

    /// 全部归属关系：asset_id → tag_id 集合。照片量级下一次性载入最省事。
    public func tagAssignments() -> [Int64: Set<Int64>] {
        lock.lock(); defer { lock.unlock() }
        var out: [Int64: Set<Int64>] = [:]
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT asset_id, tag_id FROM asset_tag;", -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out[sqlite3_column_int64(stmt, 0), default: []].insert(sqlite3_column_int64(stmt, 1))
        }
        return out
    }

    /// 按名称取标签，不存在时自动创建，颜色按调色板顺序分配。
    @discardableResult
    public func createTag(named name: String) -> PhotoTag? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let tagID = tagIDLocked(named: trimmed) else { return nil }
        return tagsLocked().first { $0.id == tagID }
    }

    func tagsLocked() -> [PhotoTag] {
        var out: [PhotoTag] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT id, name, color FROM tags ORDER BY name COLLATE NOCASE;", -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(PhotoTag(id: sqlite3_column_int64(stmt, 0),
                                name: text(stmt, 1) ?? "",
                                color: text(stmt, 2) ?? "gray"))
        }
        return out
    }

    /// 取标签 id；没有就新建。调用方必须已持锁。
    func tagIDLocked(named name: String) -> Int64? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "SELECT id FROM tags WHERE name = ?1 COLLATE NOCASE;", -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, trimmed, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) == SQLITE_ROW {
                return sqlite3_column_int64(stmt, 0)
            }
        }

        let color = PhotoTag.palette[tagsLocked().count % PhotoTag.palette.count]
        if sqlite3_prepare_v2(handle,
                              "INSERT INTO tags(name, color, created_at) VALUES(?1, ?2, ?3);",
                              -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, trimmed, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, color, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
            let ok = sqlite3_step(stmt) == SQLITE_DONE
            sqlite3_finalize(stmt)
            if ok { return sqlite3_last_insert_rowid(handle) }
        }
        return nil
    }

    /// 给单张照片加标签。手动标签会把手动标记提升为 manual，之后重跑规则不会把它删掉。
    public func assignTag(_ tagID: Int64, toAsset assetID: Int64,
                          source: TagSource, ruleID: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        let sql: String
        if source == .manual {
            sql = """
            INSERT INTO asset_tag(asset_id, tag_id, source, rule_id) VALUES(?1, ?2, 'manual', NULL)
            ON CONFLICT(asset_id, tag_id) DO UPDATE SET source = 'manual', rule_id = NULL;
            """
        } else {
            sql = "INSERT OR IGNORE INTO asset_tag(asset_id, tag_id, source, rule_id) VALUES(?1, ?2, 'rule', ?3);"
        }
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_int64(stmt, 1, assetID)
        sqlite3_bind_int64(stmt, 2, tagID)
        if source == .rule {
            bindText(stmt, 3, ruleID)
        }
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    public func unassignTag(_ tagID: Int64, fromAsset assetID: Int64) {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "DELETE FROM asset_tag WHERE asset_id = ?1 AND tag_id = ?2;", -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_int64(stmt, 1, assetID)
        sqlite3_bind_int64(stmt, 2, tagID)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    /// 删除标签本身以及它的所有归属关系，并清掉智能相册里对它的引用。
    @discardableResult
    public func deleteTag(id: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return false }
        var ok = true
        do {
            try execute("DELETE FROM asset_tag WHERE tag_id = \(id);")
            try execute("DELETE FROM asset_tag_rule WHERE tag_id = \(id);")
            try execute("DELETE FROM tags WHERE id = \(id);")
        } catch {
            ok = false
        }
        // 智能相册存的是标签 id；不清理的话已删标签会变成永远无法满足的幽灵条件。
        var albums: [(id: Int64, query: SmartAlbumQuery)] = []
        var stmt: OpaquePointer?
        let decoder = JSONDecoder()
        if sqlite3_prepare_v2(handle, "SELECT id, query_json FROM smart_albums;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let json = text(stmt, 1), let data = json.data(using: .utf8),
                      let query = try? decoder.decode(SmartAlbumQuery.self, from: data) else { continue }
                if query.tagIDs.contains(id) {
                    albums.append((sqlite3_column_int64(stmt, 0), query))
                }
            }
        }
        sqlite3_finalize(stmt)
        let encoder = JSONEncoder()
        for item in albums {
            var query = item.query
            query.tagIDs.removeAll { $0 == id }
            guard let data = try? encoder.encode(query),
                  let json = String(data: data, encoding: .utf8) else { ok = false; continue }
            var update: OpaquePointer?
            if sqlite3_prepare_v2(handle, "UPDATE smart_albums SET query_json = ?1 WHERE id = ?2;", -1, &update, nil) == SQLITE_OK {
                sqlite3_bind_text(update, 1, json, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(update, 2, item.id)
                if sqlite3_step(update) != SQLITE_DONE { ok = false }
            } else {
                ok = false
            }
            sqlite3_finalize(update)
        }
        return finishTransaction(ok)
    }
}
