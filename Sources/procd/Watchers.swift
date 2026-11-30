import AppKit
import CoreGraphics
import Foundation
import IOKit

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
