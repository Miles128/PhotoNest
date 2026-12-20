import Foundation
import SQLite3

extension PhotoDatabase {
    // MARK: - Albums

    /// 用一次扫描的快照整体替换相册归属：相册是派生数据，重建比增量更省心。
    public func replaceAlbums(_ snapshots: [AlbumSnapshot]) {
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return }
        var ok = true
        if (try? execute("DELETE FROM album_assets;")) == nil { ok = false }
        if (try? execute("DELETE FROM albums;")) == nil { ok = false }

        if ok {
            let insertAlbum = "INSERT INTO albums(collection_id, name) VALUES(?1, ?2);"
            var albumStmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, insertAlbum, -1, &albumStmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(albumStmt) }

                let insertMember = "INSERT OR IGNORE INTO album_assets(album_id, asset_path) VALUES(?1, ?2);"
                var memberStmt: OpaquePointer?
                if sqlite3_prepare_v2(handle, insertMember, -1, &memberStmt, nil) == SQLITE_OK {
                    defer { sqlite3_finalize(memberStmt) }

                    for snapshot in snapshots {
                        sqlite3_reset(albumStmt)
                        sqlite3_clear_bindings(albumStmt)
                        sqlite3_bind_text(albumStmt, 1, snapshot.collectionID, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_text(albumStmt, 2, snapshot.name, -1, SQLITE_TRANSIENT)
                        guard sqlite3_step(albumStmt) == SQLITE_DONE else { ok = false; break }
                        let albumID = sqlite3_last_insert_rowid(handle)

                        for path in snapshot.assetPaths {
                            sqlite3_reset(memberStmt)
                            sqlite3_clear_bindings(memberStmt)
                            sqlite3_bind_int64(memberStmt, 1, albumID)
                            sqlite3_bind_text(memberStmt, 2, path, -1, SQLITE_TRANSIENT)
                            if sqlite3_step(memberStmt) != SQLITE_DONE { ok = false; break }
                        }
                        if !ok { break }
                    }
                } else {
                    ok = false
                }
            } else {
                ok = false
            }
        }
        _ = finishTransaction(ok)
    }

    /// 已知的相册名，供规则编辑器填写。
    public func albumNames() -> [String] {
        lock.lock(); defer { lock.unlock() }
        var out: [String] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT name FROM albums ORDER BY name;", -1, &stmt, nil) == SQLITE_OK
        else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(text(stmt, 0) ?? "")
        }
        return out.filter { !$0.isEmpty }
    }

    /// 已知相册名（调用方已持锁）。
    func albumNamesLocked() -> [String] {
        var out: [String] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "SELECT name FROM albums ORDER BY name;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let name = text(stmt, 0) ?? ""
                if !name.isEmpty { out.append(name) }
            }
        }
        sqlite3_finalize(stmt)
        return out
    }
}
