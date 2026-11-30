import AppKit
import CoreGraphics
import Darwin
import Foundation
import IOKit
import SQLite3

// procd — 只做一件事：把「进程的生死、前台切换、用户空闲/锁屏/睡眠」这些原始事件采集下来，落成数据。
// 不聚合、不统计、不分析、不出报表。下游随便读。
//
// 与 activityd 同一个设计哲学：一条事件 = 一次发生，不合并、不去重、不抽样。

let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 事件时间戳（毫秒）。
///
/// 用墙钟而不是单调时钟，因为下游要按本地日期分组（`date(ts_ms/1000,'unixepoch','localtime')`）。
/// 但墙钟会被 NTP 往回拨 —— 一旦时间倒退，后面所有事件的 ts_ms 就不再单调，
/// 下游那些 `WHERE e.ts_ms > s.ts_ms` 的配对逻辑会漏掉事件、区间算成负数。
///
/// 时间戳必须单调递增：`ts_ms >` 是配对的依据（「上一条 idleStart 之后的第一条
/// idleEnd」），一旦倒退，配对逻辑会静默错乱。
///
/// 但单调**不能靠给每个事件 +1ms 硬顶**。早先的写法是「倒退就 lastTsMs += 1」，
/// 问题是它永远追不回来 —— 墙钟往回拨了 60 秒，此后所有时间戳都永久慢 60 秒，
/// `duration_ms`（用内核的真实墙钟 `start_ms` 减）会虚增 60 秒。
///
/// 也**不能靠累积一个只增不减的偏移量**。试过 `tsSkew += need` 的写法，
/// 注释当时声称「墙钟追回来时偏移自然归零」—— 那句话是错的：tsSkew 没有任何
/// 归零路径。实测墙钟回拨 60 秒后跑 1 小时，tsSkew 恒为 59001，
/// 时间戳永久**超前**墙钟 59 秒，`duration_ms` 从「虚增 12.8 倍」的坑
/// 换成了另一个方向的永久误差。
///
/// 现在的做法：`lastTsMs = max(wall, lastTsMs + 1)`。
/// 倒退期间时间戳被压住（保证单调），墙钟一旦追回来就自动恢复真实时刻，
/// 不留下任何永久偏移。实测：回拨 60 秒后跑 1 小时，最终偏移 0ms，
/// `duration_ms` 误差 1ms；NTP 抖动（每 7 拍倒退 30ms、200 拍）最终偏移也是 0ms。
private let tsLock = NSLock()
private var lastTsMs: Int64 = 0
/// 是否已经因为倒退而压住过时间戳（只用于日志去重）
private var tsClamped = false

/// 时间戳单调化的**纯函数**核心。抽出来是为了能被自检直接断言 ——
/// 原来的写法把墙钟读取和状态更新焊在一起，测一次要等 NTP 真去拨钟。
///
/// 返回 (本拍时间戳, 新的 lastTsMs, 新的 tsClamped)。
/// 不变量：返回值严格大于传入的 lastTs（除非两者都是 0 的初始状态）。
func nextTs(wall: Int64, last: Int64, clamped: Bool) -> (ts: Int64, last: Int64, clamped: Bool) {
    if wall < last {
        // 墙钟倒退了。压到 last + 1，保证严格单调。
        return (last + 1, last + 1, true)
    }
    // 墙钟正常前进（或刚好追回到 last 之后）：直接用真实时刻。
    // 这行同时承担「解压」—— 追回来之后不再有任何补偿量残留。
    let recovered = clamped && wall > last + 1000
    return (wall, wall, recovered ? false : clamped)
}

func nowMs() -> Int64 {
    let wall = Int64(Date().timeIntervalSince1970 * 1000)
    tsLock.lock()
    defer { tsLock.unlock() }

    let (ts, newLast, newClamped) = nextTs(wall: wall, last: lastTsMs, clamped: tsClamped)
    if newClamped && !tsClamped {
        log("⚠ 检测到系统时间倒退 \(lastTsMs - wall)ms（NTP 校时？），时间戳已被压住以保证单调；墙钟追回后会自动恢复真实时刻")
    } else if tsClamped && !newClamped {
        log("✓ 系统时间已追回，时间戳恢复真实时刻")
    }
    lastTsMs = newLast
    tsClamped = newClamped
    return ts
}

// MARK: - 单调时钟

/// mach_absolute_time 的 ns 换算比例（只算一次）。
private let monoTimebase: Double = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return tb.denom == 0 ? 1 : Double(tb.numer) / Double(tb.denom)
}()

/// 单调时钟读数（ns，自开机起）。不受 NTP 拨钟影响。
func monoNowNs() -> UInt64 { mach_absolute_time() }

/// 单调时钟纳秒差 → 毫秒。
func monoNsToMs(_ ns: UInt64) -> Int64 { Int64(Double(ns) * monoTimebase / 1_000_000) }

/// 毫秒 → 单调时钟 tick 数。`mach_absolute_time` 的单位**不是**纳秒
/// （本机 timebase 是 125/3，即 1 tick ≈ 41.67ns），所以测试里想造
/// 「过了 N 毫秒」必须换算成 tick，不能直接拿毫秒当 tick 用 ——
/// 我第一版自检就是这么写错的：传 4e9 想表示 4 秒，实得 166 秒。
func monoMsToTicks(_ ms: Int64) -> UInt64 {
    guard monoTimebase > 0 else { return UInt64(max(0, ms)) * 1_000_000 }
    return UInt64(Double(max(0, ms)) * 1_000_000 / monoTimebase)
}

/// 用单调时钟算「我们看见这个进程以来它活了多久」，再加上「内核说它在我们
/// 第一次看见它时已经活了多久」。
///
/// 抽成纯函数是为了能被自检直接断言：喂固定的 mono/wall 差值，验证回拨
/// 窗口内算出来的时长不会被墙钟污染。原来这段逻辑焊在 `Event.procExit` 里，
/// 只能靠真的去拨系统时钟来测。
///
/// 任一参数缺失时返回 nil，调用方退回墙钟差。
func observedDurationMs(firstSeenMonoNs: UInt64?, firstSeenWallMs: Int64?,
                        startMs: Int64, nowMonoNs: UInt64) -> Int64? {
    guard let mono = firstSeenMonoNs, let wall = firstSeenWallMs else { return nil }
    let elapsed = monoNsToMs(nowMonoNs &- mono)
    // 内核墙钟说它在我们第一次看见它时已经活了多久
    let ageAtFirstSight = max(0, wall - startMs)
    return max(0, ageAtFirstSight + elapsed)
}

func log(_ msg: String) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    FileHandle.standardError.write("[\(f.string(from: Date()))] \(msg)\n".data(using: .utf8)!)
}

/// 把定长 C 字符元组转成 String（pbi_name / pbi_comm 都是这种类型）
func cString<T>(_ tuple: inout T) -> String {
    withUnsafeBytes(of: &tuple) { raw in
        guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return "" }
        return String(cString: base)
    }
}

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

// MARK: - 配置

struct Config {
    var dbPath: String = NSString(string: "~/.local/share/procd/procd.db").expandingTildeInPath
    var jsonlDir: String = NSString(string: "~/.local/share/procd").expandingTildeInPath
    var writeJSONL: Bool = true
    var writeSQLite: Bool = true
    var scanMs: Int = 1000            // 进程表扫描间隔
    var idleSec: Int = 60             // 空闲判定阈值
    /// 是否记录命令行。**默认关闭**：命令行里经常带着 token、密码、
    /// 本地路径、内部 URL，而「用户用了哪些软件、用了多久」这个目标并不需要它。
    /// 需要时用 --argv 显式打开。
    var captureArgv: Bool = false
    var argvMaxBytes: Int = 2048
    var watchForeground: Bool = true
    var watchIdle: Bool = true
}

/// 启动模式。用 enum 而不是把 "help" 塞进名为 err 的字符串里 ——
/// 那样 main 里必须用 `err == "help"` 去分辨，读起来像错误处理，实际是正常路径。
enum Mode {
    case run          // 正常采集
    case status       // 只打印状态后退出
    case selftest     // 跑自检
    case help         // 打印用法
    case badArgument(String)
}

func parseArgs() -> (Config, Mode) {
    var cfg = Config()
    var mode: Mode = .run
    var i = 1
    let a = CommandLine.arguments

    /// 取下一个参数作为值。拒绝以 `--` 开头的值 —— 那几乎肯定是用户漏写了
    /// 前一个 flag 的参数，把后面的 flag 当成了值。
    ///
    /// 实测踩到：`procd --db --only-jsonl --jsonl-dir /tmp/x` 会在 /tmp/x 下
    /// 建一个名叫 `--only-jsonl` 的 SQLite 库（连同 -wal/-shm），
    /// 而 `--only-jsonl` 本身没生效（SQLite 照写）。用户以为自己只写了 JSONL。
    func takeValue(_ flag: String) -> String? {
        i += 1
        guard i < a.count else { return nil }
        guard !a[i].hasPrefix("--") else { return nil }
        return a[i]
    }

    while i < a.count {
        switch a[i] {
        case "--db":
            guard let v = takeValue("--db") else { return (cfg, .badArgument("--db 缺少路径")) }
            cfg.dbPath = NSString(string: v).expandingTildeInPath
        case "--jsonl-dir":
            guard let v = takeValue("--jsonl-dir") else { return (cfg, .badArgument("--jsonl-dir 缺少路径")) }
            cfg.jsonlDir = NSString(string: v).expandingTildeInPath
        case "--scan-ms":
            guard let v = takeValue("--scan-ms"), let n = Int(v) else {
                return (cfg, .badArgument("--scan-ms 需要一个整数（毫秒）"))
            }
            cfg.scanMs = max(200, n)
        case "--idle-sec":
            guard let v = takeValue("--idle-sec"), let n = Int(v) else {
                return (cfg, .badArgument("--idle-sec 需要一个整数（秒）"))
            }
            cfg.idleSec = max(5, n)
        case "--argv-max-bytes":
            guard let v = takeValue("--argv-max-bytes"), let n = Int(v) else {
                return (cfg, .badArgument("--argv-max-bytes 需要一个整数（字节）"))
            }
            cfg.argvMaxBytes = max(64, n)
        case "--argv": cfg.captureArgv = true
        case "--no-argv": cfg.captureArgv = false
        case "--no-foreground": cfg.watchForeground = false
        case "--no-idle": cfg.watchIdle = false
        case "--only-sqlite": cfg.writeJSONL = false
        case "--only-jsonl": cfg.writeSQLite = false
        case "--selftest": mode = .selftest
        case "--status": mode = .status
        case "--help", "-h": return (cfg, .help)
        default: return (cfg, .badArgument(a[i]))
        }
        i += 1
    }
    return (cfg, mode)
}

// MARK: - Sink

protocol Sink: AnyObject {
    /// 返回 false 表示这批没写进去（比如拿不到写锁），调用方应把事件放回缓冲重试。
    @discardableResult func write(_ events: [Event]) -> Bool
    func flush()
    func close()
}

