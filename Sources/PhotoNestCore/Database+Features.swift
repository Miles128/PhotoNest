import Foundation
import SQLite3
import Accelerate

extension PhotoDatabase {
    // MARK: - 相似照片特征

    /// 某张照片已经落盘的整图特征；没有做过时为 nil。
    public func featureVector(for assetID: Int64) -> [Float]? {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        let sql = "SELECT vector FROM asset_feature WHERE asset_id = ?1;"
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, assetID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let vector = floatVector(stmt, 0)
        return vector.isEmpty ? nil : vector
    }

    public func featureCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM asset_feature;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    /// 精确逐行扫描最近邻，只留最近的 limit 条，不把整库向量读进内存。
    /// 距离是欧氏距离（L2），量纲和 Vision 自带的 computeDistance 一致；
    /// 不能用均方根，否则会被 √768 缩小约 27 倍，把不相关照片也搜进来。
    /// 大库优化：直接对 SQLite BLOB 指针用 Accelerate 计算平方差（不逐条复制成 [Float]），
    /// 排序只比较平方差和（开方是单调的），最后只对前 limit 条开方。
    public func nearestFeatures(to vector: [Float], limit: Int, excluding: Int64?) -> [(assetID: Int64, distance: Float)] {
        guard !vector.isEmpty, limit > 0 else { return [] }
        // 有只读连接就走它：几万条特征的扫描不占写锁，界面读取可以并行进行。
        if let readHandle {
            readLock.lock(); defer { readLock.unlock() }
            return nearestFeatures(in: readHandle, to: vector, limit: limit, excluding: excluding)
        }
        lock.lock(); defer { lock.unlock() }
        return nearestFeatures(in: handle, to: vector, limit: limit, excluding: excluding)
    }

