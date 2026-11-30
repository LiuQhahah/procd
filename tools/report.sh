#!/bin/bash
# report.sh — 一句话回答「今天我用了多久哪些软件」
#
# tools/queries.sql 是给「想自己写查询」的人用的食谱，八条查询一起跑会输出
# 一千多行。这个脚本是那个食谱第 1 条（主口径）的可执行版本，输出压到几行，
# 直接回答最初那个问题：用户到底用了哪些软件、各多久。
#
# 口径和 queries.sql 第 1 条完全一致：把相邻两次 foreground 之间的时间算给
# 前一个 App，再扣掉期间的空闲/锁屏/睡眠（三类区间先合并去重再扣，否则重叠部分
# 会被扣两次）。改口径请改 queries.sql 和这里两处，注释里都标了对应关系。
#
# 用法:
#   ./report.sh                    # 今天
#   ./report.sh --yesterday        # 昨天
#   ./report.sh --date 2026-11-27  # 指定某天
#   ./report.sh --days 7           # 最近 7 天每天合计
#   ./report.sh --top 5            # 每天只看前 5 个 App
#   ./report.sh --all              # 不截断
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 这个脚本在 tools/ 下，paths.sh 在项目根目录
# shellcheck source=../paths.sh
. "$HERE/../paths.sh"
QUERIES="$HERE/queries.sql"

DAY="$(date +%Y-%m-%d)"
DAYS=0
TOP=10
DB_PATH="$DB"

while [ $# -gt 0 ]; do
  case "$1" in
    --date) shift; DAY="${1:?--date 需要一个日期}" ;;
    --date=*) DAY="${1#*=}" ;;
    --yesterday) DAY="$(date -v-1d +%Y-%m-%d)" ;;
    --today) DAY="$(date +%Y-%m-%d)" ;;
    --days) shift; DAYS="${1:?--days 需要一个数字}" ;;
    --days=*) DAYS="${1#*=}" ;;
    --top) shift; TOP="${1:?--top 需要一个数字}" ;;
    --top=*) TOP="${1#*=}" ;;
    --all) TOP=1000000 ;;
    --db) shift; DB_PATH="${1:?--db 需要一个路径}" ;;
    --db=*) DB_PATH="${1#*=}" ;;
    -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "✗ 不认识的参数: $1" >&2; exit 2 ;;
    *) DB_PATH="$1" ;;
  esac
  shift
done

if [ ! -f "$DB_PATH" ]; then
  echo "✗ 库不存在: $DB_PATH" >&2
  echo "  先装服务: ./install.sh" >&2
  exit 1
fi

if ! sqlite3 "$DB_PATH" "SELECT pid, start_ms FROM event LIMIT 1" >/dev/null 2>&1; then
  echo "✗ $DB_PATH 看起来不是 procd 的库" >&2
  exit 1
fi

case "$DAYS" in ''|*[!0-9]*) echo "✗ --days 必须是数字" >&2; exit 2 ;; esac
case "$TOP" in ''|*[!0-9]*) echo "✗ --top 必须是数字" >&2; exit 2 ;; esac

# 日期窗口，取 [day 00:00, day+N 00:00)。
#
# ⚠ `date -j -f "%Y-%m-%d" "2026-11-30"` 解析出来的是**此刻的时分秒**，
#   不是当天零点 —— 实测拿到 1796001958（09:25:58）而不是 1795968000。
#   必须补 -v0H -v0M -v0S 把时间部分清零，否则「今天」的窗口会从早上九点开始，
#   早上的数据全部漏掉。
day_ms() {
  local out
  if ! out=$(date -j -v0H -v0M -v0S -f "%Y-%m-%d" "$1" +%s 2>/dev/null); then
    echo "✗ 日期看不懂: $1（要 YYYY-MM-DD 这种形状）" >&2
    exit 2
  fi
  echo $(( out * 1000 ))
}
if [ "$DAYS" -gt 0 ]; then
  FROM_MS=$(day_ms "$DAY")
  END_DAY=$(date -j -v+"${DAYS}"d -f "%Y-%m-%d" "$DAY" +%Y-%m-%d)
  TO_MS=$(day_ms "$END_DAY")
  RANGE_DESC="从 $DAY 起 $DAYS 天"
else
  FROM_MS=$(day_ms "$DAY")
  NEXT_DAY=$(date -j -v+1d -f "%Y-%m-%d" "$DAY" +%Y-%m-%d)
  TO_MS=$(day_ms "$NEXT_DAY")
  RANGE_DESC="$DAY"
fi

# 这一天有没有数据 —— 区分「真的没在用」和「daemon 那时没跑」
HAS_ROWS=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM event WHERE ts_ms >= $FROM_MS AND ts_ms < $TO_MS;")
if [ "$HAS_ROWS" -eq 0 ]; then
  echo "${RANGE_DESC}：库里这段时间没有任何事件。"
  echo "（可能是那天没开机、在睡眠，或者 procd 当时还没装。）"
  exit 0
