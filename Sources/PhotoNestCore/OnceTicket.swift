import Foundation

/// PhotoKit 的图片回调可能被调用多次，这里保证 continuation 只恢复一次。
/// 文件扫描器与界面缩略图缓存共用同一实现，避免各留一份拷贝。
public final class OnceTicket: @unchecked Sendable {
    private var used = false
    private let lock = NSLock()

    public init() {}

    /// 第一次调用返回 true，之后恒返回 false。
    public func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}
