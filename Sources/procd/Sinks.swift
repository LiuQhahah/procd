import Darwin
import Foundation
import SQLite3

// MARK: - Sink

protocol Sink: AnyObject {
    /// 返回 false 表示这批没写进去（比如拿不到写锁），调用方应把事件放回缓冲重试。
    @discardableResult func write(_ events: [Event]) -> Bool
    func flush()
    func close()
}

/// 告诉 sqlite3_bind_text：这个字符串是临时的，SQLite 要自己拷贝一份。
/// 值 -1 是 SQLite 的约定，Swift 里没有导出成常量。
let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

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

              当前版本只写 event 和 health 两张表。这些表不会被改动，但新事件也写不进去。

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
        // health 表和 event 同库：健康数据也要能和业务事件一起查
        // （「那次缺口期间丢了几个事件」这类问题跨两张表）。
        exec(HealthRow.createSQL)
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
          AND name NOT IN ('event','health')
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
        // 健康度：只统计「整批都写成功了」的条数。
        // 放在这里而不是每个 sink 里，是因为 MultiSink 有 N 个 sink，
        // 在那边计数会把同一条事件算 N 遍。
        HealthCounters.shared.recordEventsWritten(batch.count)
        sink.flush()
    }

    func close() {
        flush()
        sink.close()
    }
}
