import AppKit
import Darwin
import Foundation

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

        // 健康度：记录本轮扫描完成，并顺带算出「距上一轮隔了多久」。
        // 这个间隔是最容易被误判的指标 —— macOS 在系统睡眠期间会合并定时器，
        // 实测出现 265 个 15–17 分钟的空档，全部落在 sleep→wake 窗口内、
        // 醒着时一个都没有。不知道这件事就会把睡眠当成采集故障。
        HealthCounters.shared.recordScanTick()
    }

    private func encodeArgs(_ args: [String]) -> String {
        let items = args.map { "\"" + jsonEscape($0) + "\"" }
        return "[" + items.joined(separator: ",") + "]"
    }
}