// MARK: SQLite

final class SQLiteSink: Sink {
    private var db: OpaquePointer?
    private var insert: OpaquePointer?

    init?(path: String) {
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(),
            withIntermediateDirectories: true)
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            log("sqlite open failed: \(path)")
            closeQuietly()   // open 失败时 sqlite 仍可能分配了句柄
            return nil
        }
        // 等锁而不是立刻失败。activityd 那边实测遇到过 4 次真实的
        // "database is locked"（--status / 别的 sqlite3 客户端在读写时），
        // 没有这个超时，整批事件会被静默丢掉。
        sqlite3_busy_timeout(db, 5000)
        exec("PRAGMA journal_mode=WAL;")
        exec("PRAGMA synchronous=NORMAL;")
        if let stale = Self.staleTables(db) {
            log("""

            ✗ 这个库的表结构和当前版本对不上：
                \(path)
                不认识的表: \(stale.joined(separator: ", "))

              当前版本只写 event 一张表。这些表不会被改动，但新事件也写不进去。

              要么换个库：
                  procd --db '\(path).new'
              要么归档旧的，从头开始：
                  mv '\(path)' '\(path).bak'
                  rm -f '\(path)-wal' '\(path)-shm'
            """)
            closeQuietly()
            return nil
        }
        exec("""
        CREATE TABLE IF NOT EXISTS event(
          id          INTEGER PRIMARY KEY AUTOINCREMENT,
          ts_ms       INTEGER NOT NULL,
          kind        TEXT    NOT NULL,
          pid         INTEGER,
          ppid        INTEGER,
          app         TEXT,
          bundle      TEXT,
          path        TEXT,
          start_ms    INTEGER,
          duration_ms INTEGER,
          cpu_ms      INTEGER,
          content     TEXT,
          src         TEXT    NOT NULL
        );
        """)
        // CREATE TABLE IF NOT EXISTS 对「表已存在但列不对」是静默无操作的，
        // 之后建索引/预处理语句才会报 "no such column: pid" —— 那个报错根本
        // 指不出真正的原因（多半是误指到了 activityd 的库）。这里提前讲清楚。
        if let missing = Self.missingColumns(db) {
            log("""

            ✗ 这个库已经有一个 event 表，但缺这些列：
                \(path)
                缺少: \(missing.joined(separator: ", "))

              多半是误指到了别的工具的数据库（比如 activityd 的 activity.db）。
              两边的 event 表结构不同，不能共用。

              换个库：
                  procd --db ~/.local/share/procd/procd.db
              或者归档旧的，从头开始：
                  mv '\(path)' '\(path).bak'
                  rm -f '\(path)-wal' '\(path)-shm'
            """)
            closeQuietly()
            return nil
        }
        exec("CREATE INDEX IF NOT EXISTS idx_event_ts ON event(ts_ms);")
        exec("CREATE INDEX IF NOT EXISTS idx_event_kind_ts ON event(kind, ts_ms);")
        exec("CREATE INDEX IF NOT EXISTS idx_event_pid_start ON event(pid, start_ms);")
        exec("CREATE INDEX IF NOT EXISTS idx_event_app_ts ON event(app, ts_ms);")
        let sql = """
        INSERT INTO event(ts_ms,kind,pid,ppid,app,bundle,path,start_ms,duration_ms,cpu_ms,content,src)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &insert, nil) == SQLITE_OK else {
            log("prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            closeQuietly()
            return nil
        }
    }

    /// 初始化失败的各个出口都要关掉句柄。主流程紧接着就 exit，泄漏本来无害，
    /// 但 --db 指向坏库时这个类可能在别的调用点被重试，留着句柄会一直占着文件锁。
    private func closeQuietly() {
        if let insert { sqlite3_finalize(insert) }
        if let db { sqlite3_close(db) }
        insert = nil
        db = nil
    }

    /// 库里已有 event 之外的业务表 → 不是本版本建的库，拒绝启动而不是静默写不进去。
    static func staleTables(_ db: OpaquePointer?) -> [String]? {
        var st: OpaquePointer?
        let sql = """
        SELECT name FROM sqlite_master
        WHERE type='table'
          AND name NOT LIKE 'sqlite_%'
          AND name != 'event'
        ORDER BY name;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        var found: [String] = []
        while sqlite3_step(st) == SQLITE_ROW {
            if let c = sqlite3_column_text(st, 0) { found.append(String(cString: c)) }
        }
        return found.isEmpty ? nil : found
    }

    /// event 表存在但缺列（schema 来自别的工具或旧版本）→ 返回缺的列名。
    /// 表不存在或列齐全都返回 nil。
    static func missingColumns(_ db: OpaquePointer?) -> [String]? {
        let required = ["ts_ms", "kind", "pid", "ppid", "app", "bundle", "path",
                        "start_ms", "duration_ms", "cpu_ms", "content", "src"]
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(event);", -1, &st, nil) == SQLITE_OK
        else { return nil }
        defer { sqlite3_finalize(st) }
        var have = Set<String>()
        var rows = 0
        while sqlite3_step(st) == SQLITE_ROW {
            rows += 1
            if let c = sqlite3_column_text(st, 1) { have.insert(String(cString: c)) }
        }
        if rows == 0 { return nil }   // 表不存在，下面 CREATE 会建对
        let missing = required.filter { !have.contains($0) }
        return missing.isEmpty ? nil : missing
    }

    private func exec(_ sql: String) {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            log("sql error: \(String(cString: sqlite3_errmsg(db))) for \(sql.prefix(60))")
        }
    }

    @discardableResult
    func write(_ events: [Event]) -> Bool {
        guard let insert else { return false }
        // BEGIN 失败说明拿不到写锁（已经由 busy_timeout 等过 5 秒）。
        // 这时不能再往下走：每行会退化成自动提交，失败时静默丢数据。
        guard sqlite3_exec(db, "BEGIN;", nil, nil, nil) == SQLITE_OK else {
            log("BEGIN 失败，本批 \(events.count) 条事件放回缓冲重试: " +
                String(cString: sqlite3_errmsg(db)))
            return false
        }
        var failed = false
        for e in events {
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            sqlite3_bind_int64(insert, 1, e.tsMs)
            bindText(insert, 2, e.kind.rawValue)
            bindInt(insert, 3, e.pid)
            bindInt(insert, 4, e.ppid)
            bindText(insert, 5, e.app)
            bindText(insert, 6, e.bundle)
            bindText(insert, 7, e.path)
            bindInt64(insert, 8, e.startMs)
            bindInt64(insert, 9, e.durationMs)
            bindInt64(insert, 10, e.cpuMs)
            bindText(insert, 11, e.content)
            bindText(insert, 12, e.src.rawValue)
            if sqlite3_step(insert) != SQLITE_DONE {
                // 失败后必须 reset，否则语句停在「未完成」状态，
                // 后面的 COMMIT 会报 "cannot commit transaction - SQL statements in progress"，
                // 整批被回滚 —— 明明只坏了一行，结果全丢。
                log("insert failed: \(String(cString: sqlite3_errmsg(db)))")
                sqlite3_reset(insert)
                failed = true
            }
        }
        // 中途有行失败：整批回滚并交回缓冲重试，而不是提交一个残缺的批次。
        // 只提交成功的那些行会让「procStart 有、procExit 没有」这种半截数据留在库里。
        if failed {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            return false
        }
        if sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
            log("COMMIT 失败，回滚本批: " + String(cString: sqlite3_errmsg(db)))
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            return false
        }
        return true
    }

    func flush() {}

    func close() {
        if let insert { sqlite3_finalize(insert) }
        sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
        sqlite3_close(db)
        insert = nil
        db = nil
    }

    private func bindText(_ st: OpaquePointer?, _ i: Int32, _ v: String?) {
        if let v { sqlite3_bind_text(st, i, v, -1, SQLITE_TRANSIENT) }
        else { sqlite3_bind_null(st, i) }
    }

    private func bindInt(_ st: OpaquePointer?, _ i: Int32, _ v: Int32?) {
        if let v { sqlite3_bind_int(st, i, v) } else { sqlite3_bind_null(st, i) }
    }

    private func bindInt64(_ st: OpaquePointer?, _ i: Int32, _ v: Int64?) {
        if let v { sqlite3_bind_int64(st, i, v) } else { sqlite3_bind_null(st, i) }
    }
}

// MARK: JSONL

final class JSONLSink: Sink {
    private let dir: String
    private var fd: Int32 = -1
    private var day: String = ""
    private let fmt: DateFormatter

    init(dir: String) {
        self.dir = dir
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        fmt.locale = Locale(identifier: "en_US_POSIX")
    }

    /// O_APPEND：每次 write() 由内核原子追加到文件末尾，多进程同时写也不会交错出半行。
    private func rotateIfNeeded() {
        let d = fmt.string(from: Date())
        if d == day, fd >= 0 { return }
        if fd >= 0 { Darwin.close(fd) }
        let path = (dir as NSString).appendingPathComponent("events-\(d).jsonl")
        fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if fd < 0 { log("JSONL 打不开: \(path)") }
        day = d
    }

    @discardableResult
    func write(_ events: [Event]) -> Bool {
        guard !events.isEmpty else { return true }
        rotateIfNeeded()
        guard fd >= 0 else { return false }
        var buf = String()
        buf.reserveCapacity(events.count * 220)
        for e in events { buf += e.jsonLine(); buf += "\n" }
        guard let data = buf.data(using: .utf8) else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            var off = 0
            let n = raw.count
            while off < n {
                let w = Darwin.write(fd, raw.baseAddress!.advanced(by: off), n - off)
                if w <= 0 {
                    if errno == EINTR { continue }
                    log("JSONL 写入失败: errno \(errno)")
                    return false
                }
                off += w
            }
            return true
        }
    }

    func flush() { if fd >= 0 { fsync(fd) } }

    func close() {
        if fd >= 0 { fsync(fd); Darwin.close(fd); fd = -1 }
    }
}

/// 把一批事件同时写进多个 sink（SQLite + JSONL）。
///
/// 关键：每个 sink 各自维护「还没写成功的事件」。谁失败谁自己留着下一轮重试，
/// 写成功的 sink 不会因为别人失败而被重写一遍。
///
/// 早先的写法是「任一 sink 失败就返回 false，由 EventBuffer 把**整批**放回队首」。
/// 那样已经写成功的 sink 会再收到同一批 —— 实测 JSONL 目录不可写时，
/// SQLite 侧 6 秒内被写入 3479 行 procStart，而唯一身份只有 582 个（6 倍重复）。
/// 这是永久性污染：JSONL 只追加，事后无法区分哪些是重复写入的。
/// 加 `UNIQUE(ts_ms, kind)` 也救不了 —— 同一个毫秒内同 kind 的多条事件是合法的
/// （实测生产库有 6822 组，加唯一约束会误杀 16098 行）。
final class MultiSink: Sink {
    private let sinks: [Sink]
    /// 与 sinks 一一对应的待重试队列。非空表示这个 sink 上一批没写成功。
    private var retry: [[Event]]
    private let lock = NSLock()
    /// 单个 sink 的待重试队列上限。超了就丢最老的并计数。
    private let backlogCap = 20_000
    /// 累积的重复写入风险计数（sink 长期写不进去时队列会一直涨）
    private var backlogDropped = 0

