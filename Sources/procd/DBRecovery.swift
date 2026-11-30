import Darwin
import Foundation
import SQLite3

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
