import Darwin
import Foundation

// MARK: - 单实例锁

final class InstanceLock {
    private var fd: Int32 = -1

    /// 锁里记录的持锁进程 pid（读不到就是 nil）
    static func holderPid(path: String) -> Int32? {
        guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return Int32(s.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    init?(path: String) {
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true)
        fd = open(path, O_WRONLY | O_CREAT, 0o644)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            fd = -1
            return nil
        }
        ftruncate(fd, 0)
        let pid = String(ProcessInfo.processInfo.processIdentifier)
        _ = pid.withCString { Darwin.write(fd, $0, strlen($0)) }
    }

    func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    deinit { release() }
}

/// 只读打开数据库（--status / 启动时恢复身份用）。不存在就返回 nil，不创建。
///
/// 坑：**WAL 模式的库必须有 `-shm` 才能读，而只读连接无法创建它。**
/// 实测（C 直接调 API，库是 cp 出来的、只有 .db 没有 -shm 的副本）：
///
///   READONLY|NOMUTEX                    open rc=0，prepare **rc=14 "unable to open database file"**
///   READONLY|URI file:...?mode=ro       open rc=0，prepare **rc=14**（同上，只读建不了 -shm）
///   READWRITE|NOMUTEX                   prepare rc=0，正常读到 47610 行
///   READONLY|URI file:...?immutable=1   prepare rc=0 —— 但**不能用**：它告诉 SQLite
///                                       这个文件永不改变，会忽略 WAL，读到陈旧数据
///
/// 症状：`--status` 静默显示「事件总数 ?」，而且不会创建 -shm，所以下次还是同样结果，
/// 用户完全看不出是打开方式的问题。
///
/// 所以分两步：先按真正的只读打开（`-shm` 已存在时走这条，最干净），
/// 失败再退回读写打开 —— 后者能创建 -shm，且我们**一条写语句都不执行**。
