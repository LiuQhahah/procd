import AppKit
import Foundation

// MARK: - 事件

/// 一条原始事件。kind 决定哪些字段有意义。
struct Event {
    enum Kind: String {
        case procStart   // 一个进程出现（pid+start_ms 是它的身份）
        case procExit    // 一个进程消失
        case foreground  // 前台 App 切换
        case idleStart   // 用户进入空闲（超过阈值没有键鼠输入）
        case idleEnd     // 用户回来
        case lock        // 屏幕锁定 / 会话切走
        case unlock      // 解锁
        case sleep       // 系统睡眠
        case wake        // 系统唤醒
    }

    var tsMs: Int64           // 观测时刻
    var kind: Kind
    var pid: Int32?
    var ppid: Int32?
    var app: String?          // 展示名（GUI 用 localizedName，CLI 用进程名）
    var bundle: String?       // bundle id
    var path: String?         // 可执行文件路径
    var startMs: Int64?       // 内核记录的进程启动时刻（pid 复用靠它区分）
    var durationMs: Int64?    // procExit: start_ms → 退出
    var cpuMs: Int64?         // procExit: 累计 CPU 时间（user+system）
    var content: String?      // procStart: argv（JSON 数组）
    var src: Source

    /// 事件的来源。用 enum 而不是裸字符串：漏拼一个字母不会在编译期报错，
    /// 只会让下游按 src 过滤时静默少掉一类事件。
    enum Source: String {
        case scan       // 定时扫描进程表
        case kqueue     // kqueue NOTE_EXIT（精确退出时刻）
        case workspace  // NSWorkspace 通知（前台切换 / 会话切换）
        case idle       // HID 空闲判定
        case cgsession  // CGSession 锁屏状态
        case power      // 睡眠 / 唤醒
        case reconcile  // 启动时对账：补记 daemon 不在场期间死掉的进程
        case selftest   // --selftest 写进临时库的假事件
    }

    /// 只带 kind 和 src 的事件（锁屏/解锁/睡眠/唤醒/空闲起止）。
    /// 这些事件的 12 个字段里 9 个都是 nil，逐处手写会很容易漏掉或写错一个字段。
    static func simple(kind: Kind, src: Source, tsMs: Int64 = nowMs()) -> Event {
        Event(tsMs: tsMs, kind: kind, pid: nil, ppid: nil, app: nil, bundle: nil,
              path: nil, startMs: nil, durationMs: nil, cpuMs: nil, content: nil, src: src)
    }

    /// 从进程信息构造 procExit。kqueue 与扫描两条路都走它 ——
    /// 它们原先各自手写了 12 个字段，任何一次改字段都得记得改两处。
    static func procExit(info: ProcInfo, tsMs: Int64, src: Source, cpuNs: Int64?) -> Event {
        // duration 用**单调时钟**算，不用 tsMs - start_ms。
        //
        // 两个原因：
        //  1. `start_ms` 来自内核墙钟，`tsMs` 是我们的事件墙钟。NTP 一回拨，
        //     两者之差就凭空多出回拨量 —— 实测回拨 60 秒时，一个真实存活
        //     5000ms 的进程会被算成 65006ms。
        //  2. 时间戳单调性保护会把 tsMs 压住（`lastTsMs += 1`），压住的那段
        //     时间也不算真实流逝。
        //
        // 单调时钟（mach_absolute_time）不受 NTP 影响，只受开机时长影响。
        // 但 `start_ms` 是墙钟，没法直接换算，所以只能算「我们从第一次看见它
        // 到现在」的时长，再加上「内核说它比我们看到时已经活了多久」。
        // 后者在观测期内是固定值，不受回拨影响。
        let observedMs = observedDurationMs(
            firstSeenMonoNs: info.firstSeenMonoNs,
            firstSeenWallMs: info.firstSeenWallMs,
            startMs: info.startMs,
            nowMonoNs: monoNowNs()
        )
        return Event(tsMs: tsMs, kind: .procExit, pid: info.pid, ppid: info.ppid,
              app: info.display ?? info.name, bundle: info.bundle,
              path: info.path.isEmpty ? nil : info.path,
              startMs: info.startMs,
              // 没有单调时钟读数时退回墙钟差（老数据/边界情况）
              durationMs: observedMs ?? max(0, tsMs - info.startMs),
              cpuMs: cpuNs.map { $0 / 1_000_000 },
              content: nil, src: src)
    }

    func jsonLine() -> String {
        var parts: [String] = []
        parts.append("\"ts_ms\":\(tsMs)")
        parts.append("\"kind\":\"\(kind.rawValue)\"")
        if let pid { parts.append("\"pid\":\(pid)") }
        if let ppid { parts.append("\"ppid\":\(ppid)") }
        if let app { parts.append("\"app\":\"\(jsonEscape(app))\"") }
        if let bundle { parts.append("\"bundle\":\"\(jsonEscape(bundle))\"") }
        if let path { parts.append("\"path\":\"\(jsonEscape(path))\"") }
        if let startMs { parts.append("\"start_ms\":\(startMs)") }
        if let durationMs { parts.append("\"duration_ms\":\(durationMs)") }
        if let cpuMs { parts.append("\"cpu_ms\":\(cpuMs)") }
        if let content { parts.append("\"content\":\"\(jsonEscape(content))\"") }
        parts.append("\"src\":\"\(src.rawValue)\"")
        return "{" + parts.joined(separator: ",") + "}"
    }
}

func jsonEscape(_ s: String) -> String {
    var out = String()
    out.reserveCapacity(s.utf8.count + 8)
    for u in s.unicodeScalars {
        switch u {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default:
            if u.value < 0x20 { out += String(format: "\\u%04x", u.value) }
            else { out.unicodeScalars.append(u) }
        }
    }
    return out
}
