import Foundation
import SQLite3
import os

/// SQLite 绑定文本/BLOB 时让 SQLite 立刻拷贝数据，跨文件共享。
let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
private let databaseLog = Logger(subsystem: "com.photonest.app", category: "database")

/// 一条待写入索引的记录。
public struct AssetRecord: Sendable {
    public var path: String
    public var rootID: Int64
    public var fileSize: Int64
    public var mtime: Date
    public var width: Int
    public var height: Int
    public var takenAt: Date?
    public var camera: String?
    public var lens: String?
    public var iso: Int?
    public var gpsLat: Double?
    public var gpsLon: Double?
    public var thumbKey: String
    public var fNumber: Double?
    public var focalLength: Double?
    /// 展示用文件名。照片图库来源没有真实路径，由 PhotoKit 的原始文件名提供。
    public var fileName: String?
    public var source: MediaSource
    public var photoID: String?
    public var favorite: Bool

    public init(path: String, rootID: Int64, fileSize: Int64, mtime: Date,
                width: Int, height: Int, takenAt: Date?, camera: String?, lens: String?,
                iso: Int?, gpsLat: Double?, gpsLon: Double?, thumbKey: String,
                fNumber: Double? = nil, focalLength: Double? = nil,
                fileName: String? = nil, source: MediaSource = .file, photoID: String? = nil,
                favorite: Bool = false) {
        self.path = path
        self.rootID = rootID
        self.fileSize = fileSize
        self.mtime = mtime
        self.width = width
        self.height = height
        self.takenAt = takenAt
        self.camera = camera
        self.lens = lens
        self.iso = iso
        self.gpsLat = gpsLat
        self.gpsLon = gpsLon
        self.thumbKey = thumbKey
        self.fNumber = fNumber
        self.focalLength = focalLength
        self.fileName = fileName
        self.source = source
        self.photoID = photoID
        self.favorite = favorite
    }
}

/// 只读索引库。所有访问串行化，可以从扫描线程和界面线程同时调用。
public final class PhotoDatabase: @unchecked Sendable {
    var handle: OpaquePointer?
    let lock = NSLock()
    /// 只读第二连接：让特征比对这类长扫描不占写连接，界面读取不必等它结束。
    /// 打不开时退回主连接，行为不变。
    var readHandle: OpaquePointer?
    let readLock = NSLock()

    public init(url: URL) throws {
        var h: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &h, flags, nil) == SQLITE_OK, let opened = h else {
            let message = h.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开数据库"
            sqlite3_close(h)
            throw PhotoDatabaseError.open(message)
        }
        handle = opened
        // App 与 CLI 共用一个库，等锁而不是立刻报 SQLITE_BUSY。
        sqlite3_busy_timeout(opened, 5_000)
        try execute("PRAGMA journal_mode=WAL;")
        try execute("PRAGMA synchronous=NORMAL;")
        try migrate()
        // WAL 下读写可以并发；只读连接专门服务长扫描，打不开就保持 nil。
        var rh: OpaquePointer?
        if sqlite3_open_v2(url.path, &rh, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK {
            sqlite3_busy_timeout(rh, 5_000)
            readHandle = rh
        } else {
            sqlite3_close(rh)
            readHandle = nil
        }
    }

    deinit {
        sqlite3_close(readHandle)
        sqlite3_close(handle)
    }

    /// 所有以 asset_id 关联到照片的表；删照片或删文件夹时统一按这张清单清理。
    /// 公开给自检程序：数据库 schema 新增带 asset_id 的子表时必须同步登记到这里（`quarantine` 例外，保留用于还原）。
    public static let assetChildTables = [
        "asset_ai", "asset_tag", "asset_tag_rule", "asset_face", "asset_feature", "asset_edit",
        "asset_rule_rating", "asset_fingerprint",
    ]

