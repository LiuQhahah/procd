import Darwin
import Foundation


/// 自检：验证纯函数、schema、绑定、JSON 转义、回归断言，不需要任何权限。
///
/// 返回失败项数。调用方决定怎么退出。
func runSelfTest(buf: EventBuffer) -> Int {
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
    return failures
}
