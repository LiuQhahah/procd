# procd

[![CI](https://github.com/LiuQhahah/procd/actions/workflows/ci.yml/badge.svg)](https://github.com/LiuQhahah/procd/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/LiuQhahah/procd)](https://github.com/LiuQhahah/procd/releases)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

macOS 上常驻采集**进程的生死、前台切换、用户空闲/锁屏/睡眠的原始事件**，落成数据。

**它只做这一件事**：采集 + 落盘。不聚合、不统计、不分析、不出报表、不判断你干了什么。
「今天用了多久 Firefox」这类问题，都由你用 SQL 从原料里自己算。

单个 Swift 可执行文件，无第三方依赖。和 [activityd](../activityd) 并列，各采各的，互不影响。

---

## 它回答什么问题

**「电脑上跑了哪些进程，每个跑了多久，我到底用了哪些软件多久？」**

procd 记三类原料，组合起来就能算：

| 想知道 | 用哪类事件 |
| --- | --- |
| 某个进程活了多久 | `procStart` + `procExit`（`duration_ms` 已经算好） |
| 我在哪个 App 上待着 | `foreground`（相邻两次之间的时间算给前一个） |
| 我到底在不在电脑前 | `idleStart` / `idleEnd` / `lock` / `unlock` / `sleep` / `wake` |
| 谁真的在算、谁只是挂着 | `procExit.cpu_ms`（累计 CPU）对比 `duration_ms`（墙钟） |

**「使用时长」没有唯一正确口径**，所以 procd 不替你决定 —— 它把原料记全，口径交给下游。
「前台时间扣掉空闲」和「进程存活总时长」是两个完全不同的数字，两个都能算出来，见
[`tools/queries.sql`](tools/queries.sql)。

最常用的那个问题（今天用了哪些软件、各多久）已经包成一条命令：

```bash
./tools/report.sh
```

---

## 能做什么

下面这些查询都在真实数据上跑通了，直接抄。完整版见 [`tools/queries.sql`](tools/queries.sql)。

### 1. 【主口径】今天每个 App 用了多久

一条命令就够：

```bash
./tools/report.sh                 # 今天
./tools/report.sh --yesterday     # 昨天
./tools/report.sh --days 7        # 最近 7 天
./tools/report.sh --date 2026-11-27 --top 5
```

口径：把相邻两次 `foreground` 之间的时间算给前一个 App，再扣掉中间的空闲/锁屏/睡眠。
实测输出（本机 2026-11-30 09:26）：

```
   日期            App         分钟
----------  -----------------  ----
2026-11-30  Google Chrome       9.6
2026-11-30  Firefox             8.6
2026-11-30  WeChat              1.5
2026-11-30  Microsoft Outlook   0.8
2026-11-30  Microsoft Teams     0.5
2026-11-30  iTerm2              0.2
2026-11-30  ego lite            0.2
2026-11-30  System Settings     0.0

   日期     当天合计分钟  用过几个App
----------  ------------  -----------
2026-11-30          22.5            8
```

同一口径的完整版（含更多列、跨天对比）在 [`tools/queries.sql`](tools/queries.sql) 第 1 条：

```bash
sqlite3 -header -column ~/.local/share/procd/procd.db < tools/queries.sql
```

> **注意**：这个查询会把空闲/锁屏/睡眠三类区间**先合并去重再扣减**。
> 因为它们经常同时成立（锁屏时会顺带触发空闲，睡眠期间也常常在空闲里），
> 分别求和再扣会把重叠部分扣两次。实测锁屏 10 分钟、期间第 60 秒触发空闲，
> 直接相加会扣 18 分钟，把 20 分钟的前台时长算成 12 分钟。

### 2. 谁在偷跑：启动即退出的短命进程

反复重试的东西会在这里露头（`duration_ms < 2000` 且至少 3 次）：

```
     app        次数  平均存活秒       最近一次
--------------  ----  ----------  -------------------
bash            1052        0.93  2026-11-27 18:08:18
gh               668        1.04  2026-11-27 18:02:30
rustc            664        0.89  2026-11-27 13:46:38
sleep            623        0.71  2026-11-27 18:06:18
Python           427        0.95  2026-11-27 18:05:21
node             392        0.59  2026-11-27 17:44:38
head             391        0.93  2026-11-27 18:07:31
tmux             378        0.82  2026-11-27 17:43:44
```

这台机器上 `gh` 一分钟起一次、`bash`/`sleep`/`head` 大量瞬时进程 —— 都是 shell 脚本和
agent 在跑，不是故障。真要看「有东西在反复重试」得看 `最近一次` 是否持续刷新且次数异常增长。

### 3. CPU 时间排行：谁真在算，谁只是挂着

`cpu_ms` 是累计 CPU 时间，和墙钟存活时长对比就能看出常驻空转：

| App | 退出次数 | CPU秒 | 存活秒 | CPU占用百分比 |
| --- | --- | --- | --- | --- |
| rustc | 1167 | 152.7 | 11585.2 | 1.32 |
| Google Chrome Helper (Aperitif) | 5655 | 82.9 | 1030174.0 | 0.01 |
| spotlightknowledged | 16 | 81.9 | 6580.9 | 1.24 |
| Python | 793 | 44.6 | 74233.3 | 0.06 |
| mdworker_shared | 9272 | 24.9 | 607462.6 | 0.00 |

`mdworker_shared` 活了 607462 秒（约 7 天累计）只用了 24.9 秒 CPU —— 典型的「挂着等活干」。
`rustc` 和 `clippy-driver`（2.24%）是真在算的。

### 4. 谁一直在后台开着

```
           App             pid       启动时刻        已存活小时      来源      procStart条数
-------------------------  ---  -------------------  ----------  ------------  -------------
loginwindow                415  2026-11-27 10:10:18         8.0  采集期内启动              1
distnoted                  698  2026-11-27 10:10:23         8.0  采集期内启动              1
cfprefsd                   700  2026-11-27 10:10:23         8.0  采集期内启动              1
secd                       705  2026-11-27 10:10:23         8.0  采集期内启动              1
talagentd                  759  2026-11-27 10:10:23         8.0  采集期内启动              1
trustd                     763  2026-11-27 10:10:23         8.0  采集期内启动              1
```

`procStart条数` 恒为 1 是正确状态；**大于 1 说明库里有重启造成的重复 `procStart`**，
跑 `./migrate-dedupe.sh` 清理。

> 这台机器 10:09 重启过，所以「采集前就在跑」那批已经全部退出、不再出现在列表里。
> `procStart条数` 那一列恒为 1 —— 如果看到 2 以上，说明库里有历史重复，
> 用 `migrate-dedupe.sh` 清一次。

### 5. 喂给别的工具

JSONL 一行一个事件：

```bash
# 实时消费
tail -f ~/.local/share/procd/events-$(date +%F).jsonl | your-consumer

# 只看退出事件，算存活时长分布
jq -r 'select(.kind=="procExit") | "\(.app)\t\(.duration_ms)"' \
  ~/.local/share/procd/events-*.jsonl | sort | head -50

# 找出所有 Python 进程的完整命令行（需要 daemon 用 --argv 启动）
# 注意：默认 argv 是关的，content 为 null，这里会输出 null
jq -r 'select(.kind=="procStart" and .app=="Python") | .content // empty' \
  ~/.local/share/procd/events-*.jsonl | head
```

### 它不做什么

不做报表、不做图表、不判断你在「写代码」还是「聊天」、不自动分类、不合并同一次会话。

它保证的是：**只要它看见了，就一条不少地记下来，带毫秒时间戳和进程身份**。
「看见」有明确边界，见下一节 —— 别把这句话读成「系统上发生的一切都在库里」。

### 它做不到什么（诚实的边界）

- **活得比扫描间隔还短的进程会整个漏掉**。默认 `--scan-ms 1000`，一个只活 300ms 的进程
  大概率既没有 `procStart` 也没有 `procExit`。想抓得更细就调小扫描间隔，代价是 CPU。
  （kqueue 只能补「退出」这一半，「出现」必须靠轮询。）
- **只看得见同 uid 的进程**。root 的、其他用户的进程读不到（实测 857 个 pid 里 303 个读不到），不会记录。
- **看不到「哪个窗口在前台」**，只知道哪个 App 在前台。同一个 App 的不同窗口不区分。
- **不判断「是否真的在用」**。空闲阈值只反映有没有键鼠输入 —— 你在看视频、读文档、
  开会时听别人讲，都算「活跃」。想要更准的口径只能下游自己建模。
- **不记录命令行，除非你显式要求**。`--argv` 打开后 `procStart.content` 才有内容；
  命令行里常带 token、密码、内部 URL，默认不碰。
- **锁屏界面 / 认证弹窗 / 屏保不算「前台 App」**。它们确实会占据前台，但记录它们会让
  「今天用了多久」里混进 `SecurityAgent` 这种条目。这是本项目**两处**语义判断之一
  （另一处是前台 App 去重，见「设计约束」）。

---

## 采集什么

表 `event(id, ts_ms, kind, pid, ppid, app, bundle, path, start_ms, duration_ms, cpu_ms, content, src)`。

| kind | 含义 | 有意义的字段 |
| --- | --- | --- |
| `procStart` | 进程出现 | `pid`, `ppid`, `start_ms`, `app`, `path`, `content`(argv JSON，仅 `--argv` 时有) |
| `procExit` | 进程消失 | `pid`, `start_ms`, `duration_ms`, `cpu_ms` |
| `foreground` | 前台 App 切换 | `app`, `bundle`, `pid` |
| `idleStart` | 用户空闲开始（超阈值无键鼠输入） | `ts_ms` |
| `idleEnd` | 用户回来 | `ts_ms` |
| `lock` / `unlock` | 锁屏 / 解锁 | `ts_ms` |
| `sleep` / `wake` | 系统睡眠 / 唤醒 | `ts_ms` |

`src` 记录这条事件是哪个来源产生的，排查「为什么有/没有这条」时先看它：
`scan`（进程表轮询）、`kqueue`（内核退出通知）、`workspace`（前台 App）、
`idle`（空闲计时）、`cgsession`（锁屏）、`power`（睡眠/唤醒）、
`reconcile`（重启对账补记的 `procExit`，`duration_ms` 为 NULL）、`selftest`（自检）。

### 两个「同一条事件只记一次」的保证

- **重启不重复记**。daemon 启动时会从库里读出「已记过 `procStart`、还没 `procExit`」的
  进程身份，本轮扫描跳过它们 —— 否则每次 launchd 拉起都会给所有常驻进程重记一遍。
  （见「从旧版本升级」一节。）
- **退出只报一次**。kqueue 和扫描两条路都可能发现同一个进程退出，去重键是进程身份
  `(pid, start_ms)` 而不是裸 pid。pid 复用是真实存在的：`kern.maxproc` 8000，
  一次 `make -j8` 就能绕一圈。

### 两个必须记住的约定

**1. 进程身份是 `(pid, start_ms)`，不是 `pid`。**

PID 会被系统复用。一个 PID 上先后跑过两个进程时，只按 `pid` join 会把它们算成一个。
`start_ms` 是内核记录的真实启动时刻，`(pid, start_ms)` 才是唯一身份。写 join 时务必带上它：

```sql
-- 对
... e.pid = s.pid AND e.start_ms = s.start_ms
-- 错（会把复用的 pid 混在一起）
... e.pid = s.pid
```

**2. `duration_ms` 是墙钟存活时长，不是使用时长。**

一个 App 开 8 小时不等于你用了 8 小时。要「真正在用」的时间，用前台口径（第 1 条查询）。

---

## 怎么用

### 编译 + 打包

```bash
./build.sh
```

产出 `.build/procd.app`：编译、组装 `.app`、签名。

> 用 `swiftc` 而不是 `swift build`：本机 `~/Library/Caches/org.swift.swiftpm` 不可写，
> 沙箱下 `/var/folders` 的 clang module cache 也会被拒。`build.sh` 已指定 workspace 内的 module cache。
>
> 仓库里的 `Package.swift` 只是给编辑器/IDE 看的元数据，**不参与构建** ——
> `build.sh` 直接调 `swiftc` 编译 `Sources/procd/*.swift`。别指望 `swift build` 能用（见上一段的原因）。
> 想跑全部检查用 `./check.sh`，它才是这个项目唯一的质量门。
>
> 源码按职责拆成 12 个文件（`main.swift` 只放入口和运行循环）：
> `Support` 时钟 / `Event` 事件模型 / `Config` 参数 / `Sinks` 三个 sink + 缓冲 /
> `ProcSys` 系统接口 / `ExitWatcher` kqueue / `ProcScanner` 扫描 /
> `Watchers` 前台空闲锁屏 / `InstanceLock` 单实例 / `DBRecovery` 重启对账 /
> `SelfTest` 自检 / `main` 运行循环。
>
> `build.sh --no-sign` 跳过证书签名（adhoc），CI 用；版本号在 `App/Info.plist` 与
> `Sources/procd/Config.swift` 各有一处，`build.sh` 会校验一致性，漂移时直接失败。
>
> 打包成 `.app` 是为了 LaunchServices 索引和系统设置里显示可读路径（而不是隐藏的 `.build` 目录）。
> 签名优先用固定的自签名证书 `procd-dev`（不是 adhoc）：将来若要用到需要 TCC 授权的接口，
> TCC 记的是「bundle id + 证书」这个指定要求，重编译不会让授权失效。
>
> 但 `codesign` 在拿不到证书私钥时（钥匙串被锁、沙箱限制）会**无限挂住** —— 实测 20 秒不返回。
> `build.sh` 因此带了 20 秒看门狗：超时就杀掉、清掉半成品 `_CodeSignature` 和 `*.cstemp`、
> 退回 adhoc 重签。本机就是这样跑的（`procd-dev` 导不进 keychain，最终用的是 `activityd-dev`，
> 拿不到私钥时退 adhoc）。procd 不需要任何 TCC 授权，所以签名身份对采集功能没有影响。

### 装成常驻服务（推荐）

```bash
./install.sh
```

把 app 拷到 `~/Applications/procd.app`，装成用户级 LaunchAgent，开机自启、崩溃自动重启。
**不需要 sudo，也不需要任何 TCC 授权** —— procd 用的全是无需授权的系统接口。

```bash
# 看状态
launchctl print gui/$(id -u)/local.procd | head -20

# 看日志
tail -f ~/Library/Logs/procd.log

# 重启 / 停止
launchctl kickstart -k gui/$(id -u)/local.procd
launchctl bootout gui/$(id -u)/local.procd

# 卸载
./uninstall.sh
```

可调参数（装之前设环境变量）：

```bash
PROCD_SCAN_MS=1000 PROCD_IDLE_SEC=60 ./install.sh
```

### 直接跑（调试用）

```bash
# 改完代码先跑这个 —— 编译 + 自检 + 查询食谱 + CLI 契约 + 保留策略 + 报告脚本 + 健康度 + 跨库关联，八道门
./check.sh

# 前台跑，日志打到终端
./.build/bin/procd --db /tmp/test.db --jsonl-dir /tmp

# 自检：验证系统接口、落库链路，以及 55 条断言，不产生副作用
./.build/bin/procd --db /tmp/t.db --jsonl-dir /tmp --selftest

# 看当前前台 App 和空闲状态（含 daemon 自己的健康度）
./.build/bin/procd --db /tmp/t.db --jsonl-dir /tmp --status

# Prometheus 文本格式，给采集器读
./.build/bin/procd --db /tmp/t.db --metrics
```

`--selftest` 里除了「接口能不能读」，还有一组**回归断言**，每一条都对应这两轮
评审修掉的一个真实 bug：时间戳单调性与墙钟追回、`duration_ms` 不受回拨污染、
MultiSink 部分失败不重复写、缓冲溢出丢最老且计数可见、系统外壳不算前台、
重启不重复记 `procStart`、健康度落库与陈旧识别。这些断言做过变异测试 ——
把对应实现改回旧写法，它们会变红。

> 断言数量本身也有守卫：`check.sh` 会在断言少于 50 条时报错，
> 防止有人「顺手删掉测试让门变绿」。

---

## 数据在哪

| | 路径 |
| --- | --- |
| SQLite | `~/.local/share/procd/procd.db` |
| JSONL | `~/.local/share/procd/events-YYYY-MM-DD.jsonl`（按天切分） |
| 日志 | `~/Library/Logs/procd.log` |
| 保留任务日志 | `~/Library/Logs/procd-retain.log` |
| 单实例锁 | `~/.local/share/procd/procd.db.lock` |

SQLite 用 WAL 模式，读的时候不会阻塞写入，可以随时开一个 `sqlite3` 查。

JSONL 用 `O_APPEND` 打开，每次 `write()` 由内核原子追加 —— 多进程同时写也不会交错出半行。

### 从旧版本升级：清理重复的 procStart

v1.0 每次重启都会重新枚举进程表，给「一直在跑、从没退出」的进程再记一条 `procStart`。
重启 7 次，同一个 `(pid, start_ms)` 就有 7 条 —— 「常驻进程」列表会重复出行。

v1.1 起 daemon 启动时会从库里恢复「已记过 `procStart`、还没 `procExit`」的身份并跳过，
新数据不会再重复。但**旧数据不会自动修好**（procd 只追加，不改写历史）。老库跑一次：

```bash
./migrate-dedupe.sh --dry-run   # 先看会删多少
./migrate-dedupe.sh             # 清理（自动 VACUUM INTO 备份）
```

它保留每个身份最早的那条 `procStart`（最接近「进程真的出现」），删掉后面重复的。
清理后 `tools/queries.sql` 第 2b 条的「procStart条数」列会全是 1。

---

## 参数

```
--db <path>               SQLite 路径（默认 ~/.local/share/procd/procd.db）
--jsonl-dir <dir>         JSONL 目录（默认 ~/.local/share/procd）
--scan-ms <ms>            进程表扫描间隔（默认 1000，最小 200）
--idle-sec <sec>          空闲判定阈值（默认 60，最小 5）
--argv                    记录进程命令行（默认**不记** —— 可能含密钥、token）
--no-argv                 不记 argv（默认行为，可显式写出）
--argv-max-bytes <n>      argv 最多记多少字节（默认 2048，配合 --argv 使用）
--no-foreground           不记前台切换
--no-idle                 不记空闲状态
--only-sqlite             只写 SQLite
--only-jsonl              只写 JSONL
--health-sec <n>          健康度采样间隔（默认 60，0 = 不采样）
--selftest                自检系统接口与落库链路
--status                  打印当前状态后退出（含 daemon 健康度）
--metrics                 打印 Prometheus 指标后退出
--version, -V             打印版本号后退出
--help                    帮助
```

---

### 附带脚本

| 脚本 | 干什么 |
| --- | --- |
| `check.sh` | 八道门：编译 / 自检 / 查询食谱 / CLI 契约 / 保留策略 / 报告脚本 / 健康度 / 跨库关联 |
| `tools/report.sh` | 一句话回答「今天用了多久哪些软件」 |
| `tools/correlate.sql` | 6 条跨库关联查询（和 activityd 的库 join） |
| `retain.sh` | 按天删过期数据（SQLite 行 + JSONL 文件），默认 90 天 |
| `migrate-dedupe.sh` | 老库的一次性清理，删掉重复的 `procStart` |
| `build.sh` / `install.sh` / `uninstall.sh` | 编译打包 / 安装 / 卸载 |
| `.github/workflows/ci.yml` | GitHub Actions：跑八道门 + 打包 + 版本校验 |
| `paths.sh` | 所有路径的唯一来源，被上面几个脚本 source |

## 开销

实测（本机 900+ 进程，中位数；括号内为 p90）：

| 操作 | 耗时 |
| --- | --- |
| 枚举全部 pid + 读每个的 bsdinfo + 路径 | 1.33 ms（2.03） |
| 读全部进程的累计 CPU（rusage） | 0.24 ms |
| kqueue 逐个注册 NOTE_EXIT（900+ pid） | 0.09 ms |

默认 1 秒扫一次，合计约 **0.03% 的单核占用**（实测 20 秒内 CPU 时间 5.68 ms），
常驻内存约 16 MB。

磁盘增长主要是 `procStart`/`procExit` 事件（占 98% 的行数）。**两个 sink 都要算** ——
早先这里只算了 SQLite，把增长说小了一半：

| | 实测 |
| --- | --- |
| SQLite | 468 字节/事件 |
| JSONL | 372 字节/事件 |
| **合计** | **840 字节/事件** |
| 事件速率 | 3008 事件/小时 |
| **增长** | **约 61 MB/天，一年 22 GB** |

没有自动保留策略，长期跑请自己定时归档（做法见文末「数据保留策略」）。
嫌大可以关掉一路：`--only-sqlite` 或 `--only-jsonl` 能把增长砍掉约一半。

觉得太重可以放宽：

```bash
PROCD_SCAN_MS=3000 ./install.sh   # 3 秒扫一次
```

代价是短命进程（活不到 3 秒的）可能被漏掉。CPU 快照也会变粗。

---

## 它是怎么做到的

全部用**不需要任何 TCC 授权**的系统接口：

| 要什么 | 用什么 |
| --- | --- |
| 有哪些进程 | `proc_listallpids` + `proc_pidinfo(PROC_PIDTBSDINFO)` |
| 进程启动时刻 | `proc_bsdinfo.pbi_start_tvsec/tvusec`（内核记录，不受采集开始时间影响） |
| 可执行文件路径 | `proc_pidpath` |
| 命令行参数 | `sysctl KERN_PROCARGS2` |
| 累计 CPU | `proc_pid_rusage(RUSAGE_INFO_V2)` → `ri_user_time + ri_system_time` |
| 进程什么时候死 | kqueue `EVFILT_PROC` + `NOTE_EXIT` |
| 用户空闲多久 | IOKit `IOHIDSystem` → `HIDIdleTime` |
| 是否锁屏 | `CGSessionCopyCurrentDictionary()` → `CGSSessionScreenIsLocked` |
| 前台 App | `NSWorkspace.didActivateApplicationNotification` |
| 睡眠/唤醒 | `NSWorkspace.willSleepNotification` / `didWakeNotification` |

### 八个踩过的坑（都已在代码里处理）

**1. kqueue 不能批量注册 NOTE_EXIT。**

一次传多个 change 时，只要有一个 pid 已经死了，整个 `kevent()` 调用就返回 `ENOENT`，
**一个都注册不上**。必须逐个注册（800 个只要 0.7ms，不心疼）。

**2. 进程彻底消失后读不到 `cpu_ms`。**

`proc_pid_rusage` 在进程变成僵尸时还能读，被完全回收后就失败了。所以扫描每轮都给所有
活进程拍一次 CPU 快照，退出事件用「最后一次观测值」补上。否则 `cpu_ms` 永远是 null。

**3. 采集开始时，早就跑着的进程 `start_ms` 在很久以前。**

第一次启动 procd 时，那些已经跑了 8 天的常驻进程（WindowServer、各种 Helper）会一次性
全部记成 `procStart`，`start_ms` 在 8 天前。**如果你把它们「算到此刻」，光这些常驻进程
就能报出几万小时**（实测 467 条合计 44147 小时），把统计彻底淹没。

所以算「使用时长」时要么只用前台口径，要么只统计「采集期内完整走完生命周期」的进程。
`tools/queries.sql` 里两条路都给了。

**4. 「kqueue 没报过」不能用「不在监听表里」来判断。**

扫描发现进程消失后要去重：如果 kqueue 已经报过退出，扫描就不该再报一次。最初的写法是
「监听表里没有这个 pid = kqueue 已经报过了」，这是错的 —— 注册 `NOTE_EXIT` 本身可能
一开始就失败（进程在注册前就死了），这种 pid **从来没进过**监听表。按上面的写法，它的
`procExit` 会被静默丢弃，库里就留下一个永远没有退出的 `procStart`。

正确做法是单独维护一个 `reported` 集合，只记「kqueue 确实上报过」的 pid。实测 250 个瞬时
进程：修复前有 90 条 `procStart` 永久缺 `procExit`，修复后 0 条。

> **但「未配对」还有一个来源**：procd 自己被 kill 的那段时间，它看不见别的进程退出。
v1.2 起 daemon 启动时会做一次**对账** —— 逐个核对「库里未配对的身份」，还活着的跳过，
已经死掉的补一条 `procExit`（`src='reconcile'`，`duration_ms` **留 NULL**，因为确切的
退出时刻真的不知道，编一个数字比留空更坏）。实测一次重启补了 180 条。
>
> **对账本身也有一个竞态窗口**：启动对账时还活着、但第一轮扫描之前就死掉的身份，
> 它们从没进过 `known` 表，所以扫描的 `vanished` 里也不会有 —— 光靠启动时对账一次
> 会让它们的 `procStart` 永久未配对。实测踩到过 3 个 `mdworker_shared`。
> 修法是在每轮扫描末尾对 `alreadyRecorded` 再做一次身份回查（用 `ProcSys.startMs`
> 确认，**不能**用「不在本轮 `liveByPid` 里」判死 —— 那会把读不到 pidinfo 的其他
> uid 进程误判成死，还会伪造 `procExit`）。
>
> 唯一残留的未配对身份是 **procd 自己**：它没法记录自己的退出，下次启动时对账会补上。
> 所以「未配对 = 0」永远做不到，正确的不变式是「**未配对里没有一个已经死了的进程（除了 procd 自己）**」。
> 实测 549 个未配对，用 `proc_pidinfo` 逐个核对：已死 0 个。

> 附带的经验：判断进程「还在不在」不能用 `ps`（沙箱里会 `Operation not permitted`），
> 要用 `proc_listallpids` + `proc_pidinfo`。另外 `pbi_status` 的常量容易记错：
> `SIDL=1, SRUN=2, SSLEEP=3, SSTOP=4, SZOMB=5`，`2` 是**在跑**不是僵尸。

**5. 去重和配对必须用「进程身份」，不能用 pid。**

pid 会被系统复用（`kern.maxproc` 是 8000，一次 `make -j8` 就能把计数器绕一圈）。上面第 4 条
修好后仍然有一个漏洞：`kqueue` 的事件里只有 pid、没有启动时刻。旧进程退出时事件还排在队列里
没读走，pid 已经分配给新进程了 —— 这条退出事件会被错误地记到**新进程**头上（新进程其实还活着），
而新进程真正的退出则永远不会被上报。

所以 `ExitWatcher` 的表键是 `(pid, start_ms)`；收到 kqueue 事件后还要回查一次进程表，
确认「这个 pid 现在还是不是当初注册的那个进程」，是的话就忽略这条事件、交给扫描的 diff 逻辑处理。

**6. 拿不到写锁时，整批事件会被静默丢掉。**

`BEGIN` 之后每一行 `step` 失败只打了日志，`COMMIT` 照样成功 —— 结果一行都没进去，而
`EventBuffer` 已经把批从 `pending` 里删掉了，这些事件就永久消失。库看着「在跑」，其实在悄悄丢数据。

三处一起改：① `sqlite3_busy_timeout(db, 5000)` 等锁而不是立刻失败（activityd 那边实测遇到过
4 次真实的 `database is locked`）；② `BEGIN`/`COMMIT` 的返回值都要检查；③ 写入失败时
`Sink.write` 返回 false，`EventBuffer.flush` 把整批**放回缓冲队首**下一轮重试。
另外 `step` 失败后必须 `sqlite3_reset`，否则语句停在「未完成」状态，后面的 `COMMIT` 会报
`cannot commit transaction - SQL statements in progress`，明明只坏一行却把整批回滚。

**7. 同一个「读路径」的坑：按裸 pid 取 CPU 会串到新进程头上。**

上面第 5 条在**写路径**防住了 pid 复用，但读路径漏了：`emitExit` 收到 kqueue 事件后
仍然用裸 `pid` 去 `proc_pid_rusage`。此时 pid 可能已经被新进程占用，读到的是**新进程**的
CPU 时间，却记在旧进程的 `procExit` 上 —— 「cpu_ms 和 duration_ms 对比看空转」这个用法直接失真。

修法：先回查 `start_ms` 确认还是同一个身份才现读，否则用上一轮扫描的快照。

**8. 时钟被往回拨时，`+1ms` 的保护会让时间戳永久落后。**

NTP 校时可能把墙钟往回拨。原写法是「倒退就 `lastTsMs += 1`」—— 问题是这样永远追不回来：
墙钟倒退 60 秒，时间戳就比真实时间永久慢 60 秒，而且每个事件只前进 1ms，一天的事件量
根本补不回这 60 秒。后果是 `duration_ms = exit - start` 虚增、按日期分组漂移。

改成记一个补偿量 `tsSkew`：倒退时算出需要补多少，之后每个事件都加上它。
这样「墙钟前进多少，时间戳就前进多少」，duration 不会被虚增，单调性也不破。

### 设计约束（继承自 activityd）

- **采集回调里绝不碰 IO**。事件先进内存 buffer，由专用串行队列每秒批量落库。
  否则 kqueue 事件处理会拖慢整个进程表扫描。
- **几乎不做语义判断**。不合并、不归类、不推断「你在干什么」。
  例外只有两处，都写在明处：①前台 App 去重（同一个 App 连续激活只记一次，
  否则每次点击都是一条）；②过滤锁屏界面/认证弹窗/屏保（见上一节）。
- **单实例**。`flock` 锁 `<db>.lock`，锁冲突时退出码 0（不是失败，是「别人已经在干了」），
  避免 launchd 每 10 秒空转重启。
- **失败要么重试要么可见，绝不静默丢数据**。写库失败放回缓冲重试；缓冲溢出、时间倒退
  都写日志。静默丢事件是最坏的失败模式 —— 库看着正常，数据却有洞。
- **schema 不对时退出码 0**。plist 里 `KeepAlive.SuccessfulExit=false` 只对非零退出重启，
  库结构这类「重启一万次也不会好」的问题用非零退出会让 launchd 每 10 秒空转一次。

---

## 数据保留策略

procd 只追加、不改写历史，库会一直长。实测约 **61 MB/天**（SQLite 468 B/事件 +
JSONL 372 B/事件），一年约 22 GB。

`install.sh` 默认会装一个**每天 03:30 自动清理**的 launchd 任务（`local.procd.retain`），
保留最近 **90 天**：

```bash
# 看保留任务状态
launchctl print "gui/$(id -u)/local.procd.retain"

# 看它上次跑了什么
tail -20 ~/Library/Logs/procd-retain.log

# 立刻手动跑一次
launchctl kickstart "gui/$(id -u)/local.procd.retain"
```

想改保留天数，重装时给环境变量：

```bash
PROCD_RETAIN_DAYS=30 ./install.sh    # 只留 30 天
PROCD_RETAIN_DAYS=0  ./install.sh    # 不装保留任务，自己管
```

也可以直接跑脚本（它不依赖 daemon，随时可用）：

```bash
./retain.sh                  # 保留 90 天
./retain.sh --days 30        # 保留 30 天
./retain.sh --dry-run        # 只看会删多少，不动数据
./retain.sh --no-vacuum      # 删行但不重写库文件（省 IO，文件不会缩）
```

它会同时处理两处数据：删掉 SQLite 里过期的行（然后 `VACUUM` 把空间还给系统），
删掉文件名日期过期的 `events-YYYY-MM-DD.jsonl`。

> **它会拒绝非 procd 的库。** 判断依据是 `event` 表有没有 `pid` / `start_ms` /
> `duration_ms` 三列 —— 光看 `kind` 是不够的，activityd 的库也有那一列，
> 只看它会误删别人的数据。

---

## 和 activityd 的关系

两个独立项目，并列放置，互不影响：

| | activityd | procd |
| --- | --- | --- |
| 采什么 | 键盘、剪贴板 | 进程生死、前台、空闲、锁屏、睡眠 |
| 数据库 | `~/.local/share/activityd/activity.db` | `~/.local/share/procd/procd.db` |
| LaunchAgent | `local.activityd` | `local.procd` |
| 需要 TCC 授权 | 是（输入监控） | **否** |
| 回答的问题 | 我打了多少字、复制了什么 | 跑了哪些进程、用了哪些软件多久 |

两个都装、都跑，数据各自独立。想合起来分析就自己 join 两个库（注意两边的 `event` 表结构不同，
不要混用同一个库 —— procd 会检测到并拒绝启动）。

### 跨库关联查询

`tools/correlate.sql` 里有 6 条现成的跨库查询，直接跑：

```bash
sqlite3 -header -column :memory: < tools/correlate.sql
```

| # | 回答什么 |
| --- | --- |
| 1 | 每个 App 里实际打了多少字（以「谁在前台」为准，不以按键自报为准） |
| 2 | 前台切换之后多久才开始打字（换 App 的启动摩擦） |
| 3 | 前台是 A 但按键来自 B —— 找出「后台在吃按键」的异常 |
| 4 | 两库一致率体检（一条 SQL 判断两个采集器还在不在同一页上） |
| 5 | 复制之后多久粘贴，跨 App 的那种 |
| 6 | 系统睡眠期间到底有没有漏采（用 procd 的 sleep/wake 当权威时间线） |

**为什么必须用 `:memory:` 当主库**：两个库都有 `event` 表，同名表在 ATTACH 后会以主库优先，
直接打开 `procd.db` 当主库再 ATTACH `activity.db`，写 `event` 会静默读到 procd 自己的。

**关联键用 `bundle` 不用 `app`**：`app` 是显示名，会随系统语言和版本变化；`bundle` 是反向域名，
稳定且唯一。实测当前两库的 `app` 与 `bundle` 恰好一对一，但那是巧合。

**为什么必须容忍 3 秒容差**：procd 1 秒扫一次，activityd 的 tap 是事件驱动的。前台切换发生在
两次扫描之间时，会出现「按键说在 A、前台说在 B」。实测最近 24 小时的 15,160 次按键：
15,152 次完全一致（99.95%），3 次是 3 秒内的采样偏差，5 次落在 daemon 重启窗口
（activityd 16:55:07 就绪、procd 16:55:25 才写出第一行 health，中间那几秒 procd 还没建立
前台状态）。**差值 ≤ 3 秒的不一致是采样偏差，不是数据错误。**

这条经验写进了第 3 条查询的判定列：它会自动把「采样偏差」和「daemon 重启窗口」标出来，
只剩真正值得查的行。

---

## 许可

自用工具，随便改。
