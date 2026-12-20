import Foundation
import SQLite3

extension PhotoDatabase {
    // MARK: - AI 分析结果

    /// 还没有结果、或结果来自旧引擎版本的照片。已隔离的照片不参与分析。
    public func assetsNeedingAI(kind: AIKind) -> [AIPendingAsset] {
        lock.lock(); defer { lock.unlock() }
        var out: [AIPendingAsset] = []
        let sql = """
        SELECT a.id, a.path, a.thumb_key, a.source, a.photo_id
        FROM assets a
        LEFT JOIN asset_ai ai ON ai.asset_id = a.id AND ai.kind = ?1
        WHERE a.id NOT IN (SELECT asset_id FROM quarantine)
          AND (ai.asset_id IS NULL OR ai.version < ?2)
        ORDER BY a.id;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, kind.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(kind.version))
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(AIPendingAsset(id: sqlite3_column_int64(stmt, 0),
                                      path: text(stmt, 1) ?? "",
                                      thumbKey: text(stmt, 2) ?? "",
                                      isFromPhotos: text(stmt, 3) == "photos",
                                      photoID: text(stmt, 4)))
        }
        return out
    }

    /// 作废全库人脸分析结果，让下一次运行按当前特征来源重算。
    /// 只在人脸特征来源变化（装上 / 撤掉本机模型，或更换了另一个人脸模型）时调用。
    /// 逐脸向量与人物分组同样是旧特征空间的产物，必须一起清掉，否则会和新结果混用。
    @discardableResult
    public func invalidateFaceAIResults() -> Int {
        lock.lock(); defer { lock.unlock() }
        var affected = 0
        var countStmt: OpaquePointer?
        let countSQL = "SELECT COUNT(*) FROM asset_ai WHERE kind = ?1;"
        if sqlite3_prepare_v2(handle, countSQL, -1, &countStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(countStmt, 1, AIKind.faces.rawValue, -1, SQLITE_TRANSIENT)
            if sqlite3_step(countStmt) == SQLITE_ROW {
                affected = Int(sqlite3_column_int64(countStmt, 0))
            }
        }
        sqlite3_finalize(countStmt)
        guard beginImmediate() else { return 0 }
        var ok = true
        var stmt: OpaquePointer?
        let sql = "DELETE FROM asset_ai WHERE kind = ?1;"
        if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, AIKind.faces.rawValue, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) != SQLITE_DONE { ok = false }
        } else {
            ok = false
        }
        sqlite3_finalize(stmt)
        for cleanup in ["DELETE FROM asset_face;", "DELETE FROM people;"] {
            if (try? execute(cleanup)) == nil { ok = false }
        }
        let committed = finishTransaction(ok)
        if committed {
            // 人脸模型变更后旧头像全部失效，清掉缓存目录里的历史头像。
            let fm = FileManager.default
            if let files = try? fm.contentsOfDirectory(at: Storage.faceDirectory,
                                                       includingPropertiesForKeys: nil,
                                                       options: [.skipsHiddenFiles]) {
                for file in files { try? fm.removeItem(at: file) }
            }
        }
        return affected
    }

    public func pendingAICount(kind: AIKind) -> Int {
        lock.lock(); defer { lock.unlock() }
        let sql = """
        SELECT COUNT(*)
        FROM assets a
        LEFT JOIN asset_ai ai ON ai.asset_id = a.id AND ai.kind = ?1
        WHERE a.id NOT IN (SELECT asset_id FROM quarantine)
          AND (ai.asset_id IS NULL OR ai.version < ?2);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, kind.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(kind.version))
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    /// 一次锁内算出所有 kind 的待处理数量，避免界面刷新时连开七次锁、重复扫资产表。
    public func pendingAICounts() -> [AIKind: Int] {
        lock.lock(); defer { lock.unlock() }
        var out: [AIKind: Int] = [:]
        let doneColumns = AIKind.allCases.map { kind in
            """
            (SELECT COUNT(*) FROM asset_ai ai JOIN assets a ON a.id = ai.asset_id
             WHERE ai.kind = '\(kind.rawValue)' AND ai.version >= \(kind.version)
               AND a.id NOT IN (SELECT asset_id FROM quarantine))
            """
        }.joined(separator: ", ")
        let sql = """
        SELECT (SELECT COUNT(*) FROM assets WHERE id NOT IN (SELECT asset_id FROM quarantine)), \(doneColumns);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return out }
        let total = Int(sqlite3_column_int64(stmt, 0))
        for (index, kind) in AIKind.allCases.enumerated() {
            let done = Int(sqlite3_column_int64(stmt, Int32(index + 1)))
            out[kind] = max(0, total - done)
        }
        return out
    }

    /// 批量写入分析结果（单事务）。结果只进索引，不触碰原图。
    /// 分析跑在后台时照片可能已被删除（如从图库删除），过期结果直接丢弃，避免孤儿行进入人脸/标签统计。
    public func saveAIResults(_ results: [AIResult]) {
        guard !results.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return }
        var ok = true
        let sql = """
        INSERT INTO asset_ai(asset_id, kind, version, payload, updated_at)
        SELECT ?1, ?2, ?3, ?4, ?5
        WHERE EXISTS(SELECT 1 FROM assets WHERE id = ?1)
        ON CONFLICT(asset_id, kind) DO UPDATE SET
            version = excluded.version,
            payload = excluded.payload,
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK {
            let now = Date().timeIntervalSince1970
            for result in results {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, result.assetID)
                sqlite3_bind_text(stmt, 2, result.kind.rawValue, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 3, Int32(result.kind.version))
                sqlite3_bind_text(stmt, 4, result.payload, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 5, now)
                if sqlite3_step(stmt) != SQLITE_DONE { ok = false; break }
                // 照片已经不在 assets 里：插入被 WHERE EXISTS 跳过，子表结果也不能写。
                guard sqlite3_changes(handle) > 0 else { continue }
                // 内容识别的结果同时落成标签，侧栏和搜索立刻可用。
                if result.kind == .classify {
                    let names = result.payload.split(separator: "\n").map(String.init)
                    replaceVisionTagsLocked(assetID: result.assetID, names: names)
                }
                // 人脸结果同时落成逐脸记录，人物聚类直接读这张表。
                if result.kind == .faces {
                    replaceFacesLocked(assetID: result.assetID, faces: result.faces, now: now)
                }
                // 相似特征单独一张表：检索时只需要向量，不必再解析 JSON。
                if result.kind == .featurePrint {
                    saveFeatureVectorLocked(assetID: result.assetID, vector: result.featureVector, now: now)
                }
            }
            sqlite3_finalize(stmt)
        } else {
            ok = false
        }
        _ = finishTransaction(ok)
    }

    // MARK: - 人脸与人物

    /// 逐脸替换某张照片的记录；同一个人物在重算后按 face_key 保留原名。
    private func replaceFacesLocked(assetID: Int64, faces: [FacePrint], now: Double) {
        var preserved: [String: Int64] = [:]
        var stmt: OpaquePointer?
        let select = "SELECT face_key, person_id FROM asset_face WHERE asset_id = ?1 AND person_id IS NOT NULL;"
        if sqlite3_prepare_v2(handle, select, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int64(stmt, 1, assetID)
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let key = text(stmt, 0) {
                    preserved[key] = sqlite3_column_int64(stmt, 1)
                }
            }
        }
        sqlite3_finalize(stmt)

        stmt = nil
        if sqlite3_prepare_v2(handle, "DELETE FROM asset_face WHERE asset_id = ?1;", -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int64(stmt, 1, assetID)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        guard !faces.isEmpty else { return }

        let sql = """
        INSERT INTO asset_face(asset_id, box_x, box_y, box_w, box_h, quality,
                               vector, face_key, person_id, descriptor, updated_at)
        VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11);
        """
        stmt = nil
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        for face in faces {
            guard !face.vector.isEmpty else { continue }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_int64(stmt, 1, assetID)
            sqlite3_bind_double(stmt, 2, Double(face.box.origin.x))
            sqlite3_bind_double(stmt, 3, Double(face.box.origin.y))
            sqlite3_bind_double(stmt, 4, Double(face.box.width))
            sqlite3_bind_double(stmt, 5, Double(face.box.height))
            sqlite3_bind_double(stmt, 6, face.quality)
            bindVector(stmt, 7, face.vector)
            sqlite3_bind_text(stmt, 8, face.faceKey, -1, SQLITE_TRANSIENT)
            if let personID = preserved[face.faceKey] {
                sqlite3_bind_int64(stmt, 9, personID)
            } else {
                sqlite3_bind_null(stmt, 9)
            }
            sqlite3_bind_text(stmt, 10, face.descriptor.rawValue, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 11, now)
            sqlite3_step(stmt)
        }
    }

    /// 全库人脸记录（不含已隔离照片），供人物聚类在内存里算完再回写分组。
    public func faces() -> [FaceRecord] {
        lock.lock(); defer { lock.unlock() }
        var out: [FaceRecord] = []
        let sql = """
        SELECT id, asset_id, quality, vector, face_key, person_id, descriptor
        FROM asset_face
        WHERE asset_id NOT IN (SELECT asset_id FROM quarantine)
          AND asset_id IN (SELECT id FROM assets)
        ORDER BY id;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(FaceRecord(
                id: sqlite3_column_int64(stmt, 0),
                assetID: sqlite3_column_int64(stmt, 1),
                quality: sqlite3_column_double(stmt, 2),
                vector: floatVector(stmt, 3),
                faceKey: text(stmt, 4) ?? "",
                personID: sqlite3_column_type(stmt, 5) == SQLITE_NULL
                    ? nil : sqlite3_column_int64(stmt, 5),
                descriptor: FaceDescriptor(rawValue: text(stmt, 6) ?? "") ?? .scene))
        }
        return out
    }

    public func people() -> [Person] {
        lock.lock(); defer { lock.unlock() }
        var out: [Person] = []
        let sql = """
        SELECT p.id, p.name, COUNT(f.id) AS n,
               (SELECT f2.face_key FROM asset_face f2
                WHERE f2.person_id = p.id
                  AND f2.asset_id NOT IN (SELECT asset_id FROM quarantine)
                ORDER BY f2.quality DESC, f2.id ASC LIMIT 1)
        FROM people p
        JOIN asset_face f ON f.person_id = p.id
            AND f.asset_id NOT IN (SELECT asset_id FROM quarantine)
        GROUP BY p.id
        ORDER BY n DESC, p.id ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(Person(id: sqlite3_column_int64(stmt, 0),
                              name: text(stmt, 1) ?? "",
                              faceCount: Int(sqlite3_column_int64(stmt, 2)),
                              coverFaceKey: text(stmt, 3)))
        }
        return out
    }

    public func personAssetIDs() -> [Int64: Set<Int64>] {
        lock.lock(); defer { lock.unlock() }
        var out: [Int64: Set<Int64>] = [:]
        let sql = """
        SELECT DISTINCT person_id, asset_id FROM asset_face
        WHERE person_id IS NOT NULL
          AND asset_id NOT IN (SELECT asset_id FROM quarantine);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out[sqlite3_column_int64(stmt, 0), default: []].insert(sqlite3_column_int64(stmt, 1))
        }
        return out
    }

    /// 回写聚类结果：新分组与旧人物按人脸重叠度对齐，重叠最多的人物保留原名字。
    /// 只保留至少两张脸的分组，单张脸留在库里但不归属人物，避免面板全是噪音。
    /// 返回 false 表示读快照后库里的脸或归属被后台分析改过、本次结果已过期；
    /// 这时不清空任何归属，调用方应基于最新人脸重算后再写。
    @discardableResult
    public func applyPersonClusters(_ clusters: [[FaceRecord]]) -> Bool {
        // 先拿一份旧归属快照，重叠度匹配放在锁外算：大库场景下这是最耗 CPU 的一段。
        lock.lock()
        let snapshot = personMembershipLocked()
        lock.unlock()
        let planned = Self.planPersonClusters(clusters, oldByPerson: snapshot)

        lock.lock(); defer { lock.unlock() }
        // 快照之后如果有别的写入改了归属/人脸 id（后台人脸分析会删除重建 asset_face），
        // 旧 id 全部失效，直接放弃本次结果，绝不能用过期 id 清空归属。
        let current = personMembershipLocked()
        let currentFaceIDs = faceIDsLocked()
        guard current == snapshot,
              clusters.allSatisfy({ $0.allSatisfy { currentFaceIDs.contains($0.id) } }) else {
            return false
        }
        guard beginImmediate() else { return false }
        var ok = true
        if (try? execute("UPDATE asset_face SET person_id = NULL;")) == nil { ok = false }

        let now = Date().timeIntervalSince1970
        for item in planned where ok {
            let personID: Int64
            if let existing = item.personID {
                personID = existing
            } else {
                personID = insertPersonLocked(now: now)
                guard personID > 0 else { ok = false; continue }
            }
            assignFacesLocked(ids: item.faceIDs, personID: personID)
        }

        // 没有脸的人物（旧分组被合并/消失）一并清掉，避免侧栏出现空人物。
        if (try? execute("""
        DELETE FROM people WHERE id NOT IN
            (SELECT DISTINCT person_id FROM asset_face WHERE person_id IS NOT NULL);
        """)) == nil { ok = false }
        return finishTransaction(ok)
    }

    /// 一批资产的人脸头像缓存键（调用方已持锁）。
    func faceKeysLocked(sortedIDs ids: [Int64]) -> [String] {
        guard !ids.isEmpty else { return [] }
        var keys = Set<String>()
        var index = 0
        let chunk = 400
        while index < ids.count {
            let slice = ids[index..<min(index + chunk, ids.count)]
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle,
                                  "SELECT face_key FROM asset_face WHERE asset_id IN (\(placeholders));",
                                  -1, &stmt, nil) == SQLITE_OK {
                for (offset, id) in slice.enumerated() {
                    sqlite3_bind_int64(stmt, Int32(offset + 1), id)
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let key = text(stmt, 0), !key.isEmpty { keys.insert(key) }
                }
                sqlite3_finalize(stmt)
            }
            index += chunk
        }
        return Array(keys)
    }

    func removeFaceThumbnails(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        let fm = FileManager.default
        for key in keys {
            try? fm.removeItem(at: Storage.faceURL(for: key))
        }
    }

    /// 当前全部人脸行 id，用来判断聚类快照是否仍然有效。
    private func faceIDsLocked() -> Set<Int64> {
        var out = Set<Int64>()
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "SELECT id FROM asset_face;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.insert(sqlite3_column_int64(stmt, 0))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// 当前人脸 → 人物归属快照。
    private func personMembershipLocked() -> [Int64: Set<Int64>] {
        var out: [Int64: Set<Int64>] = [:]
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle,
                              "SELECT person_id, id FROM asset_face WHERE person_id IS NOT NULL;",
                              -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                out[sqlite3_column_int64(stmt, 0), default: []]
                    .insert(sqlite3_column_int64(stmt, 1))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// 按重叠度把新分组对齐到旧人物，产出「沿用哪个人物 / 需要新建」的计划。
    private static func planPersonClusters(_ clusters: [[FaceRecord]],
                                           oldByPerson: [Int64: Set<Int64>])
        -> [(personID: Int64?, faceIDs: [Int64])] {
        var used = Set<Int64>()
        var planned: [(personID: Int64?, faceIDs: [Int64])] = []
        for cluster in clusters where cluster.count >= 2 {
            var bestID: Int64?
            var bestOverlap = 0
            for (personID, ids) in oldByPerson where !used.contains(personID) {
                let overlap = cluster.reduce(0) { $0 + (ids.contains($1.id) ? 1 : 0) }
                if overlap > bestOverlap {
                    bestOverlap = overlap
                    bestID = personID
                }
            }
            if let bestID { used.insert(bestID) }
            planned.append((bestID, cluster.map(\.id)))
        }
        return planned
    }

    public func renamePerson(id: Int64, name: String) {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "UPDATE people SET name = ?1 WHERE id = ?2;",
                                 -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, name, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, id)
        sqlite3_step(stmt)
    }

    private func insertPersonLocked(now: Double) -> Int64 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "INSERT INTO people(name, created_at) VALUES('', ?1);",
                                 -1, &stmt, nil) == SQLITE_OK else { return 0 }
        sqlite3_bind_double(stmt, 1, now)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        return sqlite3_last_insert_rowid(handle)
    }

    private func assignFacesLocked(ids: [Int64], personID: Int64) {
        guard !ids.isEmpty else { return }
        var index = 0
        let chunk = 400
        while index < ids.count {
            let slice = ids[index..<min(index + chunk, ids.count)]
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            var stmt: OpaquePointer?
            let sql = "UPDATE asset_face SET person_id = ?1 WHERE id IN (\(placeholders));"
            if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int64(stmt, 1, personID)
                for (offset, id) in slice.enumerated() {
                    sqlite3_bind_int64(stmt, Int32(offset + 2), id)
                }
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
            index += chunk
        }
    }

    /// 内容识别标签的标记，重跑时只替换这批，不碰手动标签和规则标签。
    private static let visionTagSourceID = "ai.classify"

    private func replaceVisionTagsLocked(assetID: Int64, names: [String]) {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle,
                              "DELETE FROM asset_tag WHERE asset_id = ?1 AND rule_id = ?2;",
                              -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int64(stmt, 1, assetID)
            sqlite3_bind_text(stmt, 2, Self.visionTagSourceID, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        guard !names.isEmpty else { return }

        let sql = "INSERT OR IGNORE INTO asset_tag(asset_id, tag_id, source, rule_id) VALUES(?1, ?2, 'rule', ?3);"
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        for name in names {
            guard let tagID = tagIDLocked(named: name) else { continue }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_int64(stmt, 1, assetID)
            sqlite3_bind_int64(stmt, 2, tagID)
            sqlite3_bind_text(stmt, 3, Self.visionTagSourceID, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
    }
}
