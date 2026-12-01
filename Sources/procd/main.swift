import AppKit
import CoreGraphics
import Darwin
import Foundation
import IOKit
import SQLite3

// MARK: - main

var (cfg, mode) = parseArgs()
if case .version = mode {
    print("procd \(procdVersion())")
    exit(0)
}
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
      --health-sec <n>         健康度采样间隔，默认 60；0 = 不采样
      --selftest               自检 schema 与写入链路
      --status                 打印当前状态后退出（不采集、不抢锁）
      --metrics                打印 Prometheus 指标后退出（不采集、不抢锁）
      --version, -V            打印版本号后退出
      --help                   显示这段帮助

    输出:
      SQLite  event 表，一行一个事件
              health 表，一行一次健康度采样（daemon 自己的运行状况）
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
        print("丢弃计数   见下方健康度（health 表）")
    } else {
        print("（数据库还不存在，daemon 可能没启动过）")
    }

    // 健康度：这些数字以前只活在 daemon 内存里，--status 这个**另一个进程**
    // 根本看不到。现在由 daemon 每 60 秒落一行到 health 表，这里读回来。
    print(String(repeating: "─", count: 52))
    let h = readHealthSnapshot(dbPath: dbPath)
    if let r = h.row {
        let upMin = r.uptimeMs / 60_000
        print("健康度   \(h.isUp ? "新鲜" : "⚠ 陈旧")（\(h.ageMs / 1000) 秒前采样）")
        print("  已运行  \(upMin / 60)h\(upMin % 60)m   扫描 \(r.scanTicks) 轮")
        print("  已写出  \(r.eventsWritten) 条事件")
        print("  丢弃    \(r.droppedTotal) 条\(r.droppedTotal > 0 ? "  ⚠ 丢过数据！" : "")")
        print("  积压    \(r.sinkBacklog) 条\(r.sinkBacklog > 0 ? "  ⚠ 有 sink 写不进去" : "")")
        let gapSec = r.scanGapMaxMs / 1000
        // 这个数字容易被误判：macOS 在睡眠期间会合并定时器，
        // 实测出现 265 个 15–17 分钟的空档，全部落在 sleep→wake 窗口内。
        // 所以这里直接把「是不是睡眠导致的」讲出来，不让人自己去猜。
        if gapSec > 60 {
            print("  扫描空档 最大 \(gapSec) 秒 —— 超过 1 分钟通常是系统睡眠期间的"
                  + "定时器合并，不是采集停了")
        } else {
            print("  扫描空档 最大 \(gapSec) 秒（正常）")
        }
    } else {
        print("健康度   尚无记录（daemon 未启动过，或版本早于 health 表）")
    }
    exit(0)
}

// --metrics：Prometheus 文本格式，给采集器读。和 --status 给同一组事实，
// 只是换成人以外的消费者。不采集、不抢锁。
if case .metrics = mode {
    print(renderPrometheus(readHealthSnapshot(dbPath: cfg.dbPath), dbPath: cfg.dbPath),
          terminator: "")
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

// 自检：验证纯函数、schema、绑定、JSON 转义、回归断言，不需要任何权限
if isSelftest {
    let failures = runSelfTest(buf: buf)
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

// 健康度采样：把 daemon 自己的运行状况周期性落库。
//
// 为什么必须有这个：`MultiSink.backlog` / `droppedTotal` / `EventBuffer.droppedTotal`
// 这三个数字是「有没有丢数据」的唯一答案，但它们活在 daemon 内存里，
// `--status` 是**另一个进程**，永远看不到。以前只能人工 grep 日志。
//
// 现在每 healthSec 秒落一行 health 表，于是：
//   - `--status` 和 `--metrics` 能读回来
//   - 「上周三那次缺口期间丢了多少」能用一条 SQL 回答
//   - daemon 死了 `procd_up` 会变 0（而不是所有数字停在最后一刻、看起来正常）
let healthQueue = DispatchQueue(label: "local.procd.health", qos: .utility)
var healthTimer: DispatchSourceTimer?
if cfg.healthSec > 0 {
    let t = DispatchSource.makeTimerSource(queue: healthQueue)
    // 首次延迟 5 秒而不是立刻：让扫描先跑几轮，scanGapMax 才有意义。
    t.schedule(deadline: .now() + 5, repeating: .seconds(cfg.healthSec),
               leeway: .seconds(2))
    t.setEventHandler {
        let c = HealthCounters.shared.snapshot()
        // backlog / droppedTotal 要现读：它们随写入实时变化，
        // 不像 eventsWritten 那样是单调计数，快照晚了就失真。
        let row = HealthRow(
            tsMs: nowMs(),
            pid: Int32(getpid()),
            uptimeMs: c.uptimeMs,
            eventsWritten: c.eventsWritten,
            sinkBacklog: Int64(sink.backlog),
            droppedTotal: Int64(sink.droppedTotal + buf.droppedTotal),
            scanGapMaxMs: c.scanGapMaxMs,
            scanTicks: c.scanTicks)
        writeHealthRow(dbPath: cfg.dbPath, row)
    }
    t.resume()
    healthTimer = t
    log("健康度   → \(cfg.dbPath) (health 表，每 \(cfg.healthSec)s 一行)")
}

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
        // 退出前补最后一行健康度。为什么值得多这一次写：
        // 定时采样最长有 60 秒的空窗，如果 daemon 恰好在两次采样之间退出，
        // 「最终状态」就会缺失 —— 而人往往正是在它退出之后才去查库。
        // 这一行让 --status 在 daemon 停掉后依然能说出「它停之前是什么样」。
        if cfg.healthSec > 0 {
            let c = HealthCounters.shared.snapshot()
            writeHealthRow(dbPath: cfg.dbPath, HealthRow(
                tsMs: nowMs(),
                pid: Int32(getpid()),
                uptimeMs: c.uptimeMs,
                eventsWritten: c.eventsWritten,
                sinkBacklog: Int64(sink.backlog),
                droppedTotal: Int64(sink.droppedTotal + buf.droppedTotal),
                scanGapMaxMs: c.scanGapMaxMs,
                scanTicks: c.scanTicks))
        }
        lock?.release()
        exit(0)
    }
    s.resume()
    signalSources.append(s)
}

log("就绪 (pid \(ProcessInfo.processInfo.processIdentifier))，扫描间隔 \(cfg.scanMs)ms，空闲阈值 \(cfg.idleSec)s")
CFRunLoopRun()
