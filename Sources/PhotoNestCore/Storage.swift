import Foundation

/// 应用数据目录。索引和缩略图都放在 Application Support，不写进用户的照片目录。
public enum Storage {
    public static let supportDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let dir = base.appendingPathComponent("PhotoNest", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    public static let thumbnailDirectory: URL = {
        let dir = supportDirectory.appendingPathComponent("Thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// 隔离区：清理时文件先移到这里，随时能还原，不做真正的删除。
    public static var quarantineDirectory: URL {
        let dir = supportDirectory.appendingPathComponent("Quarantine", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static var databaseURL: URL {
        supportDirectory.appendingPathComponent("library.sqlite")
    }

    public static func thumbnailURL(for key: String) -> URL {
        thumbnailDirectory.appendingPathComponent(key + ".jpg")
    }

    /// 主体蒙版缓存：Vision 分割出的灰度图，按内容哈希命名，随编辑配方一起失效。
    public static var maskDirectory: URL {
        let dir = supportDirectory.appendingPathComponent("Masks", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func maskURL(for key: String) -> URL {
        maskDirectory.appendingPathComponent(key + ".png")
    }

    /// 还原编辑时顺手删掉蒙版，避免缓存目录里堆无用文件。
    public static func removeMask(key: String) {
        guard !key.isEmpty else { return }
        try? FileManager.default.removeItem(at: maskURL(for: key))
    }

    /// 人脸小头像缓存：人物面板用，按「照片 id + 人脸框」哈希命名。
    public static var faceDirectory: URL {
        let dir = supportDirectory.appendingPathComponent("Faces", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func faceURL(for key: String) -> URL {
        faceDirectory.appendingPathComponent(key + ".jpg")
    }

    /// 外部 Core ML 模型目录：用户自己把 .mlmodelc 放进来，App 不下载、不打包任何模型。
    public static var modelsDirectory: URL {
        let dir = supportDirectory.appendingPathComponent("Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// .mlmodel / .mlpackage 运行时编译后的缓存目录，避免每次启动都重新编译。
    public static var compiledModelsDirectory: URL {
        let dir = modelsDirectory.appendingPathComponent(".compiled", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 批量导出的默认落地目录：~/Pictures/PhotoNest Exports/20261215-1030/。
    /// 只写副本，不进用户原有的照片目录，避免干扰索引。
    public static func newExportDirectory(_ date: Date = Date()) -> URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let dir = pictures
            .appendingPathComponent("PhotoNest Exports", isDirectory: true)
            .appendingPathComponent(formatter.string(from: date), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// FNV-1a 64 位，足够生成稳定的缓存文件名，且不引入 CryptoKit 依赖。
    public static func hashKey(_ value: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }
}
