import Foundation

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
    /// 健康度采样间隔（秒）。0 = 不采样。
    ///
    /// 60 秒是个折中：采样太密会和事件写入抢库锁，太疏则 daemon 挂掉后
    /// `procd_up` 要很久才变 0。这个表每小时才 60 行，一年 52 万行 —— 和
    /// event 表比可以忽略，所以不需要单独设保留策略。
    var healthSec: Int = 60
}

/// 启动模式。用 enum 而不是把 "help" 塞进名为 err 的字符串里 ——
/// 那样 main 里必须用 `err == "help"` 去分辨，读起来像错误处理，实际是正常路径。
enum Mode {
    case run          // 正常采集
    case status       // 只打印状态后退出
    case metrics      // 只打印 Prometheus 指标后退出
    case selftest     // 跑自检
    case help         // 打印用法
    case version      // 打印版本号
    case badArgument(String)
}

/// 版本号的兜底值。裸二进制读不到 bundle 的 Info.plist，只能靠这个。
///
/// **必须和 App/Info.plist 的 CFBundleShortVersionString 保持一致** ——
/// build.sh 会校验，两处漂移时直接编译失败。理由：报 bug 时 `--version`
/// 得能唯一确定是哪个版本，两个真源给出两个答案就没法查了。
let procdVersionFallback = "1.1.0"

/// 优先读 bundle 里的 Info.plist（.app 运行时），读不到用兜底值（裸二进制）。
func procdVersion() -> String {
    if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !v.isEmpty {
        return v
    }
    return procdVersionFallback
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
        case "--health-sec":
            guard let v = takeValue("--health-sec"), let n = Int(v) else {
                return (cfg, .badArgument("--health-sec 需要一个整数（秒）"))
            }
            // 下限 5 秒：再密就是在和事件写入抢锁，而健康度不需要秒级分辨率。
            cfg.healthSec = n <= 0 ? 0 : max(5, n)
        case "--selftest": mode = .selftest
        case "--version", "-V": mode = .version
        case "--status": mode = .status
        case "--metrics": mode = .metrics
        case "--help", "-h": return (cfg, .help)
        default: return (cfg, .badArgument(a[i]))
        }
        i += 1
    }
    return (cfg, mode)
}