fi

# 主查询。结构和 tools/queries.sql 第 1 条逐段对应，只是把时间范围钉死到窗口内，
# 并且只输出「日期 / App / 分钟」三列。
FG_COUNT=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM event WHERE kind='foreground' AND app IS NOT NULL AND ts_ms >= $FROM_MS AND ts_ms < $TO_MS;")
if [ "$FG_COUNT" -eq 0 ]; then
  echo "${RANGE_DESC}：有 $HAS_ROWS 条事件，但**没有前台切换记录**。"
  # 这一段最容易被误解成「命令坏了」。区分清楚：不是没数据，是那天没在用。
  #
  # 注意要往前找「窗口开始前就生效、窗口内还没解除」的锁屏/睡眠状态。
  # 只看窗口内的 lock/sleep 事件会得到「0 次锁屏」，因为锁是在更早那天加的
  # —— 实测 11-29 就是这种情况（11-27 18:02 锁上，11-30 09:03 才解锁）。
  STATE=$(sqlite3 "$DB_PATH" "
    WITH last_lock AS (SELECT MAX(ts_ms) t FROM event WHERE kind IN ('lock','sleep') AND ts_ms < $TO_MS),
         last_free AS (SELECT MAX(ts_ms) t FROM event WHERE kind IN ('unlock','wake') AND ts_ms < $TO_MS)
    SELECT CASE
      WHEN (SELECT t FROM last_lock) IS NULL THEN '没有锁屏/睡眠记录'
      WHEN (SELECT t FROM last_free) IS NULL THEN '从 ' || datetime((SELECT t FROM last_lock)/1000,'unixepoch','localtime') || ' 起一直锁着/睡着'
      WHEN (SELECT t FROM last_lock) > (SELECT t FROM last_free)
        THEN '从 ' || datetime((SELECT t FROM last_lock)/1000,'unixepoch','localtime') || ' 起一直锁着/睡着'
      ELSE '窗口内没有锁屏/睡眠，但也没记到前台切换'
    END;")
  echo "（${STATE}）"
  exit 0
fi

sqlite3 -header -column "$DB_PATH" <<SQL
WITH
span AS (SELECT $FROM_MS AS t0, $TO_MS AS t1),
fg AS (
  SELECT ts_ms, app, bundle,
         lead(ts_ms) OVER (ORDER BY ts_ms) AS next_ts
  FROM event
  WHERE kind = 'foreground' AND app IS NOT NULL
    AND ts_ms >= (SELECT t0 FROM span) AND ts_ms < (SELECT t1 FROM span)
    AND COALESCE(bundle, '') NOT IN (
      'com.apple.loginwindow', 'com.apple.SecurityAgent',
      'com.apple.ScreenSaver.Engine', 'com.apple.ScreenSaver.Engine.legacyScreenSaver',
      'com.apple.screensaver', 'com.apple.CoreAuthUI',
      'com.apple.LocalAuthentication.UIAgent', 'com.apple.UserNotificationCenter',
      'com.apple.logout')
),
away_raw AS (
  SELECT s.ts_ms AS s,
         COALESCE((SELECT MIN(e.ts_ms) FROM event e
                    WHERE e.kind = 'idleEnd' AND e.ts_ms > s.ts_ms),
                  (SELECT t1 FROM span)) AS e
  FROM event s WHERE s.kind = 'idleStart'
    AND s.ts_ms >= (SELECT t0 FROM span) AND s.ts_ms < (SELECT t1 FROM span)
  UNION ALL
  SELECT s.ts_ms,
         COALESCE((SELECT MIN(e.ts_ms) FROM event e
                    WHERE e.kind = 'unlock' AND e.ts_ms > s.ts_ms),
                  (SELECT t1 FROM span))
  FROM event s WHERE s.kind = 'lock'
    AND s.ts_ms >= (SELECT t0 FROM span) AND s.ts_ms < (SELECT t1 FROM span)
  UNION ALL
  SELECT s.ts_ms,
         COALESCE((SELECT MIN(e.ts_ms) FROM event e
                    WHERE e.kind = 'wake' AND e.ts_ms > s.ts_ms),
                  (SELECT t1 FROM span))
  FROM event s WHERE s.kind = 'sleep'
    AND s.ts_ms >= (SELECT t0 FROM span) AND s.ts_ms < (SELECT t1 FROM span)
),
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
away AS (SELECT MIN(s) AS s, MAX(e) AS e FROM grouped GROUP BY grp),
overlap AS (
  SELECT f.ts_ms, f.app, f.next_ts,
         COALESCE(SUM(MAX(0, MIN(f.next_ts, a.e) - MAX(f.ts_ms, a.s))), 0) AS away_ms
  FROM fg f
  LEFT JOIN away a ON a.s < f.next_ts AND a.e > f.ts_ms
  GROUP BY f.ts_ms, f.app, f.next_ts
),
per_day_app AS (
  SELECT date(ts_ms/1000, 'unixepoch', 'localtime') AS 日期,
         app AS App,
         SUM(next_ts - ts_ms - away_ms) / 60000.0 AS 分钟
  FROM overlap
  WHERE next_ts IS NOT NULL
  GROUP BY 1, 2
  HAVING 分钟 > 0
),
ranked AS (
  SELECT *, ROW_NUMBER() OVER (PARTITION BY 日期 ORDER BY 分钟 DESC) AS rn,
            SUM(分钟) OVER (PARTITION BY 日期) AS 当天合计
  FROM per_day_app
)
SELECT 日期, App, round(分钟, 1) AS 分钟
FROM ranked
WHERE rn <= $TOP
ORDER BY 日期 DESC, 分钟 DESC;
SQL

# 每天一行合计 —— 用户最想知道的其实是这个数
echo
sqlite3 -header -column "$DB_PATH" <<SQL
WITH
span AS (SELECT $FROM_MS AS t0, $TO_MS AS t1),
fg AS (
  SELECT ts_ms, app, bundle, lead(ts_ms) OVER (ORDER BY ts_ms) AS next_ts
  FROM event
  WHERE kind = 'foreground' AND app IS NOT NULL
    AND ts_ms >= (SELECT t0 FROM span) AND ts_ms < (SELECT t1 FROM span)
    AND COALESCE(bundle, '') NOT IN (
      'com.apple.loginwindow', 'com.apple.SecurityAgent',
      'com.apple.ScreenSaver.Engine', 'com.apple.ScreenSaver.Engine.legacyScreenSaver',
      'com.apple.screensaver', 'com.apple.CoreAuthUI',
      'com.apple.LocalAuthentication.UIAgent', 'com.apple.UserNotificationCenter',
      'com.apple.logout')
),
away_raw AS (
  SELECT s.ts_ms AS s, COALESCE((SELECT MIN(e.ts_ms) FROM event e WHERE e.kind='idleEnd' AND e.ts_ms > s.ts_ms), (SELECT t1 FROM span)) AS e
  FROM event s WHERE s.kind='idleStart' AND s.ts_ms >= (SELECT t0 FROM span) AND s.ts_ms < (SELECT t1 FROM span)
  UNION ALL
  SELECT s.ts_ms, COALESCE((SELECT MIN(e.ts_ms) FROM event e WHERE e.kind='unlock' AND e.ts_ms > s.ts_ms), (SELECT t1 FROM span))
  FROM event s WHERE s.kind='lock' AND s.ts_ms >= (SELECT t0 FROM span) AND s.ts_ms < (SELECT t1 FROM span)
  UNION ALL
  SELECT s.ts_ms, COALESCE((SELECT MIN(e.ts_ms) FROM event e WHERE e.kind='wake' AND e.ts_ms > s.ts_ms), (SELECT t1 FROM span))
  FROM event s WHERE s.kind='sleep' AND s.ts_ms >= (SELECT t0 FROM span) AND s.ts_ms < (SELECT t1 FROM span)
),
ordered AS (SELECT s, e, MAX(e) OVER (ORDER BY s, e ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS prev_max_e FROM away_raw),
grouped AS (SELECT s, e, SUM(CASE WHEN prev_max_e IS NULL OR s > prev_max_e THEN 1 ELSE 0 END) OVER (ORDER BY s, e ROWS UNBOUNDED PRECEDING) AS grp FROM ordered),
away AS (SELECT MIN(s) AS s, MAX(e) AS e FROM grouped GROUP BY grp),
overlap AS (
  SELECT f.ts_ms, f.app, f.next_ts,
         COALESCE(SUM(MAX(0, MIN(f.next_ts, a.e) - MAX(f.ts_ms, a.s))), 0) AS away_ms
  FROM fg f LEFT JOIN away a ON a.s < f.next_ts AND a.e > f.ts_ms
  GROUP BY f.ts_ms, f.app, f.next_ts
)
SELECT date(ts_ms/1000,'unixepoch','localtime') AS 日期,
       round(SUM(next_ts - ts_ms - away_ms)/60000.0, 1) AS 当天合计分钟,
       count(DISTINCT app) AS 用过几个App
FROM overlap
WHERE next_ts IS NOT NULL
GROUP BY 1
ORDER BY 1 DESC;
SQL

echo
echo "── 说明 ────────────────────────────────────────────"
echo "口径：相邻两次前台切换之间算给前一个 App，已扣掉空闲/锁屏/睡眠。"
echo "「前台」不等于「在用」—— 看视频、开会时听别人讲都算前台。"
echo "想看别的口径：sqlite3 '$DB_PATH' < '$QUERIES'"
