-- ============================================================================
-- procd 查询食谱
--
-- procd 只采集「原料事件」，不做任何聚合。这份文件提供把原料算成
-- 「每个软件用了多久」的 SQL，口径由你自己选。
--
-- 用法：
--   sqlite3 -header -column ~/.local/share/procd/procd.db < tools/queries.sql
--   sqlite3 -header -column ~/.local/share/procd/procd.db ".read tools/queries.sql"
--
-- 只想跑某一条：把它从下面复制出来单独执行。
--
-- ---------------------------------------------------------------------------
-- 事件表
-- ---------------------------------------------------------------------------
--   event(id, ts_ms, kind, pid, ppid, app, bundle, path,
--         start_ms, duration_ms, cpu_ms, content, src)
--
--   kind          含义                              有意义的字段
--   ------------  --------------------------------  --------------------------
--   procStart     进程出现                          pid,ppid,start_ms,app,path,content(argv JSON)
--   procExit      进程消失                          pid,start_ms,duration_ms,cpu_ms
--   foreground    前台 App 切换                     app,bundle,pid
--   idleStart     用户空闲开始（超阈值无输入）        ts_ms
--   idleEnd       用户回来                          ts_ms
--   lock/unlock   锁屏 / 解锁                       ts_ms
--   sleep/wake    系统睡眠 / 唤醒                    ts_ms
--
-- 两个关键约定，写查询时务必记住：
--
--   1. 进程身份 = (pid, start_ms)，不是 pid。pid 会被复用，
--      只按 pid join 会把先后两个进程算成一个。
--
--   2. 所有时间戳 ts_ms 是 Unix 毫秒（UTC）。
--      显示成本地时间用 datetime(ts_ms/1000,'unixepoch','localtime')。
--
--   procExit.duration_ms = 进程存活时长（毫秒），已经在采集端算好了。
--   procExit.cpu_ms      = 进程累计 CPU（user+system）毫秒，不是墙钟时间。
--                          一个进程活 1 小时、cpu_ms 只有 3000，说明它基本在等 IO。
-- ============================================================================


-- ============================================================================
-- 0. 健康检查：数据是不是在正常进来
-- ============================================================================
SELECT
  kind,
  count(*)                                              AS 条数,
  datetime(min(ts_ms)/1000,'unixepoch','localtime')      AS 最早,
  datetime(max(ts_ms)/1000,'unixepoch','localtime')      AS 最近
FROM event
GROUP BY kind
ORDER BY 条数 DESC;


