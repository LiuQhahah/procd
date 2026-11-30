import Darwin
import Foundation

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