    private func nearestFeatures(in db: OpaquePointer?, to vector: [Float], limit: Int,
                                 excluding: Int64?) -> [(assetID: Int64, distance: Float)] {
        var best: [(assetID: Int64, sum: Float)] = []
        best.reserveCapacity(limit)
        var stmt: OpaquePointer?
        let sql = "SELECT asset_id, vector FROM asset_feature ORDER BY asset_id;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        let queryCount = vector.count
        return vector.withUnsafeBufferPointer { queryBuffer in
            guard let queryBase = queryBuffer.baseAddress else { return [] }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let assetID = sqlite3_column_int64(stmt, 0)
                if assetID == excluding { continue }
                let byteCount = Int(sqlite3_column_bytes(stmt, 1))
                guard byteCount >= MemoryLayout<Float>.size,
                      let blob = sqlite3_column_blob(stmt, 1) else { continue }
                let candidateCount = byteCount / MemoryLayout<Float>.size
                let dims = min(queryCount, candidateCount)
                guard dims > 0 else { continue }

                // BLOB 由 bindVector 以本机 Float 布局写入；SQLite 返回的缓冲区按 8 字节对齐。
                let candidate = blob.assumingMemoryBound(to: Float.self)
                var sum: Float = 0
                vDSP_distancesq(queryBase, 1, candidate, 1, &sum, vDSP_Length(dims))
                // 已满且比最远的还差时直接跳过，避免每条候选都插入数组。
                if best.count == limit, let last = best.last, sum >= last.sum { continue }
                let position = best.firstIndex { sum < $0.sum } ?? best.count
                best.insert((assetID, sum), at: position)
                if best.count > limit { best.removeLast() }
            }
            return best.map { (assetID: $0.assetID, distance: $0.sum.squareRoot()) }
        }
    }

    func saveFeatureVectorLocked(assetID: Int64, vector: [Float], now: Double) {
        guard !vector.isEmpty else { return }
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO asset_feature(asset_id, dims, vector, updated_at) VALUES(?1, ?2, ?3, ?4)
        ON CONFLICT(asset_id) DO UPDATE SET
            dims = excluded.dims,
            vector = excluded.vector,
            updated_at = excluded.updated_at;
        """
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, assetID)
        sqlite3_bind_int(stmt, 2, Int32(vector.count))
        bindVector(stmt, 3, vector)
        sqlite3_bind_double(stmt, 4, now)
        sqlite3_step(stmt)
    }

    // MARK: - 连拍分组快照

    /// 上次保存的分组快照；没有或解析失败时为 nil。
    public func burstSnapshot() -> BurstSnapshot? {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        let sql = "SELECT payload_json FROM burst_snapshot WHERE id = 1;"
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let json = text(stmt, 0),
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(BurstSnapshot.self, from: data)
    }

    /// 覆盖保存分组快照。快照自身带输入签名，读取方自行判断是否还能复用。
    @discardableResult
    public func saveBurstSnapshot(_ snapshot: BurstSnapshot) -> Bool {
        guard let data = try? JSONEncoder().encode(snapshot),
              let json = String(data: data, encoding: .utf8) else { return false }
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO burst_snapshot(id, payload_json, updated_at) VALUES(1, ?1, ?2)
        ON CONFLICT(id) DO UPDATE SET
            payload_json = excluded.payload_json,
            updated_at = excluded.updated_at;
        """
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, json, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    // MARK: - 去重指纹与快照

    /// 全库去重指纹，键是资产 id。没有提取过的照片不在结果里。
    public func duplicateFingerprints() -> [Int64: AssetFingerprint] {
        lock.lock(); defer { lock.unlock() }
        var out: [Int64: AssetFingerprint] = [:]
        let sql = "SELECT asset_id, signature, sha256, dhash, gray FROM asset_fingerprint;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let assetID = sqlite3_column_int64(stmt, 0)
            let dhash: UInt64? = sqlite3_column_type(stmt, 3) == SQLITE_NULL
                ? nil : UInt64(bitPattern: sqlite3_column_int64(stmt, 3))
            out[assetID] = AssetFingerprint(assetID: assetID,
                                            signature: text(stmt, 1) ?? "",
                                            sha256: text(stmt, 2),
                                            dhash: dhash,
                                            gray: byteBlob(stmt, 4) ?? [])
        }
        return out
    }

    /// 批量写入去重指纹（单事务）。照片已被删除时跳过，避免孤儿行。
    public func saveDuplicateFingerprints(_ fingerprints: [AssetFingerprint]) {
        guard !fingerprints.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard beginImmediate() else { return }
        var ok = true
        let sql = """
        INSERT INTO asset_fingerprint(asset_id, signature, sha256, dhash, gray, updated_at)
        SELECT ?1, ?2, ?3, ?4, ?5, ?6
        WHERE EXISTS(SELECT 1 FROM assets WHERE id = ?1)
        ON CONFLICT(asset_id) DO UPDATE SET
            signature = excluded.signature,
            sha256 = excluded.sha256,
            dhash = excluded.dhash,
            gray = excluded.gray,
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK {
            let now = Date().timeIntervalSince1970
            for fingerprint in fingerprints {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, fingerprint.assetID)
                sqlite3_bind_text(stmt, 2, fingerprint.signature, -1, SQLITE_TRANSIENT)
                bindText(stmt, 3, fingerprint.sha256)
                if let dhash = fingerprint.dhash {
                    sqlite3_bind_int64(stmt, 4, Int64(bitPattern: dhash))
                } else {
                    sqlite3_bind_null(stmt, 4)
                }
                bindBytes(stmt, 5, fingerprint.gray)
                sqlite3_bind_double(stmt, 6, now)
                if sqlite3_step(stmt) != SQLITE_DONE { ok = false; break }
            }
            sqlite3_finalize(stmt)
        } else {
            ok = false
        }
        _ = finishTransaction(ok)
    }

    /// 上次保存的重复照片分组快照；没有或解析失败时为 nil。
    public func duplicateSnapshot() -> DuplicateSnapshot? {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        let sql = "SELECT payload_json FROM duplicate_snapshot WHERE id = 1;"
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let json = text(stmt, 0),
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(DuplicateSnapshot.self, from: data)
    }

    /// 覆盖保存重复照片分组快照。快照自身带输入签名，读取方自行判断是否还能复用。
    @discardableResult
    public func saveDuplicateSnapshot(_ snapshot: DuplicateSnapshot) -> Bool {
        guard let data = try? JSONEncoder().encode(snapshot),
              let json = String(data: data, encoding: .utf8) else { return false }
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO duplicate_snapshot(id, payload_json, updated_at) VALUES(1, ?1, ?2)
        ON CONFLICT(id) DO UPDATE SET
            payload_json = excluded.payload_json,
            updated_at = excluded.updated_at;
        """
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, json, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    /// 全库整图特征（不含已隔离照片），供重复照片的第三层近似判断使用。
    public func allFeatureVectors() -> [Int64: [Float]] {
        lock.lock(); defer { lock.unlock() }
        var out: [Int64: [Float]] = [:]
        let sql = """
        SELECT f.asset_id, f.vector FROM asset_feature f
        WHERE f.asset_id NOT IN (SELECT asset_id FROM quarantine)
          AND f.asset_id IN (SELECT id FROM assets)
        ORDER BY f.asset_id;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let vector = floatVector(stmt, 1)
            guard !vector.isEmpty else { continue }
            out[sqlite3_column_int64(stmt, 0)] = vector
        }
        return out
    }
}