    /// 按 400 个一组批量删除关联表里的行，避开 SQLite 的参数数量上限。
    @discardableResult
    func deleteRowsLocked(_ table: String, assetIDs: [Int64]) -> Bool {
        guard !assetIDs.isEmpty else { return true }
        var ok = true
        var index = 0
        let chunk = 400
        while index < assetIDs.count {
            let slice = assetIDs[index..<min(index + chunk, assetIDs.count)]
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, "DELETE FROM \(table) WHERE asset_id IN (\(placeholders));", -1, &stmt, nil) == SQLITE_OK {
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
        return ok
    }

    // MARK: - Helpers

    func asset(from stmt: OpaquePointer?) -> PhotoAsset {
        PhotoAsset(
            id: sqlite3_column_int64(stmt, 0),
            path: text(stmt, 1) ?? "",
            fileName: text(stmt, 2) ?? "",
            fileSize: sqlite3_column_int64(stmt, 3),
            mtime: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4)),
            width: Int(sqlite3_column_int(stmt, 5)),
            height: Int(sqlite3_column_int(stmt, 6)),
            takenAt: sqlite3_column_type(stmt, 7) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7)),
            camera: text(stmt, 8),
            lens: text(stmt, 9),
            iso: sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 10)),
            gpsLat: sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 11),
            gpsLon: sqlite3_column_type(stmt, 12) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 12),
            thumbKey: text(stmt, 13) ?? "",
            fNumber: sqlite3_column_type(stmt, 14) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 14),
            focalLength: sqlite3_column_type(stmt, 15) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 15),
            rating: Int(sqlite3_column_int(stmt, 16)),
            source: text(stmt, 17).flatMap(MediaSource.init(rawValue:)) ?? .file,
            photoID: text(stmt, 18),
            favorite: sqlite3_column_int(stmt, 19) != 0,
            albumNames: text(stmt, 20)?
                .split(separator: "\u{1F}")
                .map(String.init) ?? [],
            ocrText: text(stmt, 21).flatMap { $0.isEmpty ? nil : $0 },
            didOCR: sqlite3_column_type(stmt, 22) != SQLITE_NULL,
            visionLabels: text(stmt, 23)?
                .split(separator: "\n")
                .map(String.init) ?? [],
            aestheticScore: text(stmt, 24).flatMap { Double($0) },
            faceCount: text(stmt, 25).flatMap { Int($0) },
            didClassify: sqlite3_column_type(stmt, 26) != SQLITE_NULL,
            imageQuality: text(stmt, 27).flatMap(ImageQuality.init(payload:)),
            caption: text(stmt, 28).flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    func text(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let cString = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cString)
    }

    func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value { sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT) }
        else { sqlite3_bind_null(stmt, index) }
    }

    func bindDouble(_ stmt: OpaquePointer?, _ index: Int32, _ value: Double?) {
        if let value { sqlite3_bind_double(stmt, index, value) }
        else { sqlite3_bind_null(stmt, index) }
    }

    func bindVector(_ stmt: OpaquePointer?, _ index: Int32, _ vector: [Float]) {
        _ = vector.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(raw.count), SQLITE_TRANSIENT)
        }
    }

    func floatVector(_ stmt: OpaquePointer?, _ index: Int32) -> [Float] {
        guard let blob = sqlite3_column_blob(stmt, index) else { return [] }
        let bytes = Int(sqlite3_column_bytes(stmt, index))
        guard bytes >= MemoryLayout<Float>.size else { return [] }
        var vector = [Float](repeating: 0, count: bytes / MemoryLayout<Float>.size)
        _ = vector.withUnsafeMutableBytes { raw in
            memcpy(raw.baseAddress, blob, bytes)
        }
        return vector
    }

    func bindBytes(_ stmt: OpaquePointer?, _ index: Int32, _ bytes: [UInt8]) {
        guard !bytes.isEmpty else {
            sqlite3_bind_null(stmt, index)
            return
        }
        _ = bytes.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(raw.count), SQLITE_TRANSIENT)
        }
    }

    func byteBlob(_ stmt: OpaquePointer?, _ index: Int32) -> [UInt8]? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return [] }
        guard let pointer = sqlite3_column_blob(stmt, index) else { return [] }
        let buffer = pointer.assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: buffer, count: count))
    }

    /// 写事务统一入口：等锁失败或 BEGIN 失败时返回 false，调用方不得继续执行写语句。
    func beginImmediate() -> Bool {
        (try? execute("BEGIN IMMEDIATE;")) != nil
    }

    /// 提交或回滚：失败时一定 ROLLBACK，避免悬挂事务污染同一连接后续写入。
    @discardableResult
    func finishTransaction(_ ok: Bool) -> Bool {
        if ok, (try? execute("COMMIT;")) != nil { return true }
        _ = try? execute("ROLLBACK;")
        return false
    }

    func execute(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &errorPointer) == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? "SQL 执行失败"
            sqlite3_free(errorPointer)
            // 调用方多用 try? 吞掉错误，这里统一留一条日志，出问题时能追到具体语句。
            databaseLog.error("SQL 执行失败: \(message, privacy: .public) | \(sql, privacy: .public)")
            throw PhotoDatabaseError.execute(message)
        }
    }
}

public enum PhotoDatabaseError: LocalizedError {
    case open(String)
    case execute(String)

    public var errorDescription: String? {
        switch self {
        case .open(let message): return "打开索引失败：\(message)"
        case .execute(let message): return "索引操作失败：\(message)"
        }
    }
}