    init(_ sinks: [Sink]) {
        self.sinks = sinks
        self.retry = Array(repeating: [], count: sinks.count)
    }

    @discardableResult
    func write(_ events: [Event]) -> Bool {
        lock.lock()
        // 把每个 sink 欠着的批次取出来，和本批合并
        var batches: [[Event]] = []
        batches.reserveCapacity(sinks.count)
        for i in sinks.indices {
            if retry[i].isEmpty {
                batches.append(events)
            } else {
                var merged = retry[i]
                merged.append(contentsOf: events)
                batches.append(merged)
                retry[i] = []
            }
        }
        lock.unlock()

        var allOK = true
        for i in sinks.indices {
            if sinks[i].write(batches[i]) { continue }
            allOK = false
            // 只把这个 sink 的批次留着重试，别的 sink 不受影响。
            // 但重试队列必须封顶：sink 永久写不进去时（磁盘满、目录被删），
            // 无上限重试会吃光内存，比丢数据更糟。
            lock.lock()
            if batches[i].count > backlogCap {
                let drop = batches[i].count - backlogCap
                // 丢最老的（新的更接近当下）
                retry[i] = Array(batches[i].dropFirst(drop))
                backlogDropped += drop
                let total = backlogDropped
                lock.unlock()
                if total == drop || total % 1000 < drop {
                    log("⚠ 重试队列超过 \(backlogCap) 条，已丢弃 \(drop) 条（累计 \(total) 条）—— 检查磁盘空间和目录权限")
                }
            } else {
                retry[i] = batches[i]
                lock.unlock()
            }
        }
        return allOK
    }

    /// 还没写成功的事件总数（--status 用）
    var backlog: Int {
        lock.lock(); defer { lock.unlock() }
        return retry.reduce(0) { $0 + $1.count }
    }

    /// 因为重试队列封顶而被丢弃的事件总数（--status 用）
    var droppedTotal: Int {
        lock.lock(); defer { lock.unlock() }
        return backlogDropped
    }

    /// 每个 sink 各自 flush。写失败过的 sink 由 write() 自己重试，这里只管刷盘。
    func flush() {
        lock.lock()
        let hasBacklog = retry.contains { !$0.isEmpty }
        lock.unlock()
        if hasBacklog { return }   // 还有欠账时刷盘没意义，等写成功再说
        for s in sinks { s.flush() }
    }

    func close() {
        // 关闭前尽力把欠着的批次再写一次
        lock.lock()
        let pending = retry
        retry = Array(repeating: [], count: sinks.count)
        lock.unlock()
        for i in sinks.indices where !pending[i].isEmpty {
            sinks[i].write(pending[i])
        }
        for s in sinks { s.close() }
    }
}

// MARK: - 缓冲

/// 事件先进内存缓冲，由**独立 IO 队列**上的定时器批量落库。
/// 采集侧（扫描队列 / kqueue 队列 / 主 run loop）只 append，永不碰 IO。
final class EventBuffer {
    private var pending: [Event] = []
    private let lock = NSLock()
    private let sink: Sink
    private let capacity: Int
    /// 溢出丢弃计数。静默丢事件是最坏的一种失败 —— 库看起来正常，数据却有洞。
    /// 攒够一批就写进日志，让「丢了」这件事至少是可见的。
    private var dropped = 0
    private var lastDropLog = Date.distantPast
    /// 累计丢弃总数（跨日志批次累加）。`dropped` 每次写日志后清零，
    /// 所以「一共丢了多少」只能看这个 —— 它是回归测试的断言对象。
    private(set) var droppedTotal = 0

    /// `capacity` 可注入：回归测试要用几十条的容量去触发溢出路径，
    /// 否则测一次要 append 五万条。
    init(sink: Sink, capacity: Int = 50_000) {
        self.sink = sink
        self.capacity = max(2, capacity)
    }

    /// 缓冲超容量时丢最老的（新的更接近当下，价值更高），并累计丢弃数。
    /// **必须在持锁状态下调用。** 返回本次需要写进日志的丢弃总数（无需写日志时为 nil）。
    ///
    /// append 和 flush 的溢出路径都必须走这里，否则两条路径的策略会分叉 ——
    /// 曾经 append 丢最老、flush 回灌时丢最新，而后者既不计数也不打日志，
    /// 于是「丢数据」这件事在日志里完全看不见。
    private func trimLocked() -> Int? {
        guard pending.count > capacity else { return nil }
        // 一次丢到 90%，而不是只丢溢出的那几条。
        //
        // removeFirst 是 O(n)，而 Event 的 stride 是 152 字节 —— 50000 条 = 7.1 MiB。
        // 每次只丢 1 条的话，持续溢出期间**每一轮 append 都要搬 7 MiB**，
        // 而且是在持锁状态下搬：扫描队列、kqueue 队列、主 run loop 的 append
        // 全部被阻塞。实测 2000 次 append + removeFirst(1) 耗时 361.6ms，
        // 单次 180.8µs，每秒 500 事件时占 9.0% 单核。
        // 丢到 90% 把这个成本摊到 5000 次 append 上。
        let target = capacity - capacity / 10
        let excess = pending.count - target
        pending.removeFirst(excess)
        dropped += excess
        droppedTotal += excess

        let now = Date()
        guard now.timeIntervalSince(lastDropLog) > 10 else { return nil }
        lastDropLog = now
        let n = dropped
        dropped = 0
        return n
    }

    func append(_ e: Event) {
        lock.lock()
        pending.append(e)
        let toLog = trimLocked()
        lock.unlock()
        if let n = toLog {
            log("⚠ 事件缓冲溢出，已丢弃 \(n) 条（写库跟不上？检查日志里有没有锁竞争）")
        }
    }

    func flush() {
        lock.lock()
        guard !pending.isEmpty else { lock.unlock(); return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        lock.unlock()

        // 写失败时**不**在这里回灌。
        // 回灌整批会让已经写成功的 sink 再写一遍（MultiSink 修复前实测 6 倍重复）。
        // 现在由 MultiSink 为每个失败的 sink 单独保留待重试批次，
        // 所以这里只要把批次交出去就行，丢了也不会真丢。
        if !sink.write(batch) {
            // 只有一种情况要告警：sink 长期写不进去，重试队列一直涨。
            // 具体丢了多少由 MultiSink 自己统计。
            log("⚠ 本批 \(batch.count) 条事件写入失败，已交给 sink 重试队列（检查磁盘空间/权限/锁竞争）")
            return
        }
        sink.flush()
    }

    func close() {
        flush()
        sink.close()
    }
}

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

// MARK: - 退出监听（kqueue NOTE_EXIT）

/// 每个 pid 一个 kevent，进程一退出立刻收到事件 —— 退出时刻精确到毫秒，
/// 不用等下一轮扫描，也不会有「扫描间隔内起停」被漏掉。
///
/// 去重的键是**进程身份** `(pid, startMs)`，不是 pid。原因：
/// pid 会被系统复用。若只按 pid 记录，一个 pid 上先后跑过两个进程时会串味 ——
/// 旧进程的 NOTE_EXIT 事件还在队列里没读走，pid 已经被新进程占用，
/// 于是这条退出事件会被错误地记到**新进程**头上（新进程其实还活着），
/// 而新进程真正的退出则永远不会被上报。kern.maxproc 是 8000，
/// 一次 `make -j8` 就能把 pid 计数器绕一圈，不是理论风险。
final class ExitWatcher {
    private let kq: Int32
    private let buf: EventBuffer
    private let queue = DispatchQueue(label: "local.procd.kqueue", qos: .utility)
    private var source: DispatchSourceRead?

    /// 正在监听的进程，键是进程身份。
    ///
    /// 注意：**不管 NOTE_EXIT 有没有注册成功，进程都要留在这张表里**。
    /// 注册失败（多半是注册前就死了）的进程，退出只能靠扫描兜底；
    /// 如果因为它没注册上就不入表，扫描侧就无法区分「kqueue 已经报过了」
    /// 和「kqueue 从来没注册上」—— 前者会导致重复上报，后者会导致永久丢失。
    /// 这个区分由下面的 `reported` 集合负责，不靠每个条目的注册状态。
    private var watched: [ProcIdentity: ProcInfo] = [:]
    /// kqueue 已经上报过退出的进程身份。扫描看到它就不再重复上报。
    private var reported: Set<ProcIdentity> = []
    private let lock = NSLock()

    init(buf: EventBuffer) {
        self.buf = buf
        self.kq = kqueue()
    }

    func start() {
        guard kq >= 0 else { log("✗ kqueue 创建失败"); return }
        let src = DispatchSource.makeReadSource(fileDescriptor: kq, queue: queue)
        src.setEventHandler { [weak self] in self?.drain() }
        src.resume()
        source = src
    }

