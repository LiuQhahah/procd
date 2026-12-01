import Darwin
import Foundation
import SQLite3

// MARK: - 健康度：为什么需要这张表
//
// `--status` 是**另一个进程**。它能查到库里的数据，但看不到 daemon 内存里
// 那三个最要紧的数字：待重试队列有多长、累计丢了多少条、缓冲溢出过几次。
//
// 于是出现一个很别扭的局面：`MultiSink.backlog` / `droppedTotal` 和
// `EventBuffer.droppedTotal` 都是公开的，但生产路径上**没有任何东西消费它们**
// —— grep 全项目，只有 SelfTest 在断言。daemon 跑起来之后，这些数字就随着
// 进程内存一起消失了，只能靠人工 `grep '⚠' 日志` 去翻。
//
// 而「静默丢数据」恰恰是这个项目最不能接受的一种失败（README 的
// 「失败要么重试要么可见，绝不静默丢数据」）。所以：**把计数定期落库**，
// 让它和事件数据待在同一个地方，用同一条 SQL 就能问。
//
// 顺带解决了另一个问题：健康数据本身就是「观测观测者」。
// 它验证的是本项目自己的设计哲学 —— 只产原料、口径交给下游。

// MARK: - 采集侧计数器

/// 进程内的累积计数器。采集侧只调用 `record*`，不碰 IO。
///
/// 用单例而不是层层传参：`ProcScanner` 和 `MultiSink` 分属两条队列，
/// 中间隔着 `EventBuffer`，把计数器一路传下去会污染它们的构造函数，
/// 而它们对「健康度」本不该有任何概念。
final class HealthCounters {
    static let shared = HealthCounters()

    private let lock = NSLock()
    private var eventsWritten: Int64 = 0
    private var scanTicks: Int64 = 0
    private var scanGapMaxMs: Int64 = 0
    private var lastScanNs: UInt64 = 0
    private let startedMonoNs = monoNowNs()

    private init() {}

    /// 本进程累计写进 sink 的事件条数（成功写出的，不含丢弃）。
    func recordEventsWritten(_ n: Int) {
        guard n > 0 else { return }
        lock.lock(); eventsWritten += Int64(n); lock.unlock()
    }

    /// 每完成一轮进程表扫描调用一次。顺带算出「两次扫描之间隔了多久」。
    ///
    /// 这个间隔是本项目最容易误判的一个指标：macOS 在系统睡眠期间会把
    /// 定时器合并节流（`ProcessType=Background` 的代价），实测出现 265 个
    /// 15–17 分钟的空档，**全部**落在 sleep→wake 窗口内、醒着时一个都没有。
    /// 不知道这件事的话，看到空档会以为采集停了。
    ///
    /// 所以这里记的是**最大值**而不是平均值：平均值会被 86400 次正常的
    /// 1 秒间隔稀释到看不出问题，而「最大 17 分钟」一眼就知道要去看睡眠记录。
    func recordScanTick() {
        let now = monoNowNs()
        lock.lock()
        if lastScanNs != 0 {
            let gapMs = monoNsToMs(now &- lastScanNs)
            if gapMs > scanGapMaxMs { scanGapMaxMs = gapMs }
        }
        lastScanNs = now
        scanTicks += 1
        lock.unlock()
    }

    /// 一次性取走所有计数（采样时刻的快照）。
    func snapshot() -> (eventsWritten: Int64, scanTicks: Int64,
                        scanGapMaxMs: Int64, uptimeMs: Int64) {
        lock.lock(); defer { lock.unlock() }
        return (eventsWritten, scanTicks, scanGapMaxMs,
                monoNsToMs(monoNowNs() &- startedMonoNs))
    }
}

// MARK: - 健康记录

/// 一行健康记录。字段刻意少而硬：每一个都要能回答一个具体问题。
struct HealthRow {
    var tsMs: Int64
    var pid: Int32
    var uptimeMs: Int64
    /// 本进程累计写出的事件数（单调递增；两次采样之差 = 这段时间的吞吐）
    var eventsWritten: Int64
    /// 当前待重试队列长度。>0 表示有 sink 写不进去
    var sinkBacklog: Int64
    /// 累计丢弃：缓冲溢出 + 重试队列封顶。**只要不是 0 就说明丢过数据**
    var droppedTotal: Int64
    /// 两次扫描之间的最大间隔。正常约等于 scanMs
    var scanGapMaxMs: Int64
    /// 累计扫描轮次。停住不涨 = 采集挂了
    var scanTicks: Int64