-- ============================================================================
-- 1. 【主口径】每天每个 App 的前台使用时长
--
--    口径：把相邻两次 foreground 之间的这段时间，算给前一个 App。
--    然后扣掉中间发生的「用户不在」区间（空闲 / 锁屏 / 睡眠）。
--
--    这是最接近「我用了多久这个软件」的算法。
--
--    ⚠ 为什么 away 要合并而不能直接相加：
--      同一时刻可能有多个「不在」原因同时成立 —— 锁屏会顺带触发空闲
--      （超过阈值没输入），睡眠期间也往往同时是空闲。如果按 idle / lock / sleep
--      三类分别求和再扣，重叠的部分会被扣两次，「用了多久」就被少算。
--      实测：锁屏 10 分钟、期间第 60 秒触发空闲，真答案该扣 10 分钟，
--      直接相加会扣 18 分钟，把 20 分钟的前台时长算成 12 分钟。
--      所以下面先用「区间合并」把三类 away 合成互不相交的并集。
-- ============================================================================
WITH
-- 采集窗口。open-ended 的 away 区间统一收敛到 t1，而不是用 INT64 上限 ——
-- 同一个文件里两套哨兵是维护陷阱（第 1 条曾用 INT64 上限、第 4 条用 t1），
-- 改一处忘另一处就会让两个查询对同一个库给出不同答案。
span AS (
  SELECT (SELECT MIN(ts_ms) FROM event) AS t0,
         (SELECT MAX(ts_ms) FROM event) AS t1
),
-- 相邻前台事件之间的区间
fg AS (
  SELECT
    ts_ms,
    app,
    bundle,
    lead(ts_ms) OVER (ORDER BY ts_ms) AS next_ts
  FROM event
  WHERE kind = 'foreground' AND app IS NOT NULL
    -- 排除系统外壳（锁屏界面 / 认证弹窗 / 屏保 / 注销确认）。
    -- v1.1 起 daemon 不再记它们，但老数据里还有（修复前实测 SecurityAgent
    -- 被记了 0.3~0.5 分钟、coreautha 1.2 秒）。采集只追加不改写，所以查询侧也得兜住。
    --
    -- 这份名单必须和 main.swift 的 ForegroundWatcher.systemShells 保持一致。
    -- 曾经少列了 LocalAuthentication.UIAgent / UserNotificationCenter / logout，
    -- 于是查询结果里真的出现了「UserNotificationCenter 0.1 分钟」这种行 ——
    -- 用户点了个注销确认框，就被算成用了一个 App。
    AND COALESCE(bundle, '') NOT IN (
      'com.apple.loginwindow', 'com.apple.SecurityAgent',
      'com.apple.ScreenSaver.Engine', 'com.apple.ScreenSaver.Engine.legacyScreenSaver',
      'com.apple.screensaver', 'com.apple.CoreAuthUI',
      'com.apple.LocalAuthentication.UIAgent', 'com.apple.UserNotificationCenter',
      'com.apple.logout')
),
-- 三类「用户不在」的原始区间。还没配到结束事件时收敛到 t1 ——
-- 留 NULL 会让下面的区间合并处处特判，而 t1 是天然的「此刻」。
away_raw AS (
  SELECT s.ts_ms AS s,
         COALESCE((SELECT MIN(e.ts_ms) FROM event e
                    WHERE e.kind = 'idleEnd' AND e.ts_ms > s.ts_ms),
                  (SELECT t1 FROM span)) AS e
  FROM event s WHERE s.kind = 'idleStart'
  UNION ALL
  SELECT s.ts_ms,
         COALESCE((SELECT MIN(e.ts_ms) FROM event e
                    WHERE e.kind = 'unlock' AND e.ts_ms > s.ts_ms),
                  (SELECT t1 FROM span))
  FROM event s WHERE s.kind = 'lock'
  UNION ALL
  SELECT s.ts_ms,
         COALESCE((SELECT MIN(e.ts_ms) FROM event e
                    WHERE e.kind = 'wake' AND e.ts_ms > s.ts_ms),
                  (SELECT t1 FROM span))
  FROM event s WHERE s.kind = 'sleep'
),
-- 区间合并（gaps and islands）：按起点排序，凡是起点 <= 之前所有区间的最大终点，
-- 就并进同一组；否则另起一组。最后每组取 [MIN(s), MAX(e)] 就是并集。
ordered AS (
  SELECT s, e,
         MAX(e) OVER (ORDER BY s, e ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS prev_max_e
  FROM away_raw
),
grouped AS (
  SELECT s, e,
         SUM(CASE WHEN prev_max_e IS NULL OR s > prev_max_e THEN 1 ELSE 0 END)
           OVER (ORDER BY s, e ROWS UNBOUNDED PRECEDING) AS grp
  FROM ordered
),
away AS (
  SELECT MIN(s) AS s, MAX(e) AS e FROM grouped GROUP BY grp
),
-- 每个前台区间与合并后 away 区间的重叠长度（毫秒）。
-- 合并后各区间互不相交，所以这里的 SUM 不会重复计算。
overlap AS (
  SELECT f.ts_ms, f.app, f.bundle, f.next_ts,
         COALESCE(SUM(MAX(0, MIN(f.next_ts, a.e) - MAX(f.ts_ms, a.s))), 0) AS away_ms
  FROM fg f
  LEFT JOIN away a
         ON a.s < f.next_ts AND a.e > f.ts_ms
  GROUP BY f.ts_ms, f.app, f.bundle, f.next_ts
)
SELECT
  date(f.ts_ms/1000, 'unixepoch', 'localtime')            AS 日期,
  f.app                                                    AS App,
  round(SUM(f.next_ts - f.ts_ms - f.away_ms) / 1000.0 / 60, 1) AS 前台分钟
FROM overlap f
WHERE f.next_ts IS NOT NULL
GROUP BY 日期, App
HAVING 前台分钟 > 0
ORDER BY 日期 DESC, 前台分钟 DESC;


-- ============================================================================
-- 2. 进程存活时长（只算「采集期内退出」的进程）
--
--    口径：进程从启动到退出活了多久。
--
--    ⚠ 这里有个必须知道的坑：
--      procd 记录的是内核给的进程真实启动时刻（pbi_start_tvsec），
--      所以第一次启动 procd 时，那些已经跑了 8 天的常驻进程
--      （WindowServer、Trancy、各种 *Helper）会一次性全部记成 procStart，
--      它们的 start_ms 在 8 天前。如果把它们「算到此刻」，
--      光这些常驻进程就能报出几万小时，把统计彻底淹没（实测 555 个进程
--      合计 50349 小时）。
--
--      所以这个查询只统计「采集期内启动、且采集期内退出」的进程 ——
--      它们走完了完整生命周期，duration_ms 是可信的。
--      常驻进程的「一直活着」这件事本身也是有用的信息，见第 2b 条。
--
--      注意条件里那句 s.start_ms >= w.t0 不能省。只写「有 procExit」是不够的：
--      采集开始前就在跑、采集期内退出的进程同样有 procExit，但它的 duration_ms
--      包含采集之前的时间（实测 55 个这种进程就贡献了 34839 分钟，全砸在
--      Notion Helper 一个名字上，足以让排行完全失真）。
--
--    还要注意：墙钟存活时长 ≠ 使用时长。一个 App 开 8 小时不等于用了 8 小时。
--    要「真正在用」的时间，用第 1 条。
-- ============================================================================
WITH win AS (SELECT MIN(ts_ms) AS t0 FROM event)
SELECT
  date(e.ts_ms/1000, 'unixepoch', 'localtime')             AS 日期,
  e.app                                                    AS App,
  count(*)                                                 AS 退出进程数,
  round(SUM(e.duration_ms) / 1000.0 / 60, 1)               AS 存活分钟,
  round(AVG(e.duration_ms) / 1000.0, 1)                    AS 平均存活秒
FROM event e, win w
WHERE e.kind = 'procExit'
  AND e.duration_ms IS NOT NULL
  AND e.duration_ms > 0
  AND e.app IS NOT NULL
  AND e.start_ms >= w.t0        -- 排除「采集前就在跑」的，否则时长会被严重高估
GROUP BY 日期, App
ORDER BY 日期 DESC, 存活分钟 DESC;


-- ============================================================================
-- 2b. 常驻进程：采集开始时就已经在跑的、至今没退出的
--
--    这些进程的 start_ms 远早于 procd 开始采集的时刻。
--    它们代表的不是「用了多久」，而是「一直开着的后台服务」。
--    按已存活时长排序，用来识别真正的常驻服务。
--
--    ⚠ 为什么要 GROUP BY (pid, start_ms)：
--      procd 每次重启（launchd 拉起、升级、崩溃恢复）都会重新枚举一遍进程表。
--      对于「一直在跑、从没退出」的进程，如果重启后又记一条 procStart，
--      同一个身份就会在库里出现 N 次（重启 7 次就有 7 条），这个列表也会重复出行。
--
--      v1.1 起 daemon 启动时会从库里恢复「已记过 procStart、还没 procExit」的
--      身份并跳过，新数据不会再重复。但老库里已有的重复仍然存在，
--      所以这里用 GROUP BY 兜住 —— 查询不该假设数据一定是干净的。
--
--    ⚠ 对账补记的 procExit 的 duration_ms 是 NULL：
--      procd 自己被 kill 的那段时间看不见别的进程退出。v1.2 起启动时会逐个核对
--      「库里未配对的身份」——还活着的跳过，已死掉的补一条 procExit
--      （src='reconcile'，duration_ms 留 NULL，因为确切时刻真的不知道）。
--      这些身份会从本列表消失（有 procExit 了），但不会进入第 2 条的存活时长统计
--      （duration_ms 为 NULL，SUM 时自动忽略）。
-- ============================================================================
WITH win AS (SELECT MIN(ts_ms) AS t0, MAX(ts_ms) AS t1 FROM event)
SELECT
  MAX(s.app)                                               AS App,
  s.pid,
  datetime(s.start_ms/1000,'unixepoch','localtime')        AS 启动时刻,
  round((MAX(w.t1) - s.start_ms) / 1000.0 / 3600, 1)       AS 已存活小时,
  MAX(CASE WHEN s.start_ms < w.t0 THEN '采集前就在跑' ELSE '采集期内启动' END) AS 来源,
  count(*)                                                 AS procStart条数
FROM event s, win w
WHERE s.kind = 'procStart'
  AND s.app IS NOT NULL
  AND NOT EXISTS (
    SELECT 1 FROM event e
     WHERE e.kind = 'procExit' AND e.pid = s.pid AND e.start_ms = s.start_ms
  )
GROUP BY s.pid, s.start_ms
ORDER BY 已存活小时 DESC
LIMIT 40;


-- ============================================================================
-- 3. CPU 时间排行：谁真的在算，谁只是在挂着
--
--    cpu_ms 是累计 CPU 时间。对比第 2 条的存活时长，
--    能一眼看出「常驻但空闲」的进程。
--
--    同样要排除「采集前就在跑」的进程（start_ms < 采集起点）：
--    它们的 cpu_ms 和 duration_ms 都含采集之前的部分，混进来会让
--    「CPU占用百分比」算成负数或离谱的值。
-- ============================================================================
WITH win AS (SELECT MIN(ts_ms) AS t0 FROM event)
SELECT
  e.app                                           AS App,
  count(*)                                        AS 退出次数,
  round(SUM(e.cpu_ms) / 1000.0, 1)                AS CPU秒,
  round(SUM(e.duration_ms) / 1000.0, 1)           AS 存活秒,
  round(100.0 * SUM(e.cpu_ms) / NULLIF(SUM(e.duration_ms), 0), 2) AS CPU占用百分比
FROM event e, win w
WHERE e.kind = 'procExit' AND e.cpu_ms IS NOT NULL AND e.app IS NOT NULL
  AND e.start_ms >= w.t0
GROUP BY e.app
HAVING SUM(e.duration_ms) > 5000
ORDER BY CPU秒 DESC
LIMIT 30;


-- ============================================================================
-- 4. 用户到底在不在：每天活跃 / 空闲 / 锁屏 时长
--
--    这是第 1 条扣减逻辑的依据，也可以单独看「今天到底坐了多久」。
--
--    ⚠ 空闲 / 锁屏 / 睡眠 三列是**各自**的时长，不能相加当「总不在时长」——
--      锁屏期间往往也处于空闲，睡眠时也常常在空闲里，直接相加会重复计算。
--      最后一列「不在合计」是三类去重合并后的真实总时长，要算活跃时长用它。
-- ============================================================================
WITH span AS (
  SELECT (SELECT MIN(ts_ms) FROM event) AS t0,
         (SELECT MAX(ts_ms) FROM event) AS t1
),
idle AS (
  SELECT s.ts_ms AS s,
         COALESCE((SELECT MIN(e.ts_ms) FROM event e
                    WHERE e.kind='idleEnd' AND e.ts_ms > s.ts_ms),
                  (SELECT t1 FROM span)) AS e
  FROM event s WHERE s.kind = 'idleStart'
),
locked AS (
  SELECT s.ts_ms AS s,
         COALESCE((SELECT MIN(e.ts_ms) FROM event e
                    WHERE e.kind='unlock' AND e.ts_ms > s.ts_ms),
                  (SELECT t1 FROM span)) AS e
  FROM event s WHERE s.kind = 'lock'
),
asleep AS (
  SELECT s.ts_ms AS s,
         COALESCE((SELECT MIN(e.ts_ms) FROM event e
                    WHERE e.kind='wake' AND e.ts_ms > s.ts_ms),
                  (SELECT t1 FROM span)) AS e
  FROM event s WHERE s.kind = 'sleep'
),
-- 三类合并去重，得到真正的「不在」总时长
all_away AS (
  SELECT s, e FROM idle
  UNION ALL SELECT s, e FROM locked
  UNION ALL SELECT s, e FROM asleep
),
ordered AS (
  SELECT s, e,
         MAX(e) OVER (ORDER BY s, e ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS prev_max_e
  FROM all_away
),
grouped AS (
  SELECT s, e,
         SUM(CASE WHEN prev_max_e IS NULL OR s > prev_max_e THEN 1 ELSE 0 END)
           OVER (ORDER BY s, e ROWS UNBOUNDED PRECEDING) AS grp
  FROM ordered
),
away_union AS (
  SELECT MIN(s) AS s, MAX(e) AS e FROM grouped GROUP BY grp
)
SELECT
  round((SELECT t1 - t0 FROM span) / 1000.0 / 3600, 2)                    AS 采集总小时,
  round(COALESCE((SELECT SUM(e-s) FROM idle), 0) / 1000.0 / 3600, 2)      AS 空闲小时,
  round(COALESCE((SELECT SUM(e-s) FROM locked), 0) / 1000.0 / 3600, 2)    AS 锁屏小时,
  round(COALESCE((SELECT SUM(e-s) FROM asleep), 0) / 1000.0 / 3600, 2)    AS 睡眠小时,
  round(COALESCE((SELECT SUM(e-s) FROM away_union), 0) / 1000.0 / 3600, 2) AS 不在合计,
  round((SELECT t1 - t0 FROM span) / 1000.0 / 3600
        - COALESCE((SELECT SUM(e-s) FROM away_union), 0) / 1000.0 / 3600, 2) AS 活跃小时;


-- ============================================================================
-- 5. 今天的完整时间线（人肉核对用）
-- ============================================================================
SELECT
  datetime(ts_ms/1000,'unixepoch','localtime')  AS 时刻,
  kind,
  COALESCE(app, '')                             AS App,
  CASE kind
    WHEN 'procExit'   THEN '存活 ' || round(duration_ms/1000.0,1) || 's'
    WHEN 'procStart'  THEN substr(COALESCE(content,''), 1, 60)
    ELSE ''
  END                                           AS 详情
FROM event
WHERE date(ts_ms/1000,'unixepoch','localtime') = date('now','localtime')
  AND kind IN ('foreground','idleStart','idleEnd','lock','unlock','sleep','wake')
ORDER BY ts_ms DESC
LIMIT 100;


-- ============================================================================
-- 6. 找出「启动即退出」的短命进程（通常说明有东西在反复重试）
-- ============================================================================
SELECT
  app,
  count(*)                             AS 次数,
  round(AVG(duration_ms)/1000.0, 2)    AS 平均存活秒,
  datetime(MAX(ts_ms)/1000,'unixepoch','localtime') AS 最近一次
FROM event
WHERE kind = 'procExit' AND duration_ms < 2000 AND app IS NOT NULL
GROUP BY app
HAVING count(*) >= 3
ORDER BY 次数 DESC
LIMIT 20;


-- ============================================================================
-- 7. 某个 App 的完整生命周期明细（把 'Firefox' 换成你要查的）
-- ============================================================================
SELECT
  pid,
  datetime(start_ms/1000,'unixepoch','localtime')        AS 启动时刻,
  datetime(ts_ms/1000,'unixepoch','localtime')           AS 退出时刻,
  round(duration_ms/1000.0, 1)                           AS 存活秒,
  round(cpu_ms/1000.0, 2)                                AS CPU秒,
  path
FROM event
WHERE kind = 'procExit' AND app LIKE '%Firefox%'
ORDER BY ts_ms DESC
LIMIT 20;


-- ============================================================================
-- 8. 每天采集了多少数据（判断 daemon 有没有掉线）
--
--    如果某天的事件数明显偏少，说明 procd 那天没在跑。
-- ============================================================================
SELECT
  date(ts_ms/1000,'unixepoch','localtime') AS 日期,
  count(*)                                 AS 事件数,
  count(DISTINCT CASE WHEN kind='procStart' THEN pid || '/' || start_ms END) AS 见过多少进程,
  datetime(min(ts_ms)/1000,'unixepoch','localtime') AS 当天首条,
  datetime(max(ts_ms)/1000,'unixepoch','localtime') AS 当天末条
FROM event
GROUP BY 日期
ORDER BY 日期 DESC;


-- ============================================================================
-- 9. daemon 自己的健康度（health 表）
--
--    这张表和 event 同库，但回答的是另一个问题：**采集器本身有没有在正常干活**。
--    event 表告诉你「发生了什么」，health 表告诉你「这些数据可不可信」。
--
--    为什么需要它：dropped_total / sink_backlog 以前只活在 daemon 内存里，
--    `--status` 是另一个进程，永远看不到。现在每 60 秒落一行。
-- ============================================================================
SELECT
  datetime(ts_ms/1000,'unixepoch','localtime')       AS 采样时刻,
  round(uptime_ms/1000.0/3600, 2)                    AS 已运行小时,
  events_written                                     AS 累计写出,
  sink_backlog                                       AS 积压,
  dropped_total                                      AS 累计丢弃,
  round(scan_gap_max_ms/1000.0, 1)                    AS 扫描空档最大秒,
  scan_ticks                                         AS 扫描轮次
FROM health
ORDER BY ts_ms DESC
LIMIT 20;


-- ============================================================================
-- 10. 有没有丢过数据（一条 SQL 回答，不需要 grep 日志）
--
--     这是 health 表存在的**首要理由**。dropped_total 非 0 = 真的丢过。
--     以前这个答案只能靠 `grep '⚠' ~/Library/Logs/procd.log` 人工翻。
-- ============================================================================
SELECT
  CASE WHEN COUNT(*) = 0 THEN '没有健康记录（daemon 未启动过，或版本早于 health 表）'
       WHEN MAX(dropped_total) = 0 THEN '✓ 至今没丢过数据'
       ELSE '⚠ 丢过数据：累计 ' || MAX(dropped_total) || ' 条'
  END                                                AS 结论,
  COUNT(*)                                           AS 采样行数,
  MAX(dropped_total)                                 AS 历史最大丢弃,
  MAX(sink_backlog)                                  AS 历史最大积压,
  datetime(MAX(ts_ms)/1000,'unixepoch','localtime')  AS 最近采样
FROM health;


-- ============================================================================
-- 11. 采集停过吗（daemon 掉线的时间段）
--
--     两行之间的间隔远大于采样间隔，说明那段时间 daemon 没在跑。
--     注意：系统睡眠也会造成间隔 —— 但 procd 的 sleep/wake 事件能区分这两者，
--     所以下一条查询把两者对齐看。
-- ============================================================================
WITH h AS (
  SELECT ts_ms,
         LAG(ts_ms) OVER (ORDER BY ts_ms) AS prev_ms
  FROM health
)
SELECT
  datetime(prev_ms/1000,'unixepoch','localtime')  AS 断点前,
  datetime(ts_ms/1000,'unixepoch','localtime')    AS 断点后,
  round((ts_ms - prev_ms)/1000.0/60, 1)           AS 间隔分钟,
  (SELECT COUNT(*) FROM event e
    WHERE e.kind = 'sleep' AND e.ts_ms BETWEEN h.prev_ms AND h.ts_ms) > 0 AS 中间有睡眠
FROM h
WHERE prev_ms IS NOT NULL AND ts_ms - prev_ms > 180000
ORDER BY ts_ms DESC
LIMIT 20;


-- ============================================================================
-- 12. 扫描空档 vs 系统睡眠（验证「空档是不是睡眠导致的」）
--
--     这是这个项目最容易被误判的一个现象：macOS 在睡眠期间会合并定时器，
--     实测出现 265 个 15–17 分钟的空档，**全部**落在 sleep→wake 窗口内、
--     醒着时一个都没有。不知道这件事就会把睡眠当成采集故障。
-- ============================================================================
--    注意这里用 EXISTS 而不是 JOIN：一次睡眠里可能有多个 sleep 事件匹配
--    同一个空档，JOIN 会把行数乘起来，COUNT(*) 就不再是「空档总数」了。
SELECT
  COUNT(*) AS 空档总数,
  SUM(CASE WHEN EXISTS (
        SELECT 1 FROM event e
        WHERE e.kind = 'sleep' AND e.ts_ms BETWEEN h.prev_ms AND h.ts_ms
      ) THEN 1 ELSE 0 END) AS 落在睡眠里的,
  SUM(CASE WHEN EXISTS (
        SELECT 1 FROM event e
        WHERE e.kind = 'sleep' AND e.ts_ms BETWEEN h.prev_ms AND h.ts_ms
      ) THEN 0 ELSE 1 END) AS 醒着时的
FROM (
  SELECT ts_ms, LAG(ts_ms) OVER (ORDER BY ts_ms) AS prev_ms
  FROM health
) h
WHERE h.prev_ms IS NOT NULL AND h.ts_ms - h.prev_ms > 300000;