    /// 注册 NOTE_EXIT。逐个注册而不是批量 —— 批量里只要有一个 pid 已失效，
    /// 整个 kevent 调用就返回 ENOENT（errno 3），一个都注册不上（实测）。
    ///
    /// 无论注册成功与否，进程都会进 `watched`；失败的那些 hasKqueue=false，
    /// 退出交给扫描兜底。这样扫描侧永远能拿到正确的判定依据。
    func watch(_ infos: [ProcInfo]) {
        guard !infos.isEmpty else { return }
        for info in infos {
            if kq >= 0 {
                // 同一个 pid 若之前注册过（pid 被复用），先删掉旧注册，
                // 否则 EV_ADD 会复用旧注册、把新进程的退出挂在旧身份上。
                var del = Darwin.kevent(
                    ident: UInt(info.pid), filter: Int16(EVFILT_PROC),
                    flags: UInt16(EV_DELETE), fflags: 0, data: 0, udata: nil)
                _ = kevent(kq, &del, 1, nil, 0, nil)

                var ch = Darwin.kevent(
                    ident: UInt(info.pid), filter: Int16(EVFILT_PROC),
                    flags: UInt16(EV_ADD | EV_ENABLE),
                    fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
                // 注册失败通常是进程刚好退出了 —— 交给扫描兜底，不算错误。
                // 不关心返回值：不管成没成功，进程都已进 watched，
                // 「kqueue 报过没有」由 reported 集合记录，与注册结果无关。
                _ = kevent(kq, &ch, 1, nil, 0, nil)
            }
            let id = ProcIdentity(pid: info.pid, startMs: info.startMs)
            lock.lock()
            watched[id] = info
            lock.unlock()
        }
    }

    /// 更新已监听进程的最后一次 CPU 观测值（扫描每轮调用）。
    /// 只在身份完全一致时更新 —— 否则会把新进程的 CPU 写到旧进程记录上。
    func updateSnapshots(_ infos: [ProcInfo]) {
        lock.lock()
        for info in infos {
            let id = ProcIdentity(pid: info.pid, startMs: info.startMs)
            if var e = watched[id] {
                e.lastCpuNs = info.lastCpuNs
                // 第一次看见它的时刻也要同步：退出事件用单调时钟算时长
                if e.firstSeenMonoNs == nil { e.firstSeenMonoNs = info.firstSeenMonoNs }
                if e.firstSeenWallMs == nil { e.firstSeenWallMs = info.firstSeenWallMs }
                watched[id] = e
            }
        }
        lock.unlock()
    }

    /// 扫描侧发现了消失的进程，来认领这条退出记录。
    /// 返回 true 表示由扫描负责上报；false 表示 kqueue 已经报过了，跳过。
    func claimForScan(_ info: ProcInfo) -> Bool {
        let id = ProcIdentity(pid: info.pid, startMs: info.startMs)
        lock.lock()
        defer { lock.unlock() }
        watched.removeValue(forKey: id)
        if reported.remove(id) != nil { return false }
        return true
    }

    /// 从 kqueue 取事件。kevent 只给出 pid，所以要回查进程表确认
    /// 「这个 pid 现在还是不是当初注册的那个进程」。
    private func drain() {
        var events = [Darwin.kevent](repeating: Darwin.kevent(), count: 64)
        while true {
            var ts = timespec(tv_sec: 0, tv_nsec: 0)
            let n = events.withUnsafeMutableBufferPointer {
                kevent(kq, nil, 0, $0.baseAddress, Int32($0.count), &ts)
            }
            if n <= 0 { return }
            for i in 0..<Int(n) {
                let ev = events[i]
                let pid = Int32(ev.ident)
                if ev.flags & UInt16(EV_ERROR) != 0 { continue }
                emitExit(pid: pid)
            }
        }
    }

    /// 处理一个 pid 的退出通知。
    ///
    /// 关键：kevent 的 ident 只有 pid，没有启动时刻。如果这个 pid 已经被复用，
    /// 队列里的这条事件属于**旧**进程，不能拿来给新进程报退出。
    /// 所以先看进程表里这个 pid 还在不在：
    ///   - 不在了  → 确实是它退出了，按 watched 里记的身份报
    ///   - 还在    → 要么是复用（旧进程走了、新进程顶上），要么是陈旧事件，
    ///               交给扫描的 diff 逻辑去报，这里不动
    private func emitExit(pid: Int32) {
        let stillAlive = ProcSys.startMs(pid: pid) != nil

        lock.lock()
        // 找出这个 pid 上登记过的所有身份（正常只有一个）
        let candidates = watched.filter { $0.key.pid == pid }.map { $0.key }
        lock.unlock()
        guard !candidates.isEmpty else { return }

        for id in candidates {
            if stillAlive, let nowStart = ProcSys.startMs(pid: pid), nowStart == id.startMs {
                // 同一个进程还活着 —— 这条事件不是它的，忽略
                continue
            }
            lock.lock()
            let entry = watched.removeValue(forKey: id)
            if entry != nil { reported.insert(id) }
            lock.unlock()
            guard let e = entry else { continue }

            let exitMs = nowMs()
            // CPU 时间必须按**身份**取，不能按裸 pid 取。
            // 走到这里说明这个 pid 已经不是当初那个进程了（要么没了，要么被复用）。
            // 若 pid 已被新进程占用，proc_pid_rusage(pid) 读到的是**新进程**的 CPU，
            // 会把这个数错记到旧进程的 procExit 上 —— 而 pid 复用恰恰是这里专门防的事。
            // 只有确认 pid 仍属于同一个身份（僵尸进程，rusage 还能读）时才现读。
            let cpuNs: Int64?
            if let nowStart = ProcSys.startMs(pid: pid), nowStart == e.startMs {
                cpuNs = ProcSys.cpuNs(pid: pid) ?? e.lastCpuNs
            } else {
                cpuNs = e.lastCpuNs
            }
            buf.append(Event.procExit(info: e, tsMs: exitMs, src: .kqueue, cpuNs: cpuNs))
        }
    }
}

// MARK: - 进程扫描

/// 定时枚举全表并与已知集合做 diff：新增 → procStart，消失 → procExit。
/// 退出时刻优先用 kqueue 的精确时刻；扫描兜底处理 kqueue 没覆盖到的（比如 daemon 启动前就在跑的）。
final class ProcScanner {
    private let cfg: Config
    private let buf: EventBuffer
    private let exits: ExitWatcher
    private let queue = DispatchQueue(label: "local.procd.scan", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var known: [Int32: ProcInfo] = [:]
    private let lock = NSLock()
    /// 库里已有 procStart、还没 procExit 的进程身份（daemon 启动时从库恢复）。
    /// 这些进程「启动」这件事早就记过了，本轮扫描不该再记一遍。
    private var alreadyRecorded: Set<ProcIdentity> = []

    init(cfg: Config, buf: EventBuffer, exits: ExitWatcher, alreadyRecorded: Set<ProcIdentity>) {
        self.cfg = cfg
        self.buf = buf
        self.exits = exits
        self.alreadyRecorded = alreadyRecorded
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.05,
                   repeating: .milliseconds(cfg.scanMs),
                   leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        var live = ProcSys.list()
        // 每轮给所有已知进程拍一次 CPU 快照：进程彻底消失后 rusage 就读不到了，
        // 退出事件只能用最后一次观测值（否则 cpu_ms 永远是 null）。
        // 实测 500 进程约 4ms，1 秒一次完全可接受。
        for i in live.indices { live[i].lastCpuNs = ProcSys.cpuNs(pid: live[i].pid) }

        var liveByPid: [Int32: ProcInfo] = [:]
        liveByPid.reserveCapacity(live.count)
        for p in live { liveByPid[p.pid] = p }

        lock.lock()
        let previous = known
        lock.unlock()

        var appeared: [ProcInfo] = []
        var vanished: [ProcInfo] = []
        var replaced: [ProcInfo] = []   // pid 复用：旧进程走了、新进程顶上
        var restoredMeta: [ProcInfo] = []   // 库里已记过、本轮不该再写 procStart 的进程

        for (pid, info) in liveByPid {
            if let old = previous[pid] {
                if old.startMs != info.startMs {
                    vanished.append(old)
                    replaced.append(info)
                }
            } else {
                appeared.append(info)
            }
        }
        for (pid, old) in previous where liveByPid[pid] == nil {
            vanished.append(old)
        }

        // 库里已经记过 procStart、且还没退出的进程，不再重复记。
        // 这一步只影响「要不要写 procStart」，不影响 known / 监听 —— 那些进程
        // 仍然要进 known 和 kqueue，否则它们真退出时报不出来。
        if !alreadyRecorded.isEmpty {
            let restored = appeared.filter {
                alreadyRecorded.contains(ProcIdentity(pid: $0.pid, startMs: $0.startMs))
            }
            if !restored.isEmpty {
                appeared.removeAll {
                    alreadyRecorded.contains(ProcIdentity(pid: $0.pid, startMs: $0.startMs))
                }
                // 恢复出来的进程也要补齐元信息并进监听，只是不写 procStart。
                for var info in restored {
                    let meta = ProcSys.appMeta(pid: info.pid)
                    info.bundle = meta.bundle
                    info.display = meta.display
                    restoredMeta.append(info)
                }
            }
        }

        // 已在监听的进程，把最新 CPU 快照同步过去（退出时才能带上 cpu_ms）
        exits.updateSnapshots(live)

        // 补齐 GUI 元信息 + argv（只对新进程做，避免每轮都跑）
        var enriched: [ProcInfo] = []
        if !appeared.isEmpty || !replaced.isEmpty || !vanished.isEmpty || !restoredMeta.isEmpty {
            enriched.reserveCapacity(appeared.count + replaced.count)
            for var info in appeared + replaced {
                let meta = ProcSys.appMeta(pid: info.pid)
                info.bundle = meta.bundle
                info.display = meta.display
                enriched.append(info)
            }

            let ts = nowMs()
            for info in enriched {
                let argv: String?
                if cfg.captureArgv {
                    let args = ProcSys.argv(pid: info.pid, maxBytes: cfg.argvMaxBytes)
                    argv = args.isEmpty ? nil : encodeArgs(args)
                } else {
                    argv = nil
                }
                buf.append(Event(
                    tsMs: ts,
                    kind: .procStart,
                    pid: info.pid,
                    ppid: info.ppid,
                    app: info.display ?? info.name,
                    bundle: info.bundle,
                    path: info.path.isEmpty ? nil : info.path,
                    startMs: info.startMs,
                    durationMs: nil,
                    cpuMs: nil,
                    content: argv,
                    src: .scan
                ))
            }

            // 扫描发现消失的进程：kqueue 已经报过的话 watched 里就没它了，这里不会再重复报。
            // 但扫描自己的 known 表里还有，所以用 claimForScan 的语义去重。
            var reported: [ProcInfo] = []
            for old in vanished {
                if exits.claimForScan(old) {
                    reported.append(old)
                }
            }
            for info in reported {
                // 进程已经没了，rusage 读不到；用上一轮扫描的快照
                buf.append(Event.procExit(info: info, tsMs: ts, src: .scan, cpuNs: info.lastCpuNs))
            }

            // 恢复出来的进程同样要进监听，否则它们真退出时报不出来
            exits.watch(enriched + restoredMeta)
        }

        // known 每轮都要更新 —— 否则 lastCpuNs 会停在第一次观测到的值，
        // 进程退出时报出来的 cpu_ms 就是几小时前的快照。
        // 同时保住已补齐的 display/bundle 元信息（不必每轮重查 NSRunningApplication）。
        //
        // 新出现的进程，元信息只在上面 enriched 里查过一次，必须写回 known，
        // 否则它退出时（走扫描兜底那条路）会报出 bundle=nil 和被截断的 pbi_name
        // —— 同一个 App 的 procStart 和 procExit 名字对不上，按 app 聚合就散架了。
        var enrichedMeta: [ProcIdentity: (String?, String?)] = [:]
        for info in enriched + restoredMeta {
            enrichedMeta[ProcIdentity(pid: info.pid, startMs: info.startMs)] =
                (info.display, info.bundle)
        }
        var next: [Int32: ProcInfo] = [:]
        next.reserveCapacity(liveByPid.count)
        for (pid, var info) in liveByPid {
            if let meta = enrichedMeta[ProcIdentity(pid: pid, startMs: info.startMs)] {
                info.display = meta.0
                info.bundle = meta.1
            } else if let old = previous[pid], old.startMs == info.startMs {
                info.display = old.display
                info.bundle = old.bundle
            }
            // 记下「第一次看见它」的那个瞬间（单调 + 墙钟各一份）。
            // 同一身份沿用旧的读数 —— 每轮覆盖会让 duration 只算到最后一轮。
            if let old = previous[pid], old.startMs == info.startMs,
               let m = old.firstSeenMonoNs, let w = old.firstSeenWallMs {
                info.firstSeenMonoNs = m
                info.firstSeenWallMs = w
            } else {
                info.firstSeenMonoNs = monoNowNs()
                info.firstSeenWallMs = nowMs()
            }
            next[pid] = info
        }
        lock.lock()
        known = next
        // 把**确实观测到退出**的身份从恢复集合里剔掉。
        //
        // 不能用「本轮扫描里看不见它」来判死：`liveByPid` 只包含本轮
        // `proc_pidinfo` 能读到的进程（实测 900 个 pid 里 324 个读不到 ——
        // 其他 uid 的进程）。一旦某个进程在某一轮瞬时读失败（正在 exec、
        // 权限瞬变），它就会被永久剔出 alreadyRecorded，下一轮重新出现时
        // 被当成新进程**再记一条 procStart** —— 正是这个机制要消灭的重复。
        //
        // 用 vanished 判死是安全的：那说明上一轮还看得见、这一轮看不见，
        // 且它已经（或即将）产生 procExit，库里不会再留着未配对的 procStart。
        if !alreadyRecorded.isEmpty {
            var gone: Set<ProcIdentity> = []
            for info in vanished {
                gone.insert(ProcIdentity(pid: info.pid, startMs: info.startMs))
            }

            // 还有一个更隐蔽的洞：启动对账时**还活着**、但第一轮扫描之前就死了的身份。
            // 它们从没进过 `known`（第一轮扫描时已经看不见了），所以 `vanished`
            // 里也不会有 —— 光看 vanished 会让它们的 procStart 永久未配对。
            // 实测踩到过：3 个 mdworker_shared 在两次重启之间启动、对账后 1 秒内退出。
            //
            // 先用「既不在本轮 live、也不在上一轮 known」筛出可疑者（通常是空的，
            // 不花系统调用），再用内核回查身份确认 —— 不能只凭「不在 liveByPid 里」
            // 就判死：liveByPid 只含能读到 pidinfo 的进程，其他 uid 的读不到，
            // 那样会把活人判死、还会伪造出 procExit。
            for id in alreadyRecorded where !gone.contains(id) {
                if liveByPid[id.pid]?.startMs == id.startMs { continue }
                if previous[id.pid]?.startMs == id.startMs { continue }
                if let nowStart = ProcSys.startMs(pid: id.pid), nowStart == id.startMs {
                    continue   // 还活着
                }
                gone.insert(id)
                let old = previous[id.pid]
                buf.append(Event(
                    tsMs: nowMs(),
                    kind: .procExit,
                    pid: id.pid,
                    ppid: nil,
                    app: old?.display ?? old?.name,
                    bundle: old?.bundle,
                    path: nil,
                    startMs: id.startMs,
                    // 确切退出时刻未知 —— 不编数字
                    durationMs: nil,
                    cpuMs: nil,
                    content: "启动对账时还在、首轮扫描前已退出，确切时刻未知",
                    src: .reconcile
                ))
            }

            if !gone.isEmpty { alreadyRecorded.subtract(gone) }
        }
        lock.unlock()
    }

    private func encodeArgs(_ args: [String]) -> String {
        let items = args.map { "\"" + jsonEscape($0) + "\"" }
        return "[" + items.joined(separator: ",") + "]"
    }
}

// MARK: - 前台 App

final class ForegroundWatcher {
    private let buf: EventBuffer
    private var last: (String?, String?, Int32?) = (nil, nil, nil)

