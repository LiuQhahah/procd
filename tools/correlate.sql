-- ============================================================================
-- correlate.sql —— 跨库关联：把「打了字」和「谁在前台」拼起来
--
-- procd 记进程与前台切换，activityd 记按键与剪贴板。两个库**没有共同键**，
-- 只能按 ts_ms 做「as-of join」：对每个按键事件，回查它之前最近的一次
-- 前台切换，得出「这次按键发生在哪个 App 里」。
--
-- 为什么用 bundle 而不是 app 做关联键：
--   app 是显示名，会随系统语言、版本变化（"Firefox" vs "Firefox Developer"）；
--   bundle 是反向域名，稳定且唯一。实测当前两库的 app 与 bundle 恰好一对一，
--   但那是巧合，不能依赖。
--
-- ---------------------------------------------------------------------------
-- 为什么必须容忍容差（这个数字是实测出来的，不是拍的）
-- ---------------------------------------------------------------------------
-- 两个采集器的采样周期不同：procd 1 秒扫一次，activityd 的 tap 是事件驱动。
-- 前台切换发生在两者之间时，activityd 已经记到新 App 的按键，procd 还没扫到
-- 那次切换 —— 于是同一个时刻出现「按键说在 A、前台说在 B」。
--
-- 实测最近 24 小时的 15,160 次按键：
--   完全一致                     15,152  (99.95%)
--   不一致但在 3 秒内              3      切换发生在采样间隙
--   不一致且超过 3 秒              5      全部集中在 activityd 重启那一刻
--                                        （16:55:14–16:55:20，两进程启动有先后）
--
-- 所以：**差值 ≤ 3000ms 的不一致是采样偏差，不是数据错误**。真要看「两库打架」
-- 应该看差值 > 3 秒的那些，而且要先排除重启窗口。
--
-- 用法：
--   ./tools/correlate.sh              # 全部 6 条
--   ./tools/correlate.sh --query 3    # 只跑第 3 条
--   ./tools/correlate.sh --list       # 列出每条回答什么
--
--   换路径：PROCD_DB=/path ACTIVITYD_DB=/path ./tools/correlate.sh
--
-- 不要直接 `sqlite3 :memory: < tools/correlate.sql` —— 里面的 ATTACH 路径是
-- 占位符 `__ACT_DB__` / `__PRC_DB__`，由 correlate.sh 替换（SQLite 的 ATTACH
-- 不接受变量，占位符替换是唯一办法）。直接跑会报 unable to open database，
-- 这是有意的：硬编码路径在别人的机器上必然是错的。
--
-- 注意：必须用 :memory: 或一个临时库作为主库，不能直接打开 procd.db 当主库 ——
-- 两个库都有 event 表，同名表在 ATTACH 后会以主库优先，容易误读。
-- ============================================================================

-- 路径占位符。SQLite 的 ATTACH 不接受变量，所以这两个是**字面量占位符**，
-- 由调用方替换：
--   · 正常使用：tools/correlate.sh（本目录下的包装脚本）会替换成真实路径
--   · 手动使用：sed 's|__ACT_DB__|/path/to/activity.db|g; s|__PRC_DB__|/path/to/procd.db|g'
--   · check.sh 的门 8 也用它跑一遍，确认 SQL 语法没坏
--
-- 直接 `sqlite3 :memory: < tools/correlate.sql` 会报 unable to open database，
-- 这是有意的 —— 硬编码路径在别人的机器上必然是错的。
ATTACH DATABASE '__ACT_DB__' AS act;
ATTACH DATABASE '__PRC_DB__' AS prc;


-- ============================================================================
-- 1. 【主口径】每个 App 里实际打了多少字（以「谁在前台」为准，不以按键自报为准）
--
--    activityd 的 app 列记的是「按键时系统认为的前台 App」，多数时候对，
--    但 App 刚切走的一瞬间会滞后。用 procd 的 foreground 事件反查更稳。
--
--    这个口径和 activityd 自己按 app 分组的数字应该几乎一致 ——
--    实测 99.95% 一致，差的那 0.05% 就是上面说的采样偏差。
-- ============================================================================
SELECT
  (SELECT f.app FROM prc.event f
   WHERE f.kind='foreground' AND f.ts_ms <= k.ts_ms
   ORDER BY f.ts_ms DESC LIMIT 1) AS 实际在前台的App,
  COUNT(*) AS 按键数,
  COUNT(DISTINCT k.ts_ms/1000) AS 活跃秒数
FROM act.event k
WHERE k.kind IN ('key','keyActivity') AND k.ts_ms >= (strftime('%s','now')-86400)*1000
GROUP BY 1
ORDER BY 按键数 DESC
LIMIT 20;


