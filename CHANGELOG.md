# Changelog

本项目遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [未发布]

**健康度落库 + `--metrics`。** 起因是一个具体的问题：`--status` 是**另一个进程**，
它能查到库里的数据，但看不到 daemon 内存里那三个最要紧的数字 —— 待重试队列多长、
累计丢了多少条、缓冲溢出过几次。`MultiSink.backlog` / `droppedTotal` /
`EventBuffer.droppedTotal` 都是 public 的，但 grep 全项目只有 `SelfTest.swift`
在断言它们，生产路径上**没有任何消费者**。daemon 跑起来之后这些数字就随内存消失，
只能靠人工 `grep '⚠' 日志` 去翻 —— 而 README 说的是「失败要么重试要么可见，
绝不静默丢数据」。

### 新增

- **`health` 表** —— 每 `--health-sec`（默认 60）秒落一行 daemon 自己的运行状况：
  `uptime_ms` / `events_written` / `sink_backlog` / `dropped_total` /
  `scan_gap_max_ms` / `scan_ticks`。和 `event` 同库，所以「那次缺口期间丢了几个
  事件」这类问题能用一条 SQL 跨两张表回答。一小时才 60 行，一年 52 万行，
  相对 event 表可忽略，但 `retain.sh` 仍按同一天数裁 —— 保留策略不该有例外。
- **`--status` 增加健康度段落** —— 直接给出「新鲜/陈旧」「丢过几条」「积压几条」，
  并把「扫描空档超过 1 分钟」明确标注为「通常是系统睡眠期间的定时器合并，
  不是采集停了」。这个现象实测有 265 个 15–17 分钟的空档，**全部**落在
  sleep→wake 窗口内、醒着时一个都没有；不写清楚就会被当成采集故障。
- **`--metrics`** —— Prometheus exposition format。不采集、不抢锁，可以和
  `node_exporter` 的 textfile collector 配合，也可以挂成 launchd 定时跑。
  关键是 `procd_up` 与 `procd_health_age_seconds`：daemon 挂掉后所有数字都会
  停在最后一刻、看起来一切正常，只有这两个指标能识破。
- **`check.sh` 从六道门扩到七道** —— 新增「健康度与 `--metrics`」门，9 项检查：
  `up` 在新鲜/陈旧两种状态下分别是 1/0、`--status` 也标出陈旧、无记录时给 -1
  而不是 0（0 会被读成「一切正常」，而事实是「不知道」）、输出是合法
  exposition format、真实起 daemon 跑两个采样周期确认 health 表在长、
  `events_written` 单调不减、`scan_ticks` 在涨。
- **`tools/queries.sql` 第 9–12 条** —— 健康度历史、一条 SQL 回答「有没有丢过
  数据」、daemon 掉线时间段、以及「扫描空档 vs 系统睡眠」的对齐查询。
- `--selftest` 断言从 37 条增到 55 条，`check.sh` 的断言下限从 35 提到 50。
- **`tools/correlate.sql` + `tools/correlate.sh`** —— 6 条跨库关联查询，把
  「打了字」和「谁在前台」拼起来。两个库没有共同键，只能按 `ts_ms` 做 as-of
  join（对每个按键回查它之前最近的一次前台切换）。查询覆盖：每个 App 实际打了
  多少字、前台切换后多久开始打字、前台与按键打架的异常、两库一致率体检、
  复制后多久粘贴、睡眠期间有没有漏采。
- **`check.sh` 从七道门扩到八道** —— 新增「跨库关联查询」门，4 项检查：6 条
  查询全量跑通、逐条可跑（`--query 1–6` 的切片不能把 ATTACH 头切掉）、占位符
  未替换时必须报错、路径带单引号时必须拒绝。

### 修复

- `retain.sh` 在**没有 `health` 表的老库**上会报 `no such table: health` 并以
  非零退出 —— 而那时 event 的清理已经成功了，报错会让人以为整次清理失败。
  改成先查 `sqlite_master` 再决定要不要删。