    /// 建表语句。和 `event` 表放在同一个库里 —— 健康数据也要能用同一条
    /// SQL 和业务事件一起查（比如「那次缺口期间丢了几个事件」）。
    static let createSQL = """
    CREATE TABLE IF NOT EXISTS health(
      ts_ms          INTEGER PRIMARY KEY,
      pid            INTEGER NOT NULL,
      uptime_ms      INTEGER NOT NULL,
      events_written INTEGER NOT NULL,
      sink_backlog   INTEGER NOT NULL,
      dropped_total  INTEGER NOT NULL,
      scan_gap_max_ms INTEGER NOT NULL,
      scan_ticks     INTEGER NOT NULL
    );
    """
}

/// 把一行健康记录写进库。
///
/// 每次开独立连接：60 秒一次，开销可以忽略；而共用 `SQLiteSink` 的连接
/// 要跨 IO 队列和采样队列，得再加一把锁 —— 为了省一次 open 引入并发风险不值得。
func writeHealthRow(dbPath: String, _ row: HealthRow) {
    var db: OpaquePointer?
    guard sqlite3_open(dbPath, &db) == SQLITE_OK else {
        sqlite3_close(db)
        return
    }
    defer { sqlite3_close(db) }
    // 撞上 retain.sh 的 VACUUM 或用户查询时等一会儿，而不是直接丢掉这次采样。
    // 健康记录丢一条不影响判断（下一条 60 秒后就来），但能等到就别丢。
    sqlite3_busy_timeout(db, 3000)
    var st: OpaquePointer?
    let sql = """
    INSERT OR REPLACE INTO health(ts_ms,pid,uptime_ms,events_written,
                                  sink_backlog,dropped_total,scan_gap_max_ms,scan_ticks)
    VALUES(?,?,?,?,?,?,?,?);
    """
    guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
    defer { sqlite3_finalize(st) }
    sqlite3_bind_int64(st, 1, row.tsMs)
    sqlite3_bind_int(st, 2, row.pid)
    sqlite3_bind_int64(st, 3, row.uptimeMs)
    sqlite3_bind_int64(st, 4, row.eventsWritten)
    sqlite3_bind_int64(st, 5, row.sinkBacklog)
    sqlite3_bind_int64(st, 6, row.droppedTotal)
    sqlite3_bind_int64(st, 7, row.scanGapMaxMs)
    sqlite3_bind_int64(st, 8, row.scanTicks)
    sqlite3_step(st)
}

// MARK: - 从库里读健康度

/// 最近一条健康记录 + 从 event 表算出来的几个数字。
/// `--status` 和 `--metrics` 共用这一份，两个出口给同一组事实。
struct HealthSnapshot {
    var row: HealthRow?
    var ageMs: Int64            // 最近一条健康记录距今多久（nil 时为 -1）
    var eventRows: Int64
    var unpaired: Int64
    var lastEventAgeMs: Int64

    /// daemon 是否还活着。判据是「最近一条健康记录在 3 个采样周期内」——
    /// 采样间隔 60 秒，留 3 倍余量容忍一次慢采样。
    var isUp: Bool { ageMs >= 0 && ageMs < 180_000 }
}

func readHealthSnapshot(dbPath: String) -> HealthSnapshot {
    var snap = HealthSnapshot(row: nil, ageMs: -1, eventRows: 0,
                              unpaired: 0, lastEventAgeMs: -1)
    guard let db = openReadOnly(dbPath) else { return snap }
    defer { sqlite3_close(db) }
    // 只读打开可能撞上正在写的 daemon，等一会儿而不是直接放弃。
    sqlite3_busy_timeout(db, 2000)

    func scalar(_ sql: String) -> Int64? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_ROW else { return nil }
        if sqlite3_column_type(st, 0) == SQLITE_NULL { return nil }
        return sqlite3_column_int64(st, 0)
    }

    // health 表可能还不存在（老库、或 daemon 刚启动还没采第一次）
    if let ts = scalar("SELECT max(ts_ms) FROM health") {
        var st: OpaquePointer?
        let sql = """
        SELECT pid,uptime_ms,events_written,sink_backlog,dropped_total,
               scan_gap_max_ms,scan_ticks
        FROM health WHERE ts_ms = \(ts);
        """
        if sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK {
            if sqlite3_step(st) == SQLITE_ROW {
                snap.row = HealthRow(
                    tsMs: ts,
                    pid: Int32(sqlite3_column_int(st, 0)),
                    uptimeMs: sqlite3_column_int64(st, 1),
                    eventsWritten: sqlite3_column_int64(st, 2),
                    sinkBacklog: sqlite3_column_int64(st, 3),
                    droppedTotal: sqlite3_column_int64(st, 4),
                    scanGapMaxMs: sqlite3_column_int64(st, 5),
                    scanTicks: sqlite3_column_int64(st, 6))
                snap.ageMs = max(0, nowMs() - ts)
            }
        }
        sqlite3_finalize(st)
    }

    snap.eventRows = scalar("SELECT count(*) FROM event") ?? 0
    snap.lastEventAgeMs = scalar("SELECT max(ts_ms) FROM event").map { max(0, nowMs() - $0) } ?? -1
    snap.unpaired = scalar("""
        SELECT count(*) FROM event s
        WHERE s.kind='procStart' AND s.pid IS NOT NULL AND s.start_ms IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM event e
                          WHERE e.kind='procExit' AND e.pid=s.pid AND e.start_ms=s.start_ms)
        """) ?? 0
    return snap
}

