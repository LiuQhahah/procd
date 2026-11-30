import AppKit
import Darwin
import Foundation

// MARK: - 进程枚举

/// 一个进程的身份 = pid + 内核启动时刻。pid 会被复用，只靠 pid 会把两个进程算成一个。
struct ProcIdentity: Hashable {
    let pid: Int32
    let startMs: Int64
}

struct ProcInfo {
    var pid: Int32
    var ppid: Int32
    var name: String
    var path: String
    var startMs: Int64
    var bundle: String?
    var display: String?
    /// 上一次扫描观测到的累计 CPU 时间（ns）。
    /// 进程完全消失后 proc_pid_rusage 就失败了，所以退出事件只能用这个「最后一次观测值」。
    var lastCpuNs: Int64?
    /// 第一次观测到这个进程时的单调时钟读数（ns）与同一瞬间的墙钟（ms）。
    /// 用来把「观测期内的存活时长」算准 —— 墙钟会被 NTP 拨动，单调时钟不会。
    var firstSeenMonoNs: UInt64?
    var firstSeenWallMs: Int64?
}

enum ProcSys {
    /// 枚举当前所有可读进程。1.4ms / 500 进程，不需要任何权限。
    static func list() -> [ProcInfo] {
        var pids = [pid_t](repeating: 0, count: 8192)
        let n = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard n > 0 else { return [] }

        var out: [ProcInfo] = []
        out.reserveCapacity(Int(n))
        var pathBuf = [CChar](repeating: 0, count: 4096)

        for i in 0..<Int(n) {
            let pid = pids[i]
            if pid <= 0 { continue }
            var bsd = proc_bsdinfo()
            let sz = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, sz) == sz else { continue }

            var nm = bsd.pbi_name
            var cm = bsd.pbi_comm
            let nameRaw = cString(&nm)
            let commRaw = cString(&cm)
            let name = nameRaw.isEmpty ? commRaw : nameRaw

            var path = ""
            let r = pathBuf.withUnsafeMutableBufferPointer {
                proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
            }
            if r > 0 { path = String(cString: pathBuf) }

            out.append(ProcInfo(
                pid: pid,
                ppid: Int32(bitPattern: bsd.pbi_ppid),
                name: name,
                path: path,
                startMs: Int64(bsd.pbi_start_tvsec) * 1000 + Int64(bsd.pbi_start_tvusec) / 1000,
                bundle: nil,
                display: nil,
                lastCpuNs: nil
            ))
        }
        return out
    }

    /// argv（KERN_PROCARGS2）。只对同 uid 的进程有效，失败返回空。
    static func argv(pid: Int32, maxBytes: Int) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0, size <= 1 << 20 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return [] }
        guard size > MemoryLayout<Int32>.size else { return [] }

        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc > 0, argc < 4096 else { return [] }
        var i = MemoryLayout<Int32>.size
        // 跳过可执行文件路径
        while i < size, buf[i] != 0 { i += 1 }
        while i < size, buf[i] == 0 { i += 1 }

        var args: [String] = []
        var cur: [UInt8] = []
        var total = 0
        while i < size, args.count < Int(argc) {
            if buf[i] == 0 {
                if !cur.isEmpty {
                    let s = String(decoding: cur, as: UTF8.self)
                    args.append(s)
                    total += s.utf8.count + 1
                    cur.removeAll(keepingCapacity: true)
                    if total > maxBytes { break }
                } else if !args.isEmpty { break }
            } else { cur.append(buf[i]) }
            i += 1
        }
        return args
    }

    /// 累计 CPU 时间（ns）。活进程和僵尸都能读；已完全消失返回 nil。
    /// 只读一个 pid 的可执行路径；读不到返回 nil。
    static func execPath(pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = buf.withUnsafeMutableBufferPointer {
            proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
        }
        guard n > 0 else { return nil }
        return String(cString: buf)
    }

    /// 只读一个 pid 的启动时刻；进程不在（或已变成不可读）返回 nil。
    /// 用来判断「这个 pid 现在还是不是当初那个进程」—— pid 会被复用。
    static func startMs(pid: Int32) -> Int64? {
        var bsd = proc_bsdinfo()
        let sz = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, sz) == sz else { return nil }
        return Int64(bsd.pbi_start_tvsec) * 1000 + Int64(bsd.pbi_start_tvusec) / 1000
    }

    static func cpuNs(pid: Int32) -> Int64? {
        var info = rusage_info_v2()
        let r = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            proc_pid_rusage(pid, RUSAGE_INFO_V2,
                            UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: rusage_info_t?.self))
        }
        guard r == 0 else { return nil }
        return Int64(info.ri_user_time + info.ri_system_time)
    }

    /// GUI 进程的展示名和 bundle id。非 GUI / 无权限时返回 nil。
    static func appMeta(pid: Int32) -> (display: String?, bundle: String?) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return (nil, nil) }
        return (app.localizedName, app.bundleIdentifier)
    }
}