- **CI 从不由 push 触发** —— `ci.yml` 写的是 `branches: [main]`，而仓库实际分支
  是 `master`，所以只有手动 `workflow_dispatch` 能跑。从 activityd 复制配置时
  没跟着改分支名（activityd 那边确实是 `main`，所以那边一直正常）。

### 发布卫生

- 补 `v1.1.0` tag（打在 `3c94422`，即 1.1.0 的 CHANGELOG 段落定稿的那个 commit）。
  之前 `--version` 报 1.1.0、CHANGELOG 有 `[1.1.0]` 段落，但仓库一个 tag 都没有。
- README 补 CI / Release / License 三个徽章，与 activityd 一致。
- `LICENSE` 的版权人从 `qiang_liu` 改为 `Qiang Liu`，与 activityd 和 git 提交身份统一。

## [1.1.0] — 2026-11-30

三轮 `/code-review` 之后的收尾：把「能采到数据」变成「能放心长期跑」。

### 新增

- **`tools/report.sh`** —— 直接回答最初那个问题。`./tools/report.sh` 输出今天每个
  App 的前台分钟数和当天合计，支持 `--yesterday` / `--date` / `--days N` / `--top N`。
  口径与 `tools/queries.sql` 第 1 条完全一致（相邻 foreground 之差，扣掉空闲/锁屏/睡眠）。
- **`retain.sh` + 每日定时清理** —— 实测约 61 MB/天、22 GB/年，原来只有一段让用户
  自己粘的 SQL。`install.sh` 默认装一个每天 03:30 跑的 launchd 任务
  （`local.procd.retain`），保留最近 90 天；`PROCD_RETAIN_DAYS` 可改，`=0` 关闭。
  删 SQLite 行之后 `VACUUM`（实测 38 MB → 1.9 MB 只需 0.02 秒），并删掉文件名日期
  过期的 `events-YYYY-MM-DD.jsonl`。
- **`--version` / `-V`** —— 输出 `procd 1.1.0`。版本号有两个真源（`App/Info.plist`
  和 `Sources/procd/Config.swift` 的 `procdVersionFallback`），`build.sh` 会校验，
  漂移时直接失败。
- **`LICENSE`**（MIT）、本文件、`.github/workflows/ci.yml`。
- **`check.sh` 从四道门扩到六道** —— 新增「保留策略」和「报告脚本」两道门，
  两个都做过变异测试（改回错误实现会变红）。

### 变更

- **源码从 1 个文件拆成 12 个**（`Sources/procd/`）。`main.swift` 现在只放入口和
  运行循环（257 行），其余按职责分开：`Support` / `Event` / `Config` / `Sinks` /
  `ProcSys` / `ExitWatcher` / `ProcScanner` / `Watchers` / `InstanceLock` /
  `DBRecovery` / `SelfTest`。拆分是纯搬运：新旧二进制的 selftest 输出、schema、
  字段值、JSONL 结构、8 秒真实采集的事件数与 kind 分布全部逐项对比一致。
- **`--selftest` 的断言块抽成 `runSelfTest(buf:) -> Int`**，从 `main` 的顶层代码
  搬进 `SelfTest.swift`。自检不再直接 `exit`，由调用方决定退出码。
- `build.sh` / `check.sh` 改用 `Sources/procd/*.swift` 通配符编译，加文件不用改脚本。
- 文件权限归一：源文件/README/sql/plist/LICENSE/CHANGELOG 644，六个 `.sh` 755。

### 修复

- **`date -j -f "%Y-%m-%d"` 解析出的是此刻时分秒，不是当天零点** —— `report.sh`
  第一版因此把「今天」的窗口算成从 09:25 开始，早上的数据全部漏掉。必须补
  `-v0H -v0M -v0S`。