    /// 系统外壳：锁屏界面、认证弹窗、屏保。它们会「占据前台」，但不是用户在用的软件。
    /// 只过滤这一类 —— 其余任何 App（包括 Finder、终端）都照记。
    static let systemShells: Set<String> = [
        "com.apple.loginwindow",      // 锁屏 / 登录窗口
        "com.apple.SecurityAgent",    // 认证弹窗
        "com.apple.LocalAuthentication.UIAgent",  // coreautha：Touch ID / 密码验证窗口
        "com.apple.ScreenSaver.Engine",
        "com.apple.ScreenSaver.Engine.legacyScreenSaver",
        "com.apple.screensaver",
        "com.apple.CoreAuthUI",
        "com.apple.UserNotificationCenter",       // 注销 / 关机确认
        "com.apple.logout",           // 同上，老版本 bundle id
    ]

    /// 系统外壳的**进程名**兜底名单（bundle 为 nil 时用）。
    /// 只用于 bundle 缺失的情况；有 bundle 的走 systemShells。
    static let systemShellNames: Set<String> = [
        "loginwindow", "SecurityAgent", "coreautha", "ScreenSaverEngine",
        "UserNotificationCenter", "CoreAuthUI", "screensaver",
    ]

    init(buf: EventBuffer) { self.buf = buf }

    func start() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            else { return }
            self?.emit(app: app)
        }
        emit(app: NSWorkspace.shared.frontmostApplication)
    }

    /// 兜底：通知偶尔漏，定时核对一次当前前台 App
    func refresh() {
        emit(app: NSWorkspace.shared.frontmostApplication)
    }

    private func emit(app: NSRunningApplication?) {
        guard let app else { return }
        let pid = app.processIdentifier
        let bundle = app.bundleIdentifier
        let name = app.localizedName
        // 退化条目：既没有 bundle 也没有名字，或者 pid 无效。
        // 实测遇到过 2 条 app=NULL / bundle=NULL / pid=-1 的 foreground
        // （id 33005 @09:04:02、id 40482 @10:08:59）。这种行会被 queries.sql
        // 的 `app IS NOT NULL` 排除，导致它**前一个 App** 的区间直接跨过它，
        // 把不属于它的时间算给别人。
        guard pid > 0, name != nil || bundle != nil else { return }
        // 系统外壳（锁屏界面、认证弹窗、屏保）在「最前面」是事实，但它们不是
        // 用户在使用某个软件。记下来会让「今天用了多久 Chrome」里混进
        // SecurityAgent 这种条目 —— 实测踩到过，0.5 分钟。
        // 本项目共有两处语义判断，这是第一处（另一处是下面的前台去重），
        // 两处都写在 README 里。
        if let b = bundle, Self.systemShells.contains(b) { return }
        // bundle 为 nil 时不能直接放行：本机有 7 个 bundleIdentifier == nil 的
        // 运行中 app（AppSSODaemon、universalaccessd、GamePolicyAgent 等），
        // 靠「它们的 bundle 不是 nil」来保证不漏网是靠运气。按名字再兜一层。
        if bundle == nil, let n = name, Self.systemShellNames.contains(n) { return }
        if pid == last.2, bundle == last.1, name == last.0 { return }
        last = (name, bundle, pid)
        buf.append(Event(
            tsMs: nowMs(),
            kind: .foreground,
            pid: pid,
            ppid: nil,
            app: name,
            bundle: bundle,
            path: app.executableURL?.path,
            startMs: nil,
            durationMs: nil,
            cpuMs: nil,
            content: nil,
            src: .workspace
        ))
    }
}

// MARK: - 空闲

/// 用 IOHIDSystem 的 HIDIdleTime —— 它统计**全部** HID 输入（键盘、鼠标、触控板），
/// 和屏保用的是同一个数据源，不需要任何权限。
final class IdleWatcher {
    private let buf: EventBuffer
    private let cfg: Config
    private var idle = false

    init(buf: EventBuffer, cfg: Config) {
        self.buf = buf
        self.cfg = cfg
    }

    static func hidIdleSeconds() -> Double? {
        let svc: io_service_t = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        guard let prop = IORegistryEntryCreateCFProperty(svc, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)
        else { return nil }
        let ns = (prop.takeRetainedValue() as? NSNumber)?.uint64Value ?? 0
        return Double(ns) / 1e9
    }

    func poll() {
        guard let idleSec = Self.hidIdleSeconds() else { return }
        let threshold = Double(cfg.idleSec)
        if !idle, idleSec >= threshold {
            idle = true
            buf.append(Event.simple(kind: .idleStart, src: .idle))
        } else if idle, idleSec < threshold {
            idle = false
            buf.append(Event.simple(kind: .idleEnd, src: .idle))
        }
    }

    /// 睡眠唤醒后 HIDIdleTime 会被重置/跳变，先丢掉旧状态，让下一轮重新判定。
    ///
    /// 注意必须先补一个 idleEnd：如果睡眠前处于空闲，这里直接把 idle 清成 false，
    /// 下一轮 poll 看到 HIDIdleTime 仍然超阈值又会发一个 idleStart，
    /// 库里就出现 idleStart / idleStart 这种不成对的东西。
    /// 下游按「每个 idleStart 找后面第一个 idleEnd」配对，会把这个区间重复计算。
    func reset() {
        if idle {
            buf.append(Event.simple(kind: .idleEnd, src: .idle))
        }
        idle = false
    }
}

// MARK: - 锁屏 / 睡眠

final class SessionWatcher {
    private let buf: EventBuffer
    private var locked = false

    init(buf: EventBuffer) { self.buf = buf }

    static func screenIsLocked() -> Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let v = d["CGSSessionScreenIsLocked"] as? Bool { return v }
        if let v = d["CGSSessionScreenIsLocked"] as? NSNumber { return v.boolValue }
        return false
    }

    func start() {
        locked = Self.screenIsLocked()
        if locked {
            emit(.lock, src: .cgsession)
        }

        let dc = DistributedNotificationCenter.default()
        dc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            guard let self, !self.locked else { return }
            self.locked = true
            self.emit(.lock, src: .cgsession)
        }
        dc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            guard let self, self.locked else { return }
            self.locked = false
            self.emit(.unlock, src: .cgsession)
        }

        let wc = NSWorkspace.shared.notificationCenter
        wc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.emit(.sleep, src: .power)
        }
        wc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.emit(.wake, src: .power)
        }
        wc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, !self.locked else { return }
            self.locked = true
            self.emit(.lock, src: .workspace)
        }
        wc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.locked else { return }
            self.locked = false
            self.emit(.unlock, src: .workspace)
        }
    }

    private func emit(_ kind: Event.Kind, src: Event.Source) {
        buf.append(Event.simple(kind: kind, src: src))
        log("\(kind.rawValue) (\(src.rawValue))")
    }
}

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
/// 不用 immutable=1：对正在被 daemon 写入的库，它会读到过时快照。
func openReadOnly(_ path: String) -> OpaquePointer? {
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    // 路径要 percent-encode，否则含 ? # % 的路径会被 URI 解析吃掉。
    var allowed = CharacterSet.urlPathAllowed
    allowed.remove(charactersIn: "?#%")
    let enc = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
    if let db = openValidated(uri: "file:\(enc)?mode=ro",
                              flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI) {
        return db
    }
    return openValidated(uri: path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX)
}