-- ============================================================================
-- 2. 前台切换之后，多久才开始打字（换 App 的「启动摩擦」）
--
--    每段连续前台时间里的第一次按键，减去前台切换时刻，就是这个 App
--    被切过来到人真正开始用它之间的间隔。看哪些 App 切过去就闲着。
-- ============================================================================
WITH fg AS (
  SELECT ts_ms AS fg_ts, app, bundle,
         LEAD(ts_ms) OVER (ORDER BY ts_ms) AS next_fg_ts
  FROM prc.event
  WHERE kind='foreground' AND ts_ms >= (strftime('%s','now')-86400)*1000
),
first_key AS (
  SELECT f.fg_ts, f.app, f.bundle,
    (SELECT MIN(k.ts_ms) FROM act.event k
     WHERE k.kind IN ('key','keyActivity') AND k.bundle = f.bundle
       AND k.ts_ms >= f.fg_ts
       AND (f.next_fg_ts IS NULL OR k.ts_ms < f.next_fg_ts)) AS first_key_ts
  FROM fg f
)
SELECT app AS App,
  COUNT(*) AS 切过来的次数,
  SUM(CASE WHEN first_key_ts IS NOT NULL THEN 1 ELSE 0 END) AS 期间打了字的次数,
  ROUND(AVG(CASE WHEN first_key_ts IS NOT NULL
                 THEN first_key_ts - fg_ts END) / 1000.0, 1) AS 平均多久开始打字秒
FROM first_key
GROUP BY app
HAVING 切过来的次数 >= 3
ORDER BY 切过来的次数 DESC;


-- ============================================================================
-- 3. 前台是 A，但按键来自 B —— 找出「后台在吃按键」的异常
--
--    正常情况这个查询应该返回 0 行。有结果说明：
--      · 差值 ≤ 3 秒：采样偏差，忽略
--      · 差值 > 3 秒且落在某个 daemon 的重启窗口内：进程启动有先后，忽略
--      · 其余：可能是全局热键、输入法，值得查
--
--    为什么重启窗口要单独排除：procd 首次扫描延迟 5 秒（让 scan_gap_max
--    有意义），activityd 的 tap 是事件驱动的、立刻开始记。所以重启后那几秒
--    会出现「activityd 已经记到按键、procd 还没扫到前台」—— 实测 16:55:14
--    到 16:55:20 那 5 条就是这么来的：activityd 16:55:07 就绪，procd 16:55:25
--    才写出第一行 health。
-- ============================================================================
WITH k AS (
  SELECT ts_ms, app, bundle FROM act.event
  WHERE kind IN ('key','keyActivity') AND bundle IS NOT NULL
    AND ts_ms >= (strftime('%s','now')-86400)*1000
),
-- 每个 daemon 的重启窗口：
--   ① health 表里相邻两行的间隔 > 120 秒 → 中间断过
--   ② 第一行 health 之前 → 由 uptime_ms 反推出启动时刻，再往前留 30 秒余量
--      （旧进程在退出、新进程还没开始扫描，这段时间两边都不可信）
--
--   ② 是实测踩出来的：health 表第一行是 16:55:25（uptime 4881ms，即 16:55:20
--   启动），而那 5 条「不一致」落在 16:55:14–16:55:20 —— 全在首行之前。
--   只靠 LAG 看不到这一段，因为它们前面根本没有 health 行可比。
restart_win AS (
  SELECT prev_ms, ts_ms FROM (
    SELECT ts_ms, LAG(ts_ms) OVER (ORDER BY ts_ms) AS prev_ms FROM prc.health
  ) WHERE prev_ms IS NOT NULL AND ts_ms - prev_ms > 120000
  UNION ALL
  SELECT
    (SELECT ts_ms - uptime_ms FROM prc.health ORDER BY ts_ms LIMIT 1) - 30000,
    (SELECT ts_ms - uptime_ms FROM prc.health ORDER BY ts_ms LIMIT 1) + 30000
),
j AS (
  SELECT k.ts_ms, k.app AS 按键自报App, k.bundle AS 按键bundle,
    (SELECT f.bundle FROM prc.event f
     WHERE f.kind='foreground' AND f.ts_ms <= k.ts_ms
     ORDER BY f.ts_ms DESC LIMIT 1) AS 前台bundle,
    (SELECT f.ts_ms FROM prc.event f
     WHERE f.kind='foreground' AND f.ts_ms <= k.ts_ms
     ORDER BY f.ts_ms DESC LIMIT 1) AS 前台ts
  FROM k
)
SELECT
  datetime(ts_ms/1000,'unixepoch','localtime') AS 时刻,
  按键自报App, 按键bundle, 前台bundle,
  ts_ms - 前台ts AS 距上次前台切换ms,
  CASE
    WHEN ts_ms - 前台ts <= 3000 THEN '采样偏差（忽略）'
    WHEN EXISTS (SELECT 1 FROM restart_win w
                 WHERE ts_ms BETWEEN w.prev_ms - 30000 AND w.ts_ms + 30000)
      THEN 'daemon 重启窗口（忽略）'
    ELSE '值得查'
  END AS 判定