// MARK: - Prometheus 文本格式

/// 渲染成 Prometheus exposition format（text/plain; version=0.0.4）。
///
/// 为什么是 Prometheus 格式而不是别的：它是这个领域唯一一个「随便什么进程
/// 打印几行文本就能被采集」的格式，不需要 SDK、不需要常驻 agent。
/// `procd --metrics` 可以挂成 launchd 每 15 秒跑一次，也可以被
/// node_exporter 的 textfile collector 直接读走。
///
/// 但**不建议**为这个项目常驻一个 Prometheus —— 十几个数字用不上时序库。
/// 真需要时，这些指标的价值在于回答「今天比昨天差吗」，
/// 而这个问题用 `health` 表里两行 SQL 也能答。格式的用处是「哪天你想接了，不用改代码」。
func renderPrometheus(_ s: HealthSnapshot, dbPath: String) -> String {
    var out = ""
    func metric(_ name: String, _ help: String, _ type: String, _ value: String) {
        out += "# HELP \(name) \(help)\n# TYPE \(name) \(type)\n\(name) \(value)\n"
    }

    // 头两个是**最要紧**的：daemon 死了，后面所有数字都会停在最后一刻，
    // 看起来一切正常。`up` 和 `health_age_seconds` 是唯一能识破这件事的。
    metric("procd_up",
           "1 = daemon 在最近 3 个采样周期内写过健康记录",
           "gauge", s.isUp ? "1" : "0")
    metric("procd_health_age_seconds",
           "最近一条健康记录距今秒数；持续增长说明 daemon 已停",
           "gauge", s.ageMs < 0 ? "-1" : String(s.ageMs / 1000))

    if let r = s.row {
        metric("procd_uptime_seconds", "daemon 已运行秒数", "gauge",
               String(r.uptimeMs / 1000))
        metric("procd_events_written_total",
               "本进程累计写出的事件数", "counter", String(r.eventsWritten))
        metric("procd_scan_ticks_total",
               "本进程累计完成的进程表扫描轮次", "counter", String(r.scanTicks))
        metric("procd_scan_gap_max_seconds",
               "两次扫描之间的最大间隔；远大于抓取间隔通常是系统睡眠导致的定时器合并",
               "gauge", String(r.scanGapMaxMs / 1000))
        metric("procd_sink_backlog",
           "待重试队列长度；>0 表示有 sink 写不进去", "gauge", String(r.sinkBacklog))
        metric("procd_dropped_total",
               "累计丢弃事件数（缓冲溢出 + 重试队列封顶）；非 0 即丢过数据",
               "counter", String(r.droppedTotal))
    } else {
        // 没有健康记录时不要凭空造 0 —— 0 会被读成「一切正常」，
        // 而事实是「不知道」。用 -1 让告警规则能区分这两件事。
        out += "# 尚无健康记录（daemon 未启动过，或版本早于 health 表）\n"
        metric("procd_events_written_total", "本进程累计写出的事件数", "counter", "-1")
        metric("procd_scan_ticks_total", "本进程累计完成的进程表扫描轮次", "counter", "-1")
        metric("procd_scan_gap_max_seconds", "两次扫描之间的最大间隔", "gauge", "-1")
        metric("procd_sink_backlog", "待重试队列长度", "gauge", "-1")
        metric("procd_dropped_total", "累计丢弃事件数", "counter", "-1")
    }

    metric("procd_db_events", "库里的事件总行数", "gauge", String(s.eventRows))
    metric("procd_unpaired_identities",
           "有 procStart 但无 procExit 的进程身份数（含仍在运行的）",
           "gauge", String(s.unpaired))
    metric("procd_last_event_age_seconds",
           "最近一条事件的距今秒数；持续增长说明采集停了",
           "gauge", s.lastEventAgeMs < 0 ? "-1" : String(s.lastEventAgeMs / 1000))
    return out
}
