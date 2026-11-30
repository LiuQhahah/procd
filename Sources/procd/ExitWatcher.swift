import Darwin
import Foundation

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