FROM j
WHERE 按键bundle IS NOT 前台bundle
ORDER BY ts_ms DESC
LIMIT 30;


-- ============================================================================
-- 4. 两库一致率体检（一条 SQL 判断两个采集器还在同一页上）
--
--    一致率掉到 99% 以下通常说明某一边出问题了：procd 没在扫前台、
--    activityd 拿不到前台 App（TCC 权限掉了），或者有一边重启过。
-- ============================================================================
WITH k AS (
  SELECT ts_ms, bundle FROM act.event
  WHERE kind IN ('key','keyActivity') AND bundle IS NOT NULL
    AND ts_ms >= (strftime('%s','now')-86400)*1000
),
j AS (
  SELECT k.bundle AS act_bundle,
    (SELECT f.bundle FROM prc.event f
     WHERE f.kind='foreground' AND f.ts_ms <= k.ts_ms
     ORDER BY f.ts_ms DESC LIMIT 1) AS prc_bundle
  FROM k
)
SELECT
  COUNT(*) AS 按键数,
  SUM(CASE WHEN act_bundle = prc_bundle THEN 1 ELSE 0 END) AS 一致,
  SUM(CASE WHEN act_bundle IS NOT prc_bundle THEN 1 ELSE 0 END) AS 不一致,
  ROUND(100.0 * SUM(CASE WHEN act_bundle = prc_bundle THEN 1 ELSE 0 END)
        / COUNT(*), 2) AS 一致率百分比
FROM j;


-- ============================================================================
-- 5. 复制之后多久粘贴（剪贴板到实际使用的时间）
--
--    近似做法：找每次 clipboard 事件，看它之后 60 秒内有没有 Cmd+V
--    （keycode 9 是 V）。**不限定同一个 App** —— 复制的意义就在于跨 App 粘贴，
--    在浏览器里复制、在编辑器里粘贴是常态。限定同 App 会把绝大多数真实粘贴
--    漏掉（初版就是这么写错的，实测只有 2/6 命中）。
--
--    局限：
--      · Cmd+V 也可能只是「粘贴了但没真用上」，这条查询只能证明按了键
--      · 用菜单栏粘贴、右键粘贴、拖放都不会产生 Cmd+V
--      · 60 秒窗口是拍的，长文编辑可能超过
-- ============================================================================
WITH cb AS (
  SELECT ts_ms, app, bundle FROM act.event
  WHERE kind='clipboard' AND ts_ms >= (strftime('%s','now')-86400)*1000
)
SELECT
  datetime(cb.ts_ms/1000,'unixepoch','localtime') AS 复制时刻,
  cb.app AS 复制于,
  (SELECT k.app FROM act.event k
   WHERE k.kind='key' AND k.keycode=9 AND k.ts_ms > cb.ts_ms
     AND k.ts_ms <= cb.ts_ms + 60000
   ORDER BY k.ts_ms LIMIT 1) AS 粘贴于,
  (SELECT MIN(k.ts_ms) - cb.ts_ms FROM act.event k
   WHERE k.kind='key' AND k.keycode=9
     AND k.ts_ms > cb.ts_ms AND k.ts_ms <= cb.ts_ms + 60000) AS 多久后粘贴ms,
  CASE WHEN EXISTS (
    SELECT 1 FROM act.event k
    WHERE k.kind='key' AND k.keycode=9
      AND k.ts_ms > cb.ts_ms AND k.ts_ms <= cb.ts_ms + 60000
  ) THEN '粘贴了' ELSE '没粘贴' END AS 结果
FROM cb
ORDER BY cb.ts_ms DESC
LIMIT 30;


-- ============================================================================
-- 6. 系统睡眠期间到底有没有漏采（用 procd 的 sleep/wake 当权威时间线）
--
--    activityd 的假停顿 bug 就是这么发现的：286 条「停顿」告警全部落在
--    睡眠窗口内。这条查询把任意事件流和睡眠窗口对齐。
-- ============================================================================
WITH sleep_win AS (
  SELECT s.ts_ms AS sleep_ts,
         (SELECT MIN(w.ts_ms) FROM prc.event w
          WHERE w.kind='wake' AND w.ts_ms > s.ts_ms) AS wake_ts
  FROM prc.event s
  WHERE s.kind='sleep' AND s.ts_ms >= (strftime('%s','now')-7*86400)*1000
)
SELECT
  datetime(sleep_ts/1000,'unixepoch','localtime') AS 入睡时刻,
  ROUND((wake_ts - sleep_ts)/60000.0, 1) AS 睡了分钟,
  (SELECT COUNT(*) FROM act.event k
   WHERE k.kind IN ('key','keyActivity')
     AND k.ts_ms BETWEEN sleep_ts AND wake_ts) AS 睡眠期间的按键数
FROM sleep_win
WHERE wake_ts IS NOT NULL
ORDER BY sleep_ts DESC;