- **`PRAGMA busy_timeout=5000;` 会把 `5000` 打到 stdout**，混进正常输出。改用
  `sqlite3 -cmd ".timeout 5000"`。
- **`retain.sh` 的库校验太松** —— 原来只查 `event.kind`，但 activityd 的库也有
  这一列，`--dry-run` 直接放行。改成查 `pid` / `start_ms` / `duration_ms` 三列。
- **`retain.sh` 只给 `--db` 时 JSONL 目录仍指向生产路径** —— 在临时库上试一下就
  会删掉生产 JSONL。改成跟随库所在目录。
- **门 6 第一版是假绿的** —— 造的测试库里没有 away 区间，把扣减逻辑删掉门依然
  通过。补上 4 分钟空闲区间、断言 `TestAppA=6 分钟` 才真的守住。

## [1.0.0] — 2026-11-26

首个可用版本。定位：**只做数据产生** —— 把进程的生死、前台切换、用户空闲/锁屏/睡眠
原样落盘，不做聚合、不做判断、不清理旧数据。

### 采集

- **进程启停**：`proc_listallpids` + `proc_pidinfo` 枚举（约 1.3 ms / 900 进程），
  1 秒一轮扫描发现新进程；`kqueue` 的 `NOTE_EXIT` 逐个注册捕获退出（批量注册时
  只要一个 pid 失效就整体返回 ENOENT，一个都注册不上）。
- **进程身份 = `(pid, start_ms)`**，`start_ms` 是内核记录的真实启动时刻。pid 会被
  复用，只用 pid 做键会把新进程的 CPU 记到旧进程头上（第二轮评审的 CRITICAL）。
- **存活时长用单调时钟算**：`duration_ms` 不是 `ts - start_ms`。墙钟被 NTP 往回拨
  时后者会虚增（实测虚增 12.8 倍），改用 `mach_absolute_time` 的差值。
- **累计 CPU**：`proc_pid_rusage` 的 `ri_user_time + ri_system_time`，退出时写进
  `procExit.cpu_ms`，可以和 `duration_ms` 对比看出「谁只是挂着」。
- **前台 App**：`NSWorkspace.didActivateApplicationNotification`。过滤系统外壳
  （锁屏界面 / 认证弹窗 / 屏保 / 注销确认），否则用户点个确认框就被算成用了一个 App。
- **空闲**：`IOHIDSystem` 的 `HIDIdleTime`，与屏保同源，统计全部 HID 输入。
- **锁屏 / 睡眠**：`CGSessionCopyCurrentDictionary` 的 `CGSSessionScreenIsLocked` +
  `NSWorkspace` 的 `willSleep` / `didWake` / `sessionResign` / `sessionBecome`。

### 写入

- SQLite（`event` 表，4 个索引）+ JSONL（按天切分）双写，`MultiSink` 统一分发。
- 采集回调只 `buf.append`，绝不碰 IO；专用串行队列每秒批量落库。
- 写失败不丢数据：每个 sink 各自维护待重试队列（上限 20000 条，溢出计数可见）。
  早先是「整批回灌」，导致已写成功的 sink 被重复写（实测 5–11 倍重复）。

### 健壮性

- 单实例 `flock`，锁冲突退出码 0（不是失败，是「别人已经在干了」），避免 launchd
  每 10 秒空转重启。
- 时间戳单调性：`lastTsMs = max(wall, lastTsMs + 1)`，墙钟追回后自动恢复真实时刻，
  不留永久偏移（试过 `tsSkew` 累积写法，实测回拨 60 秒后永久超前 59 秒）。
- 重启不重复记 `procStart`：启动时从库里恢复「已记过、还没退出」的身份。
- 启动对账：procd 自己被 kill 期间死掉的进程补一条 `src='reconcile'` 的
  `procExit`，`duration_ms` 留 NULL（确切时刻不知道，编数字比留空更坏）。
- 系统接口全部**不需要 TCC 授权**。
