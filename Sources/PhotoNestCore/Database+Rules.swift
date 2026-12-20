import Foundation
import SQLite3

extension PhotoDatabase {
    // MARK: - Rules

    public func rules() -> [PhotoRule] {
        lock.lock(); defer { lock.unlock() }
        var out: [PhotoRule] = []
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT definition_json FROM rules ORDER BY updated_at ASC;", -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        let decoder = JSONDecoder()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let json = text(stmt, 0), let data = json.data(using: .utf8),
                  let rule = try? decoder.decode(PhotoRule.self, from: data)
            else { continue }
            out.append(rule)
        }
        return out
    }

    @discardableResult
    public func saveRule(_ rule: PhotoRule) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? JSONEncoder().encode(rule),
              let json = String(data: data, encoding: .utf8)
        else { return false }
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO rules(id, name, enabled, definition_json, updated_at)
        VALUES(?1, ?2, ?3, ?4, ?5)
        ON CONFLICT(id) DO UPDATE SET
            name = excluded.name,
            enabled = excluded.enabled,
            definition_json = excluded.definition_json,
            updated_at = excluded.updated_at;
        """
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, rule.id, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, rule.name, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 3, rule.enabled ? 1 : 0)
        sqlite3_bind_text(stmt, 4, json, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    @discardableResult
    public func deleteRule(id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return false }
        var ok = true
        // 规则删掉时，只回滚那些仍等于该规则写入值的星级，手动评分保持不变。
        var oldRatings = ruleRatingsLocked(ruleID: id)
        resetRuleRatingsLocked(&oldRatings, keeping: [])
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "DELETE FROM asset_rule_rating WHERE rule_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
            sqlite3_finalize(stmt)
        } else { ok = false }
        let oldPairs = ruleTagPairsLocked(ruleID: id)
        if sqlite3_prepare_v2(handle, "DELETE FROM asset_tag_rule WHERE rule_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
            sqlite3_finalize(stmt)
        } else { ok = false }
        // 仅移除没有其他规则继续归属的标签；共享标签保留并改指向仍在生效的规则。
        if !detachRuleTagPairsLocked(oldPairs) { ok = false }
        if sqlite3_prepare_v2(handle, "DELETE FROM rules WHERE id = ?1;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
            sqlite3_finalize(stmt)
        } else { ok = false }
        return finishTransaction(ok)
    }

    private struct TagPair: Hashable {
        let assetID: Int64
        let tagID: Int64
    }

    /// 某条规则当前在归属表里登记的全部 (asset, tag)。
    private func ruleTagPairsLocked(ruleID: String) -> Set<TagPair> {
        var out = Set<TagPair>()
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "SELECT asset_id, tag_id FROM asset_tag_rule WHERE rule_id = ?1;",
                              -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, ruleID, -1, SQLITE_TRANSIENT)
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.insert(TagPair(assetID: sqlite3_column_int64(stmt, 0),
                                   tagID: sqlite3_column_int64(stmt, 1)))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// 写入规则标签归属，并把 `asset_tag` 物化成可查询的标签行（不覆盖手动标签和 AI 视觉标签）。
    private func attachRuleTagsLocked(ruleID: String, assetIDs: [Int64], tagIDs: [Int64]) -> Bool {
        guard !assetIDs.isEmpty, !tagIDs.isEmpty else { return true }
        var ok = true
        var stmt: OpaquePointer?
        let ruleSQL = "INSERT OR IGNORE INTO asset_tag_rule(asset_id, tag_id, rule_id) VALUES(?1, ?2, ?3);"
        guard sqlite3_prepare_v2(handle, ruleSQL, -1, &stmt, nil) == SQLITE_OK else { return false }
        for tagID in tagIDs {
            for assetID in assetIDs {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, assetID)
                sqlite3_bind_int64(stmt, 2, tagID)
                sqlite3_bind_text(stmt, 3, ruleID, -1, SQLITE_TRANSIENT)
                if sqlite3_step(stmt) != SQLITE_DONE { ok = false; break }
            }
            if !ok { break }
        }
        sqlite3_finalize(stmt)
        guard ok else { return false }

        var tagStmt: OpaquePointer?
        let tagSQL = """
        INSERT INTO asset_tag(asset_id, tag_id, source, rule_id) VALUES(?1, ?2, 'rule', ?3)
        ON CONFLICT(asset_id, tag_id) DO UPDATE SET
            source = 'rule', rule_id = excluded.rule_id
        WHERE asset_tag.source != 'manual'
          AND (asset_tag.rule_id IS NULL OR asset_tag.rule_id != 'ai.classify');
        """
        guard sqlite3_prepare_v2(handle, tagSQL, -1, &tagStmt, nil) == SQLITE_OK else { return false }
        for tagID in tagIDs {
            for assetID in assetIDs {
                sqlite3_reset(tagStmt)
                sqlite3_clear_bindings(tagStmt)
                sqlite3_bind_int64(tagStmt, 1, assetID)
                sqlite3_bind_int64(tagStmt, 2, tagID)
                sqlite3_bind_text(tagStmt, 3, ruleID, -1, SQLITE_TRANSIENT)
                if sqlite3_step(tagStmt) != SQLITE_DONE { ok = false; break }
            }
            if !ok { break }
        }
        sqlite3_finalize(tagStmt)
        return ok
    }

    /// 处理不再被任何规则归属的 (asset, tag)：仍有其他规则则改指向它，否则删除规则来源的标签行。
    /// 手动标签与 AI 视觉标签（rule_id = ai.classify）始终保留。
    private func detachRuleTagPairsLocked(_ pairs: Set<TagPair>) -> Bool {
        guard !pairs.isEmpty else { return true }
        var ok = true
        var selectStmt: OpaquePointer?
        var updateStmt: OpaquePointer?
        var deleteStmt: OpaquePointer?
        let selectSQL = "SELECT rule_id FROM asset_tag_rule WHERE asset_id = ?1 AND tag_id = ?2 ORDER BY rule_id LIMIT 1;"
        let updateSQL = """
        UPDATE asset_tag SET source = 'rule', rule_id = ?3
        WHERE asset_id = ?1 AND tag_id = ?2 AND source != 'manual'
          AND (rule_id IS NULL OR rule_id != 'ai.classify');
        """
        let deleteSQL = """
        DELETE FROM asset_tag
        WHERE asset_id = ?1 AND tag_id = ?2 AND source = 'rule'
          AND (rule_id IS NULL OR rule_id != 'ai.classify');
        """
        guard sqlite3_prepare_v2(handle, selectSQL, -1, &selectStmt, nil) == SQLITE_OK else { return false }
        let updateReady = sqlite3_prepare_v2(handle, updateSQL, -1, &updateStmt, nil) == SQLITE_OK
        let deleteReady = sqlite3_prepare_v2(handle, deleteSQL, -1, &deleteStmt, nil) == SQLITE_OK
        defer {
            sqlite3_finalize(selectStmt)
            sqlite3_finalize(updateStmt)
            sqlite3_finalize(deleteStmt)
        }
        guard updateReady, deleteReady else { return false }
        for pair in pairs {
            sqlite3_reset(selectStmt)
            sqlite3_clear_bindings(selectStmt)
            sqlite3_bind_int64(selectStmt, 1, pair.assetID)
            sqlite3_bind_int64(selectStmt, 2, pair.tagID)
            var survivingRule: String?
            if sqlite3_step(selectStmt) == SQLITE_ROW, let value = text(selectStmt, 0) {
                survivingRule = value
            }
            if let survivingRule {
                sqlite3_reset(updateStmt)
                sqlite3_clear_bindings(updateStmt)
                sqlite3_bind_int64(updateStmt, 1, pair.assetID)
                sqlite3_bind_int64(updateStmt, 2, pair.tagID)
                sqlite3_bind_text(updateStmt, 3, survivingRule, -1, SQLITE_TRANSIENT)
                if sqlite3_step(updateStmt) != SQLITE_DONE { ok = false; break }
            } else {
                sqlite3_reset(deleteStmt)
                sqlite3_clear_bindings(deleteStmt)
                sqlite3_bind_int64(deleteStmt, 1, pair.assetID)
                sqlite3_bind_int64(deleteStmt, 2, pair.tagID)
                if sqlite3_step(deleteStmt) != SQLITE_DONE { ok = false; break }
            }
        }
        return ok
    }

    /// 某条规则写过星级的资产及当时的值。
    private func ruleRatingsLocked(ruleID: String) -> [(assetID: Int64, rating: Int)] {
        var out: [(assetID: Int64, rating: Int)] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "SELECT asset_id, rating FROM asset_rule_rating WHERE rule_id = ?1;",
                              -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, ruleID, -1, SQLITE_TRANSIENT)
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append((sqlite3_column_int64(stmt, 0), Int(sqlite3_column_int(stmt, 1))))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// 把已不属于该规则的旧评分清零，条件带 `rating = 旧值`，不碰之后被手动/其他规则覆盖的评分。
    private func resetRuleRatingsLocked(_ old: inout [(assetID: Int64, rating: Int)],
                                        keeping newIDs: Set<Int64>,
                                        verifyCurrent: Bool = true) {
        for item in old where !newIDs.contains(item.assetID) {
            var stmt: OpaquePointer?
            let sql = verifyCurrent
                ? "UPDATE assets SET rating = 0 WHERE id = ?1 AND rating = ?2;"
                : "UPDATE assets SET rating = 0 WHERE id = ?1;"
            if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int64(stmt, 1, item.assetID)
                if verifyCurrent { sqlite3_bind_int(stmt, 2, Int32(item.rating)) }
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    /// 应用规则：重算该规则的全部归属，不动手动标签与手动评分，也不碰文件。
    @discardableResult
    public func applyRule(_ rule: PhotoRule, assetIDs: [Int64]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return false }
        var ok = true

        var tagIDs: [Int64] = []
        for name in rule.tagNames {
            if let id = tagIDLocked(named: name) { tagIDs.append(id) }
        }

        // 标签归属：先记录旧归属并清掉本规则旧行，再写入新命中，最后只回收"没有其他规则接手"的旧标签。
        let oldPairs = ruleTagPairsLocked(ruleID: rule.id)
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "DELETE FROM asset_tag_rule WHERE rule_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, rule.id, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
            sqlite3_finalize(stmt)
        } else { ok = false }
        if !attachRuleTagsLocked(ruleID: rule.id, assetIDs: assetIDs, tagIDs: tagIDs) { ok = false }
        var newPairs = Set<TagPair>()
        for tagID in tagIDs {
            for assetID in assetIDs { newPairs.insert(TagPair(assetID: assetID, tagID: tagID)) }
        }
        if !detachRuleTagPairsLocked(oldPairs.subtracting(newPairs)) { ok = false }

        // 评分：先撤销本规则上次写入、这次不再命中的星（仅当仍是该规则写的值）。
        let newSet = Set(assetIDs)
        var oldRatings = ruleRatingsLocked(ruleID: rule.id)
        if rule.rating == nil {
            resetRuleRatingsLocked(&oldRatings, keeping: [])
        } else {
            resetRuleRatingsLocked(&oldRatings, keeping: newSet)
        }
        if sqlite3_prepare_v2(handle, "DELETE FROM asset_rule_rating WHERE rule_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, rule.id, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
            sqlite3_finalize(stmt)
        } else { ok = false }

        if let rating = rule.rating, !assetIDs.isEmpty {
            let clamped = max(0, min(5, rating))
            var index = 0
            let chunk = 400
            while index < assetIDs.count {
                let slice = assetIDs[index..<min(index + chunk, assetIDs.count)]
                let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
                if sqlite3_prepare_v2(handle, "UPDATE assets SET rating = ?1 WHERE id IN (\(placeholders));", -1, &stmt, nil) == SQLITE_OK {
                    sqlite3_bind_int(stmt, 1, Int32(clamped))
                    for (offset, id) in slice.enumerated() {
                        sqlite3_bind_int64(stmt, Int32(offset + 2), id)
                    }
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                    sqlite3_finalize(stmt)
                } else { ok = false }
                index += chunk
            }
            let insert = "INSERT OR REPLACE INTO asset_rule_rating(asset_id, rule_id, rating) VALUES(?1, ?2, ?3);"
            if sqlite3_prepare_v2(handle, insert, -1, &stmt, nil) == SQLITE_OK {
                for assetID in assetIDs {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    sqlite3_bind_int64(stmt, 1, assetID)
                    sqlite3_bind_text(stmt, 2, rule.id, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_int(stmt, 3, Int32(clamped))
                    if sqlite3_step(stmt) != SQLITE_DONE { ok = false; break }
                }
                sqlite3_finalize(stmt)
            } else { ok = false }
        }

        return finishTransaction(ok)
    }

    // MARK: - 评分

    /// 手动打分：只改索引里的星级，不碰原图和文件元数据。
    /// 同时解除规则对星级的归属，之后重跑/删除规则不会再把这次手动评分改掉。
    /// 返回 false 表示事务未提交，调用方不应更新内存里的副本。
    @discardableResult
    public func setRating(_ rating: Int, assetIDs: [Int64]) -> Bool {
        guard !assetIDs.isEmpty else { return true }
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return false }
        var ok = true
        var index = 0
        let chunk = 400
        let value = max(0, min(5, rating))
        while index < assetIDs.count {
            let slice = assetIDs[index..<min(index + chunk, assetIDs.count)]
            if !deleteRowsLocked("asset_rule_rating", assetIDs: Array(slice)) { ok = false }
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, "UPDATE assets SET rating = ?1 WHERE id IN (\(placeholders));", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int(stmt, 1, Int32(value))
                for (offset, id) in slice.enumerated() {
                    sqlite3_bind_int64(stmt, Int32(offset + 2), id)
                }
                if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
                sqlite3_finalize(stmt)
            } else {
                ok = false
            }
            index += chunk
        }
        return finishTransaction(ok)
    }
}