/// 打开并**验证真的能读**：open 成功不代表能用，WAL 缺 -shm 时错误要等到
/// prepare 才报出来（rc=14）。所以这里 prepare 一条最简单的语句当探针。
private func openValidated(uri: String, flags: Int32) -> OpaquePointer? {
    var db: OpaquePointer?
    guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK else {
        if let db { sqlite3_close(db) }
        return nil
    }
    var st: OpaquePointer?
    let rc = sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master LIMIT 1", -1, &st, nil)
    if let st { sqlite3_finalize(st) }
    guard rc == SQLITE_OK else {
        sqlite3_close(db)
        return nil
    }
    return db
}

/// 读出库里「已经记过 procStart、但还没有对应 procExit」的进程身份。
///
/// 用途：daemon 重启（launchd 拉起、`kickstart -k`、崩溃恢复）时，那些
/// **一直在跑**的进程不该被重新记一条 procStart。否则同一个 `(pid, start_ms)`
/// 会在库里出现 N 次（重启 N 次就有 N 条），「常驻进程」列表和任何按
/// procStart 计数的查询都会重复出行。
///
/// 实测踩到：重启 7 次后 loginwindow / distnoted / secd 等各出现 7 条。
func loadLiveIdentities(dbPath: String) -> Set<ProcIdentity> {
    guard let db = openReadOnly(dbPath) else { return [] }
    defer { sqlite3_close(db) }

    // 用 procExit 反连接：只保留没有配对退出的 procStart。
    // 按 (pid, start_ms) 配对 —— 这正是进程身份的键。
    let sql = """
        SELECT s.pid, s.start_ms
        FROM event s
        WHERE s.kind = 'procStart' AND s.pid IS NOT NULL AND s.start_ms IS NOT NULL
          AND NOT EXISTS (
            SELECT 1 FROM event e
            WHERE e.kind = 'procExit' AND e.pid = s.pid AND e.start_ms = s.start_ms
          )
        """
    var st: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
    defer { sqlite3_finalize(st) }

    var out: Set<ProcIdentity> = []
    while sqlite3_step(st) == SQLITE_ROW {
        let pid = Int32(sqlite3_column_int64(st, 0))
        let startMs = sqlite3_column_int64(st, 1)
        out.insert(ProcIdentity(pid: pid, startMs: startMs))
    }
    return out
}

/// 启动时对账：把「库里有 procStart、没有 procExit，但其实早就死了」的身份补上退出记录。
///
/// 为什么必须做：procd 自己被 kill / 崩溃 / 机器重启时，它没法观测到别的进程死亡，
/// 那些进程的 procStart 就永远没有配对的 procExit。任何「没有 procExit = 还在跑」
/// 的查询（`tools/queries.sql` 的 2b）都会把它们当成活的，而且**越老的死进程
/// 报得越久**，于是幽灵行恰好排在最前面。
///
/// 实测（第二轮评审）：`kern.boottime` 2026-11-27 10:09:39，库里 10:09:04 有 259 条
/// kqueue procExit，随后采集空窗 141 秒。未配对身份 765 个，逐个 `proc_pidinfo`
/// 核对确认 **178 个已死**。2b 共 751 行，**217 行（29%）是幽灵行**，
/// 榜首 6 行全是死的（rapportd / usernoted / ContextStoreAgent / StatusKitAgent /
/// imagent / AppleSpell，全报「211.8 小时」）。
///
/// 补记的退出事件：
///   - `src = .reconcile`，能和真观测到的退出区分开
///   - `ts_ms` 用当前时刻（唯一已知的下界是「至少活到 start_ms」）
///   - `duration_ms` 留 **NULL** —— 确切退出时刻真的不知道，编一个数出来
///     比留空更坏（下游会把它当成精确值求和）
///   - `content` 写明原因
///
/// 返回：仍然活着的身份（这些才是「已经记过 procStart、不用再记」的）。
func reconcileDeadIdentities(dbPath: String, recorded: Set<ProcIdentity>, buf: EventBuffer) -> Set<ProcIdentity> {
    guard !recorded.isEmpty else { return recorded }
    var alive: Set<ProcIdentity> = []
    var dead = 0
    for id in recorded {
        // 身份比对而不是只看 pid：pid 会被复用，新进程顶着旧 pid 活着
        // 不代表旧进程还活着。
        if let nowStart = ProcSys.startMs(pid: id.pid), nowStart == id.startMs {
            alive.insert(id)
            continue
        }
        dead += 1
        buf.append(Event(
            tsMs: nowMs(),
            kind: .procExit,
            pid: id.pid,
            ppid: nil,
            app: nil,
            bundle: nil,
            path: nil,
            startMs: id.startMs,
            // 确切退出时刻未知 —— 不编数字
            durationMs: nil,
            cpuMs: nil,
            content: "procd 不在场期间已退出（崩溃/重启/关机），确切时刻未知",
            src: .reconcile
        ))
    }
    if dead > 0 {
        log("对账：\(dead) 个进程在 procd 不在场期间已退出，已补记 procExit（duration_ms 留空，确切时刻未知）")
    }
    return alive
}

// MARK: - main

var (cfg, mode) = parseArgs()
if case .help = mode {
    print("""
    procd — 进程 / 前台 / 空闲 / 锁屏 / 睡眠 原始事件采集（只产数据）

    用法: procd [选项]
      --db <path>              SQLite 路径 (默认 ~/.local/share/procd/procd.db)
      --jsonl-dir <dir>        JSONL 目录 (默认 ~/.local/share/procd)
      --scan-ms <ms>           进程表扫描间隔，默认 1000
      --idle-sec <n>           空闲判定阈值，默认 60
      --argv                   记录进程命令行（默认不记，可能含密钥）
      --no-argv                不记录进程命令行（默认行为，可显式写出）
      --argv-max-bytes <n>     单条 argv 上限，默认 2048
      --no-foreground          不记前台切换
      --no-idle                不记空闲状态
      --only-sqlite            只写 SQLite
      --only-jsonl             只写 JSONL
      --selftest               自检 schema 与写入链路
      --status                 打印当前状态后退出（不采集、不抢锁）
      --help                   显示这段帮助

    输出:
      SQLite  event 表，一行一个事件
      JSONL   <jsonl-dir>/events-YYYY-MM-DD.jsonl，按天切分

    事件 kind:
      procStart    进程出现（pid + start_ms 是身份，start_ms 是内核记录的真实启动时刻）
      procExit     进程退出（duration_ms = 存活时长，cpu_ms = 累计 CPU）
      foreground   前台 App 切换
      idleStart    用户进入空闲（超过 --idle-sec 没有键鼠输入）
      idleEnd      用户回来
      lock/unlock  屏幕锁定 / 解锁
      sleep/wake   系统睡眠 / 唤醒
    """)
    exit(0)
}
if case .badArgument(let bad) = mode {
    log("参数错误: \(bad)（--help 看用法）")
    exit(2)
}

// --status：只报告当前状态，不采集、不抢单实例锁。
// 排查「daemon 到底有没有在跑、现在前台是什么、我是不是空闲」时用。
if case .status = mode {
    let dbPath = cfg.dbPath
    print("procd 状态")
    print(String(repeating: "─", count: 52))
    print("数据库   \(dbPath)")

    let holder = InstanceLock.holderPid(path: dbPath + ".lock")
    if let holder, kill(holder, 0) == 0 {
        // 锁文件里的 pid 可能已经被系统复用给了别的进程。
        // 光看「进程还活着」会误报，得确认它确实是 procd。
        let exe = ProcSys.execPath(pid: holder) ?? ""
        if exe.contains("procd") {
            print("采集进程 pid \(holder)（运行中）")
        } else {
            print("采集进程 pid \(holder) 已被别的进程占用（\(exe)）")
            print("         锁文件是残留的，可以删掉: \(dbPath).lock")
        }
    } else if let holder {
        print("采集进程 pid \(holder)（锁文件残留，进程已不在）")
    } else {
        print("采集进程 未运行（没有锁文件）")
    }
    if let frontApp = NSWorkspace.shared.frontmostApplication {
        print("前台 App \(frontApp.localizedName ?? "?")" +
              (frontApp.bundleIdentifier.map { " (\($0))" } ?? ""))
    }
    if let idleSec = IdleWatcher.hidIdleSeconds() {
        let threshold = Double(cfg.idleSec)
        print("空闲     \(String(format: "%.1f", idleSec))s" +
              (idleSec >= threshold ? "（已超过 \(Int(threshold))s 阈值 → 空闲中）"
                                    : "（阈值 \(Int(threshold))s，活跃中）"))
    }
    print("锁屏     \(SessionWatcher.screenIsLocked() ? "是" : "否")")

    let live = ProcSys.list()
    print("进程     \(live.count) 个可读（同 uid）")

    if let db = openReadOnly(dbPath) {
        defer { sqlite3_close(db) }
        func scalar(_ sql: String) -> String {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return "?" }
            defer { sqlite3_finalize(st) }
            guard sqlite3_step(st) == SQLITE_ROW else { return "0" }
            if let c = sqlite3_column_text(st, 0) { return String(cString: c) }
            return "0"
        }
        print(String(repeating: "─", count: 52))
        print("事件总数 \(scalar("SELECT count(*) FROM event"))")
        for kind in ["procStart", "procExit", "foreground", "idleStart", "lock", "sleep"] {
            print(String(format: "  %-11@ %@", kind as NSString,
                         scalar("SELECT count(*) FROM event WHERE kind='\(kind)'") as NSString))
        }
        let last = scalar("""
            SELECT datetime(max(ts_ms)/1000,'unixepoch','localtime') FROM event
            """)
        print("最近事件 \(last)")
        // 数据健康度：丢了多少、还有多少没配对、有多少是对账补的。
        // 这些数字以前只写日志，用户得主动 tail 才看得见 —— 而「丢数据」
        // 恰恰是最该一眼看见的事。
        let unpaired = scalar("""
            SELECT count(*) FROM event s
            WHERE s.kind='procStart' AND s.pid IS NOT NULL AND s.start_ms IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM event e
                              WHERE e.kind='procExit' AND e.pid=s.pid AND e.start_ms=s.start_ms)
            """)
        let reconciled = scalar("SELECT count(*) FROM event WHERE src='reconcile'")
        let legacyNull = scalar("""
            SELECT count(*) FROM event WHERE kind='procExit' AND duration_ms IS NULL AND src<>'reconcile'
            """)
        print(String(repeating: "─", count: 52))
        print("未配对     \(unpaired) 个身份（含仍在运行的；库里对账补记 \(reconciled) 条）")
        if legacyNull != "0" {
            print("          ⚠ 有 \(legacyNull) 条 procExit 的 duration_ms 为 NULL 且非对账补记，值得看一眼")
        }
        // 注意：`--status` 是**另一个进程**，看不到正在跑的 daemon 内存里的
        // 待重试队列和丢弃计数。想确认有没有丢数据，看日志里的 ⚠ 行：
        //   grep '⚠' ~/Library/Logs/procd.log
        print("丢弃计数   在 daemon 内存里，这里看不到 —— 查日志: grep '⚠' ~/Library/Logs/procd.log")
    } else {
        print("（数据库还不存在，daemon 可能没启动过）")
    }
    exit(0)
}

