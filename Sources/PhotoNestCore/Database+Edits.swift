import Foundation
import SQLite3

extension PhotoDatabase {
    // MARK: - Edits

    public func edits() -> [Int64: EditRecipe] {
        lock.lock(); defer { lock.unlock() }
        var out: [Int64: EditRecipe] = [:]
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT asset_id, recipe_json FROM asset_edit;",
                                 -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        let decoder = JSONDecoder()
        while sqlite3_step(stmt) == SQLITE_ROW {
            let assetID = sqlite3_column_int64(stmt, 0)
            guard let json = text(stmt, 1), let data = json.data(using: .utf8),
                  let recipe = try? decoder.decode(EditRecipe.self, from: data)
            else { continue }
            out[assetID] = recipe
        }
        return out
    }

    @discardableResult
    public func saveEdits(_ entries: [(assetID: Int64, recipe: EditRecipe)]) -> Bool {
        guard !entries.isEmpty else { return true }
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return false }
        let sql = """
        INSERT INTO asset_edit(asset_id, kind, recipe_json, updated_at) VALUES(?1, ?2, ?3, ?4)
        ON CONFLICT(asset_id) DO UPDATE SET
            kind = excluded.kind,
            recipe_json = excluded.recipe_json,
            updated_at = excluded.updated_at;
        """
        let encoder = JSONEncoder()
        var ok = true
        for entry in entries {
            guard let data = try? encoder.encode(entry.recipe),
                  let json = String(data: data, encoding: .utf8)
            else { ok = false; break }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { ok = false; break }
            sqlite3_bind_int64(stmt, 1, entry.assetID)
            sqlite3_bind_text(stmt, 2, entry.recipe.kind.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, json, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
            if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
            sqlite3_finalize(stmt)
            if !ok { break }
        }
        return finishTransaction(ok)
    }

    /// 指定照片的编辑配方引用的主体蒙版键，删照片时一并清掉孤儿蒙版文件。
    public func editMaskKeys(forAssetIDs assetIDs: [Int64]) -> [String] {
        guard !assetIDs.isEmpty else { return [] }
        lock.lock(); defer { lock.unlock() }
        var keys = Set<String>()
        var index = 0
        let chunk = 400
        let decoder = JSONDecoder()
        while index < assetIDs.count {
            let slice = assetIDs[index..<min(index + chunk, assetIDs.count)]
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle,
                                  "SELECT recipe_json FROM asset_edit WHERE asset_id IN (\(placeholders));",
                                  -1, &stmt, nil) == SQLITE_OK {
                for (offset, id) in slice.enumerated() {
                    sqlite3_bind_int64(stmt, Int32(offset + 1), id)
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let json = text(stmt, 0), let data = json.data(using: .utf8),
                          let recipe = try? decoder.decode(EditRecipe.self, from: data),
                          !recipe.subjectMaskKey.isEmpty else { continue }
                    keys.insert(recipe.subjectMaskKey)
                }
                sqlite3_finalize(stmt)
            }
            index += chunk
        }
        return Array(keys)
    }

    @discardableResult
    public func clearEdits(assetIDs: [Int64]) -> Bool {
        guard !assetIDs.isEmpty else { return true }
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return false }
        let ok = deleteRowsLocked("asset_edit", assetIDs: assetIDs)
        return finishTransaction(ok)
    }

    public func editCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        var count = 0
        if sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM asset_edit;", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                count = Int(sqlite3_column_int64(stmt, 0))
            }
            sqlite3_finalize(stmt)
        }
        return count
    }
}
