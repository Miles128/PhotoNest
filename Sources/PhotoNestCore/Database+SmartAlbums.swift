import Foundation
import SQLite3

extension PhotoDatabase {
    // MARK: - 智能相册

    public func smartAlbums() -> [SmartAlbum] {
        lock.lock(); defer { lock.unlock() }
        var rows: [(id: Int64, name: String, query: SmartAlbumQuery)] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, name, query_json FROM smart_albums ORDER BY created_at ASC;"
        if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK {
            let decoder = JSONDecoder()
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let json = text(stmt, 2), let data = json.data(using: .utf8),
                      let query = try? decoder.decode(SmartAlbumQuery.self, from: data)
                else { continue }
                rows.append((sqlite3_column_int64(stmt, 0), text(stmt, 1) ?? "", query))
            }
        }
        sqlite3_finalize(stmt)

        // 自愈：读智能相册时顺手剔除已删除标签/人物/相册的幽灵引用（老版本删除时留下的）。
        let validTags = Set(tagsLocked().map(\.id))
        var validPeople = Set<Int64>()
        if sqlite3_prepare_v2(handle, "SELECT id FROM people;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW { validPeople.insert(sqlite3_column_int64(stmt, 0)) }
        }
        sqlite3_finalize(stmt)
        let validAlbums = Set(albumNamesLocked())
        let encoder = JSONEncoder()
        var out: [SmartAlbum] = []
        for row in rows {
            var query = row.query
            query.tagIDs.removeAll { !validTags.contains($0) }
            query.personIDs.removeAll { !validPeople.contains($0) }
            if !query.albumName.isEmpty, !validAlbums.contains(query.albumName) {
                query.albumName = ""
            }
            if query != row.query,
               let data = try? encoder.encode(query),
               let json = String(data: data, encoding: .utf8),
               sqlite3_prepare_v2(handle, "UPDATE smart_albums SET query_json = ?1 WHERE id = ?2;", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, json, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(stmt, 2, row.id)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
            out.append(SmartAlbum(id: row.id, name: row.name, query: query))
        }
        return out
    }

    /// 新建或更新一条智能相册，返回保存后的记录。
    @discardableResult
    public func saveSmartAlbum(id: Int64?, name: String, query: SmartAlbumQuery) -> SmartAlbum? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = try? JSONEncoder().encode(query),
              let json = String(data: data, encoding: .utf8)
        else { return nil }

        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        let savedID: Int64
        if let id {
            let sql = "UPDATE smart_albums SET name = ?1, query_json = ?2 WHERE id = ?3;"
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            sqlite3_bind_text(stmt, 1, trimmed, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, json, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 3, id)
            let ok = sqlite3_step(stmt) == SQLITE_DONE
            sqlite3_finalize(stmt)
            guard ok else { return nil }
            savedID = id
        } else {
            let sql = "INSERT INTO smart_albums(name, query_json, created_at) VALUES(?1, ?2, ?3);"
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            sqlite3_bind_text(stmt, 1, trimmed, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, json, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
            let ok = sqlite3_step(stmt) == SQLITE_DONE
            sqlite3_finalize(stmt)
            guard ok else { return nil }
            savedID = sqlite3_last_insert_rowid(handle)
        }
        return SmartAlbum(id: savedID, name: trimmed, query: query)
    }

    public func deleteSmartAlbum(id: Int64) {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "DELETE FROM smart_albums WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        sqlite3_step(stmt)
    }
}