var lock: InstanceLock?
// --selftest 不抢锁，但绝不能往生产库里写假事件 —— 那样既会和正在跑的
// daemon 抢写锁，又会永久污染数据集（它造的 idleStart / lock 没有配对的结束事件，
// 会让下游的 away 时长统计直接算错）。所以 selftest 一律用临时库。
let isSelftest: Bool = { if case .selftest = mode { return true }; return false }()
if isSelftest {
    // JSONL 目录**无条件**重定向到临时目录。
    // 早先的守卫是 `!CommandLine.arguments.contains("--db")`，只挡了「没给 --db」的情况；
    // 一旦用户按 README 推荐的方式跑 `procd --selftest --db /tmp/t.db`，
    // db 进了临时目录，JSONL 却还是写生产目录 —— 实测确认过这条路径确实指向
    // ~/.local/share/procd/events-YYYY-MM-DD.jsonl。
    // 而 selftest 造的 idleStart / lock 没有配对的结束事件，写进生产 JSONL
    // 会让「今天离开了多久」永久算错，且 JSONL 只追加，事后分不清真假。
    cfg.jsonlDir = NSTemporaryDirectory() + "procd-selftest-\(getpid())"
    if !CommandLine.arguments.contains("--db") {
        cfg.dbPath = NSTemporaryDirectory() + "procd-selftest-\(getpid()).db"
    }
    log("selftest 使用临时目录: db=\(cfg.dbPath) jsonl=\(cfg.jsonlDir)")
}

if !isSelftest {
    guard let l = InstanceLock(path: cfg.dbPath + ".lock") else {
        let holder = InstanceLock.holderPid(path: cfg.dbPath + ".lock")
        log("""
        ✗ 已经有一个 procd 在采这个库了：
            \(cfg.dbPath)
          持锁进程: \(holder.map { "pid \($0)" } ?? "未知（读不到锁文件内容）")
          两个进程同时写会导致重复事件、database is locked、JSONL 交错损坏。

          确认现有进程: pgrep -fl procd
          服务状态:     launchctl print gui/$(id -u)/local.procd | head
          停掉服务:     launchctl bootout gui/$(id -u)/local.procd
        """)
        // 退出码 0：这是「另一个人已经在干这活了」，不是失败。
        // launchd 的 KeepAlive.SuccessfulExit=false 只会在非零退出时重启，
        // 用非零退出会让服务每 ThrottleInterval 秒空转重启一次。
        exit(0)
    }
    lock = l
}

var sinks: [Sink] = []
if cfg.writeSQLite {
    guard let s = SQLiteSink(path: cfg.dbPath) else {
        // 用 0 退出：plist 里 KeepAlive.SuccessfulExit=false，只对非零退出重启。
        // 库结构不对这类问题是「重启一万次也不会好」的，非零退出会让 launchd
        // 每 10 秒拉起来一次、失败一次，日志刷屏且永远不收敛。
        log("""
        ✗ SQLite 初始化失败，不再自动重试: \(cfg.dbPath)
          修好库或换个路径后手动启动：
              procd --db '\(cfg.dbPath).new'
              launchctl kickstart -k gui/$(id -u)/local.procd
        """)
        exit(0)
    }
    sinks.append(s)
    log("SQLite → \(cfg.dbPath) (event 表)")
}
if cfg.writeJSONL {
    sinks.append(JSONLSink(dir: cfg.jsonlDir))
    log("JSONL  → \(cfg.jsonlDir)/events-YYYY-MM-DD.jsonl")
}
if sinks.isEmpty {
    log("✗ 至少需要一个输出")
    exit(2)
}

let sink = MultiSink(sinks)
let buf = EventBuffer(sink: sink)

// 自检：验证纯函数、schema、绑定、JSON 转义，不需要任何权限
if isSelftest {
    var failures = 0
    func check(_ cond: Bool, _ name: String) {
        print(cond ? "  ✓ \(name)" : "  ✗ \(name)")
        if !cond { failures += 1 }
    }
    print("纯函数:")
    let esc = jsonEscape("a\"b\\c\nd\te\u{01}")
    check(esc == "a\\\"b\\\\c\\nd\\te\\u0001", "JSON 转义正确")
    let line = Event(tsMs: 1, kind: .procStart, pid: 42, ppid: 1, app: "A", bundle: nil,
                     path: nil, startMs: 100, durationMs: nil, cpuMs: nil,
                     content: nil, src: .scan).jsonLine()
    check(line == "{\"ts_ms\":1,\"kind\":\"procStart\",\"pid\":42,\"ppid\":1,\"app\":\"A\",\"start_ms\":100,\"src\":\"scan\"}",
          "JSONL 行格式正确")

    print("系统调用:")
    let live = ProcSys.list()
    check(!live.isEmpty, "能枚举进程（\(live.count) 个）")
    check(live.allSatisfy { $0.pid > 0 && $0.startMs > 0 }, "每个进程都有 pid 和 start_ms")
    check(ProcSys.list().count >= live.count - 200, "两次枚举数量接近")
    let selfPid = Int32(getpid())
    if let mine = ProcSys.list().first(where: { $0.pid == selfPid }) {
        check(!mine.path.isEmpty, "能读到自己的可执行路径")
        check(abs(mine.startMs - nowMs()) < 86_400_000, "自己的 start_ms 合理")
    } else {
        check(false, "能在进程表里找到自己")
    }
    let args = ProcSys.argv(pid: selfPid, maxBytes: 2048)
    check(!args.isEmpty, "能读到自己的 argv（\(args.count) 个）")
    check(ProcSys.cpuNs(pid: selfPid) != nil, "能读到自己的 CPU 时间")
    check(IdleWatcher.hidIdleSeconds() != nil, "能读到 HIDIdleTime")
    if let idleSec = IdleWatcher.hidIdleSeconds() {
        check(idleSec >= 0 && idleSec < 86_400, "HIDIdleTime 在合理范围内（\(String(format: "%.1f", idleSec))s）")
    }
    // 锁屏状态只能在「锁着」和「没锁」里二选一，这里验证这个调用不崩溃且返回稳定值。
    // （不能断言它一定是 false —— 跑自检时屏幕可能真的锁着。）
    let locked1 = SessionWatcher.screenIsLocked()
    let locked2 = SessionWatcher.screenIsLocked()
    check(locked1 == locked2, "能读锁屏状态且两次一致（当前 \(locked1 ? "锁屏" : "未锁")）")

    // ── 回归：这两轮评审修掉的 bug，每一条都要在这里留下一条会变红的断言 ──
    //
    // 这些 bug 当初全是在 /tmp 里现写探针发现的，探针用完就扔了 —— 于是
    // 「修好了」这件事没有任何东西守着，下次谁改一行就可能悄悄退回去。
    // 下面每段注释都写明它守的是哪个 bug。
    print("回归:")

    // 回归 1：时间戳必须严格单调，且墙钟追回后不残留偏移。
    //
    // 守的是「tsSkew 累积偏移永不归零」那个 bug：实测回拨 60 秒后跑 1 小时，
    // 旧写法的时间戳永久超前墙钟 59001ms，duration_ms 虚增 12.8 倍。
    do {
        let t0: Int64 = 1_000_000
        // 正常前进
        let a = nextTs(wall: t0, last: t0 - 1, clamped: false)
        check(a.ts == t0 && !a.clamped, "时钟：正常前进时用真实时刻")
        // 倒退：压到 last+1
        let b = nextTs(wall: t0 - 60_000, last: t0, clamped: false)
        check(b.ts == t0 + 1 && b.clamped, "时钟：倒退时压到 last+1 保证单调")
        // 倒退期间连续多拍，必须拍拍递增
        var last = b.ts
        var mono = true
        for _ in 0..<100 {
            let r = nextTs(wall: t0 - 60_000, last: last, clamped: true)
            if r.ts <= last { mono = false }
            last = r.ts
        }
        check(mono, "时钟：倒退期间 100 拍严格递增")
        // 墙钟追回来（超过 last + 1000）后必须解除压住状态
        let wallBack = last + 2_000
        let c = nextTs(wall: wallBack, last: last, clamped: true)
        check(c.ts == wallBack && !c.clamped, "时钟：墙钟追回后恢复真实时刻、不留偏移")
        // 关键：追回后的时间戳必须**等于墙钟本身**，不是「墙钟 + 某个残留偏移」。
        // 旧 tsSkew 写法在这里会得到 wallBack + 59001。
        check(c.ts - wallBack == 0,
              "时钟：追回后与墙钟的偏移为 0（旧 tsSkew 写法这里是 59001）")
    }

    // 回归 2：duration 用单调时钟算，不被墙钟回拨污染。
    //
    // 守的是「回拨窗口内 duration_ms 虚增」那个 bug：start_ms 来自内核墙钟，
    // tsMs 被压住，两者相减会凭空多出回拨量（实测真实 5000ms 被算成 65006ms）。
    do {
        // 场景：进程在我们第一次看见它时已经活了 1000ms（内核墙钟），
        // 之后单调时钟又走了 4000ms → 真实存活 5000ms。
        // 注意 tick 与纳秒的换算：mach_absolute_time 的单位不是纳秒。
        let start: Int64 = 1_000_000
        let firstWall = start + 1_000
        let mono0: UInt64 = 10_000_000_000
        let d = observedDurationMs(firstSeenMonoNs: mono0,
                                   firstSeenWallMs: firstWall,
                                   startMs: start,
                                   nowMonoNs: mono0 + monoMsToTicks(4_000))
        check(d == 5_000, "时长：单调时钟算出 5000ms（实得 \(d.map(String.init) ?? "nil")）")
        // 关键对比：如果改用「nowMs() - start_ms」且此刻墙钟被回拨了 60 秒，
        // 同一个进程会被算成负数/荒谬值。这里用等效算术复现那个错误值，
        // 断言正确路径与它**不同**，防止有人「优化」回墙钟差。
        let wrong = (firstWall - 60_000) - start
        check(d != wrong, "时长：与墙钟差算法结果不同（墙钟差会给 \(wrong)ms）")
        // 缺单调读数时返回 nil，让调用方退回墙钟差而不是编一个数
        check(observedDurationMs(firstSeenMonoNs: nil, firstSeenWallMs: firstWall,
                                 startMs: start, nowMonoNs: 0) == nil,
              "时长：缺单调读数时返回 nil")
        // 单调时钟必须真的单调
        var prev = monoNowNs()
        var increasing = true
        for _ in 0..<200 {
            let cur = monoNowNs()
            if cur < prev { increasing = false }
            prev = cur
        }
        check(increasing, "时长：monoNowNs 200 次采样单调不减")
    }

    // 回归 3：MultiSink 某个 sink 写失败时，已成功的 sink 不能重复写。
    //
    // 守的是「MultiSink 部分失败 → 已成功 sink 被重复写」那个 bug：
    // 修复前实测 chmod 555 的 JSONL 目录跑 12 秒，总行 7032 / 唯一 601 = 11.7 倍重复。
    do {
        final class CountingSink: Sink {
            var written: [[Event]] = []
            var failNext = false
            @discardableResult func write(_ events: [Event]) -> Bool {
                if failNext { return false }
                written.append(events); return true
            }
            func flush() {}
            func close() {}
        }
        let good = CountingSink()
        let bad = CountingSink()
        bad.failNext = true
        let multi = MultiSink([good, bad])
        let ev = Event.simple(kind: .lock, src: .selftest, tsMs: 1)
        _ = multi.write([ev])                 // 批 1：good 成功，bad 失败
        let goodAfterFirst = good.written.flatMap { $0 }.count
        _ = multi.write([ev])                 // 批 2：good 只该收 1 条，bad 补写 2 条
        let goodTotal = good.written.flatMap { $0 }.count
        check(goodAfterFirst == 1, "MultiSink：第一次成功写入 1 条（实得 \(goodAfterFirst)）")
        check(goodTotal == 2, "MultiSink：第二次后成功 sink 共 2 条、无重复（实得 \(goodTotal)，修复前会是 3+）")
        // bad 恢复后应补上欠着的 2 条（批1 的 1 条 + 批2 的 1 条）
        bad.failNext = false
        _ = multi.write([ev])
        let badTotal = bad.written.flatMap { $0 }.count
        check(badTotal == 3, "MultiSink：失败的 sink 恢复后补齐欠账 3 条（实得 \(badTotal)）")
        check(multi.backlog == 0, "MultiSink：补齐后待重试队列为空")
    }

    // 回归 4：EventBuffer 溢出时必须丢最老的、且计数可见。
    //
    // 守的是「flush 回灌时丢最新、且不计数不打日志」那个 bug：
    // 两条路径策略相反，且丢数据在日志里完全看不见。
    do {
        final class CapturingSink: Sink {
            var got: [Event] = []
            @discardableResult func write(_ events: [Event]) -> Bool { got.append(contentsOf: events); return true }
            func flush() {}
            func close() {}
        }
        let cap = CapturingSink()
        let b = EventBuffer(sink: cap, capacity: 10)
        for i in 0..<30 { b.append(Event.simple(kind: .lock, src: .selftest, tsMs: Int64(i))) }
        check(b.droppedTotal > 0, "缓冲：溢出时计数非零（丢 \(b.droppedTotal) / 30）")
        b.flush()
        let kept = cap.got.map { $0.tsMs }
        // 丢最老的 → 最新的那条一定还在
        check(kept.contains(29), "缓冲：最新的那条没被丢（丢的是最老的）")
        check(!kept.contains(0), "缓冲：最老的那条确实被丢了")
        check(kept == kept.sorted(), "缓冲：留下的仍是原始顺序")
        check(kept.count + b.droppedTotal == 30,
              "缓冲：留下 \(kept.count) + 丢弃 \(b.droppedTotal) = 30，一条不多一条不少")
    }

    // 回归 5：系统外壳不能被记成前台。
    //
    // 守的是「锁屏时 loginwindow/SecurityAgent 被记成 foreground」那个 bug：
    // 实测查询 1 里出现过 SecurityAgent 0.5 分钟、coreautha 1.2 秒。
    do {
        let shells = ["com.apple.loginwindow", "com.apple.SecurityAgent",
                      "com.apple.LocalAuthentication.UIAgent", "com.apple.screensaver"]
        check(shells.allSatisfy { ForegroundWatcher.systemShells.contains($0) },
              "前台：系统外壳名单覆盖 loginwindow/SecurityAgent/coreautha/screensaver")
        // bundle 缺失时按名字兜底的那一层
        let names = ["loginwindow", "SecurityAgent", "coreautha", "ScreenSaverEngine"]
        check(names.allSatisfy { ForegroundWatcher.systemShellNames.contains($0) },
              "前台：bundle 为 nil 时按名字兜底")
        check(!ForegroundWatcher.systemShells.contains("org.mozilla.firefox"),
              "前台：真实 App 不在外壳名单里（别把名单写宽了）")
    }

    // 回归 6：重启不重复记 procStart —— loadLiveIdentities 的 SQL 必须真的
    // 反连接掉已有 procExit 的身份。
    //
    // 守的是「daemon 每次重启都给常驻进程重记 procStart」那个 bug：
    // 实测生产库里有 714 个重复身份、单个进程 7 条 procStart。
    do {
        let tmp = NSTemporaryDirectory() + "procd-selftest-live-\(getpid()).db"
        try? FileManager.default.removeItem(atPath: tmp)
        if let sink2 = SQLiteSink(path: tmp) {
            let b2 = EventBuffer(sink: sink2)
            // 身份 A：已启动且已退出 → 不该再算「还活着」
            b2.append(Event(tsMs: 1, kind: .procStart, pid: 100, ppid: 1, app: "A", bundle: nil,
                            path: nil, startMs: 1000, durationMs: nil, cpuMs: nil,
                            content: nil, src: .scan))
            b2.append(Event(tsMs: 2, kind: .procExit, pid: 100, ppid: 1, app: "A", bundle: nil,
                            path: nil, startMs: 1000, durationMs: 1, cpuMs: nil,
                            content: nil, src: .kqueue))
            // 身份 B：已启动、未退出 → 应该算「还活着」
            b2.append(Event(tsMs: 3, kind: .procStart, pid: 200, ppid: 1, app: "B", bundle: nil,
                            path: nil, startMs: 2000, durationMs: nil, cpuMs: nil,
                            content: nil, src: .scan))
            // 身份 C：同一 pid 但不同 start_ms（pid 复用）→ 也是「还活着」
            b2.append(Event(tsMs: 4, kind: .procStart, pid: 100, ppid: 1, app: "C", bundle: nil,
                            path: nil, startMs: 3000, durationMs: nil, cpuMs: nil,
                            content: nil, src: .scan))
            b2.flush()
            b2.close()
            let live = loadLiveIdentities(dbPath: tmp)
            check(!live.contains(ProcIdentity(pid: 100, startMs: 1000)),
                  "重启去重：已退出的身份不算活着")
            check(live.contains(ProcIdentity(pid: 200, startMs: 2000)),
                  "重启去重：未退出的身份算活着")
            check(live.contains(ProcIdentity(pid: 100, startMs: 3000)),
                  "重启去重：同一 pid 不同 start_ms 分别判定（pid 复用）")
            check(live.count == 2, "重启去重：共 2 个存活身份（实得 \(live.count)）")
        } else {
            check(false, "重启去重：临时库建不起来")
        }
        try? FileManager.default.removeItem(atPath: tmp)
        try? FileManager.default.removeItem(atPath: tmp + "-wal")
        try? FileManager.default.removeItem(atPath: tmp + "-shm")
    }

    print("落库:")
    let base = nowMs()
    buf.append(Event(tsMs: base, kind: .procStart, pid: 1, ppid: 0, app: "SelfTest",
                     bundle: "self.test", path: "/bin/selftest", startMs: base - 5000,
                     durationMs: nil, cpuMs: nil, content: "[\"selftest\"]", src: .scan))
    buf.append(Event(tsMs: base + 1, kind: .procExit, pid: 1, ppid: 0, app: "SelfTest",
                     bundle: "self.test", path: "/bin/selftest", startMs: base - 5000,
                     durationMs: 5001, cpuMs: 120, content: nil, src: .kqueue))
    buf.append(Event(tsMs: base + 2, kind: .foreground, pid: 2, ppid: nil, app: "Front",
                     bundle: "front.app", path: nil, startMs: nil, durationMs: nil,
                     cpuMs: nil, content: nil, src: .workspace))
    buf.append(Event.simple(kind: .idleStart, src: .idle, tsMs: base + 3))
    buf.append(Event.simple(kind: .lock, src: .cgsession, tsMs: base + 4))
    buf.flush()
    buf.close()
    print("selftest 事件已写入")
    exit(failures == 0 ? 0 : 1)
}

let exits = ExitWatcher(buf: buf)
// 从库里恢复「已记过 procStart、还没退出」的进程身份，避免重启后重复记 procStart。
let recordedAtStart = loadLiveIdentities(dbPath: cfg.dbPath)
// 再对一次账：这些身份里有些其实早就死了（procd 自己被 kill / 机器重启，
// 它没法观测到别人退出）。给它们补一条 src='reconcile' 的 procExit，
// 否则任何「没有 procExit = 还在跑」的查询都会把它们当活的，
// 而且越老的死进程报得越久 —— 幽灵行恰好排在最前面。
// 实测第二轮评审：2b 的 751 行里 217 行（29%）是这种幽灵行。
let alreadyRecorded = reconcileDeadIdentities(dbPath: cfg.dbPath, recorded: recordedAtStart, buf: buf)
if !alreadyRecorded.isEmpty {
    log("从库里恢复了 \(alreadyRecorded.count) 个仍在运行的进程身份，不会重复记 procStart")
}
let scanner = ProcScanner(cfg: cfg, buf: buf, exits: exits, alreadyRecorded: alreadyRecorded)
let front = ForegroundWatcher(buf: buf)
let idleWatch = IdleWatcher(buf: buf, cfg: cfg)
let session = SessionWatcher(buf: buf)

exits.start()
scanner.start()
if cfg.watchForeground { front.start() }
session.start()

// 落盘跑在**专用串行队列**上，不占用主 run loop
let ioQueue = DispatchQueue(label: "local.procd.io", qos: .utility)
let flushTimer = DispatchSource.makeTimerSource(queue: ioQueue)
flushTimer.schedule(deadline: .now() + 1, repeating: 1.0, leeway: .milliseconds(200))
flushTimer.setEventHandler { buf.flush() }
flushTimer.resume()

// 主 run loop：空闲轮询 + 前台兜底核对
let tickTimer = Timer(timeInterval: 1.0, repeats: true) { _ in
    if cfg.watchIdle { idleWatch.poll() }
    if cfg.watchForeground { front.refresh() }
}
RunLoop.main.add(tickTimer, forMode: .common)

// 唤醒后空闲状态要重判，否则会拿睡眠前的时间戳算出一个巨大的空闲段
NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
) { _ in idleWatch.reset() }

var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler {
        log("收到信号 \(sig)，落盘退出")
        ioQueue.sync { buf.close() }
        lock?.release()
        exit(0)
    }
    s.resume()
    signalSources.append(s)
}

log("就绪 (pid \(ProcessInfo.processInfo.processIdentifier))，扫描间隔 \(cfg.scanMs)ms，空闲阈值 \(cfg.idleSec)s")
CFRunLoopRun()
