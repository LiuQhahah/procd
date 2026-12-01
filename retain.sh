#!/bin/bash
# retain.sh — 按天保留数据，删掉过期的 SQLite 行和 JSONL 文件
#
# 背景：
#   procd 只追加、不改写历史，所以库会一直长。实测约 61 MB/天（SQLite + JSONL
#   两路都算），一年 22 GB。不主动处理，磁盘迟早被吃掉。
#
#   这个脚本就是那个「主动处理」：删掉 N 天前的数据，默认 90 天。
#   install.sh 会把它挂成每天跑一次的 launchd 任务（可用 PROCD_RETAIN_DAYS=0 关掉）。
#
# 为什么删 SQLite 行之后还要 VACUUM：
#   DELETE 只是把页标成空闲，文件大小不变（实测删掉 1 天数据后 page_count 不变、
#   freelist_count 涨到 8991）。SQLite 会复用这些空闲页，所以不 VACUUM 也不会
#   无限涨，但已经占下的空间不会还给你。VACUUM 把库重写一遍，实测 38 MB → 1.9 MB
#   只要 0.02 秒，代价可以忽略。
#
# 并发安全：
#   daemon 用 WAL 模式，读写不互相阻塞。这里设 busy_timeout=5000，
#   万一撞上 checkpoint 就等 5 秒而不是直接失败。
#
# 用法:
#   ./retain.sh                    # 保留 90 天（默认）
#   ./retain.sh --days 30          # 保留 30 天
#   ./retain.sh --dry-run          # 只看会删多少
#   ./retain.sh --no-vacuum        # 删行但不重写库文件（省 IO，文件不缩）
#   ./retain.sh --days 30 <db>     # 指定库
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=paths.sh
. "$HERE/paths.sh"

DAYS="${PROCD_RETAIN_DAYS:-90}"
DRY=0
VACUUM=1
DB_PATH="$DB"
JSONL=""
JSONL_EXPLICIT=0

while [ $# -gt 0 ]; do
  case "$1" in
    --days) shift; DAYS="${1:?--days 需要一个数字}" ;;
    --days=*) DAYS="${1#*=}" ;;
    --dry-run) DRY=1 ;;
    --no-vacuum) VACUUM=0 ;;
    --jsonl-dir) shift; JSONL="${1:?--jsonl-dir 需要一个路径}"; JSONL_EXPLICIT=1 ;;
    --jsonl-dir=*) JSONL="${1#*=}"; JSONL_EXPLICIT=1 ;;
    -h|--help) sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "✗ 不认识的参数: $1" >&2; exit 2 ;;
    *) DB_PATH="$1" ;;
  esac
  shift
done

case "$DAYS" in
  ''|*[!0-9]*) echo "✗ --days 必须是正整数，收到: $DAYS" >&2; exit 2 ;;
esac
if [ "$DAYS" -lt 1 ]; then
  echo "✗ --days 至少是 1（保留全部请直接不跑这个脚本）" >&2
  exit 2
fi

# JSONL 目录：没显式给就跟着库走。
# 曾经这里默认用生产路径，于是 `retain.sh /tmp/test.db` 会去删生产 JSONL ——
# 库和 JSONL 必须同进同退，否则「在临时库上试一下」就是一场事故。
if [ "$JSONL_EXPLICIT" -eq 0 ]; then
  if [ "$DB_PATH" = "$DB" ]; then
    JSONL="$JSONL_DIR"
  else
    # 自定义库路径时，默认取库所在目录；该目录下没有 events-*.jsonl 就什么也不删
    JSONL="$(cd "$(dirname "$DB_PATH")" && pwd)"
  fi
fi

# macOS 的 date 不支持 GNU 的 -d，用 -v 做日期运算
CUTOFF_DAY=$(date -v-"${DAYS}"d +%Y-%m-%d)
CUTOFF_MS=$(( $(date -v-"${DAYS}"d +%s) * 1000 ))
TODAY=$(date +%Y-%m-%d)

echo "保留策略: 最近 $DAYS 天（$CUTOFF_DAY 之后），今天是 $TODAY"
echo "库:       $DB_PATH"
echo "JSONL:    $JSONL"

# 先确认这是 procd 的库，别在别人的库上跑 DELETE。
#
# 只查 event.kind 是不够的：activityd 的库也有 event(kind) 这一列，
# 光看列名会把 activityd 的数据当成 procd 的删掉。必须查 procd 独有的列
# （pid / start_ms / duration_ms），activityd 那张表没有这些。
if [ -f "$DB_PATH" ]; then
  if ! sqlite3 "$DB_PATH" "SELECT pid, start_ms, duration_ms FROM event LIMIT 1" >/dev/null 2>&1; then
    echo "✗ $DB_PATH 看起来不是 procd 的库" >&2
    echo "  （缺 pid/start_ms/duration_ms —— activityd 的库也有 event.kind，光看那个会误删）" >&2
    exit 1
  fi
  OLD_ROWS=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM event WHERE ts_ms < $CUTOFF_MS;")
  TOTAL_ROWS=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM event;")
  echo "SQLite:   过期 $OLD_ROWS 行 / 共 $TOTAL_ROWS 行"
else
  OLD_ROWS=0
  TOTAL_ROWS=0
  echo "SQLite:   （库不存在，跳过）"
fi

# JSONL 按文件名里的日期判断，不读内容 —— 文件名就是日期，没必要解析几十 MB
OLD_FILES=""
if [ -d "$JSONL" ]; then
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    base=$(basename "$f")
    d=${base#events-}
    d=${d%.jsonl}
    # 只处理 events-YYYY-MM-DD.jsonl 这种形状，其他文件一律不碰
    case "$d" in
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9])
        if [[ "$d" < "$CUTOFF_DAY" ]]; then
          OLD_FILES="$OLD_FILES$f"$'\n'
        fi
        ;;
    esac
  done < <(ls -1 "$JSONL"/events-*.jsonl 2>/dev/null || true)
fi

OLD_FILE_COUNT=$(printf '%s' "$OLD_FILES" | grep -c . || true)
OLD_FILE_BYTES=$(printf '%s' "$OLD_FILES" | grep . | tr '\n' '\0' | xargs -0 du -ck 2>/dev/null | tail -1 | awk '{print $1}' || echo 0)
echo "JSONL:    过期 $OLD_FILE_COUNT 个文件，约 $((${OLD_FILE_BYTES:-0} / 1024)) MB"

if [ "$OLD_ROWS" -eq 0 ] && [ "$OLD_FILE_COUNT" -eq 0 ]; then
  echo "✓ 没有需要清理的数据"
  exit 0
fi

if [ "$DRY" -eq 1 ]; then
  if [ -n "$OLD_FILES" ]; then
    echo "会删除的 JSONL:"
    printf '%s' "$OLD_FILES" | sed 's/^/  /'
  fi
  echo "（--dry-run，未改动任何数据）"
  exit 0
fi

# ---- SQLite ----
if [ "$OLD_ROWS" -gt 0 ]; then
  echo "▸ 删除 $OLD_ROWS 行"
  # busy_timeout：撞上 daemon 的写事务就等，别立刻报 database is locked
  # -cmd 而不是在 SQL 里写 PRAGMA：`PRAGMA busy_timeout=5000;` 会把 5000
  # 打到 stdout，混进正常输出里（踩过一次）。
  sqlite3 -cmd ".timeout 5000" "$DB_PATH" <<SQL
BEGIN IMMEDIATE;
DELETE FROM event WHERE ts_ms < $CUTOFF_MS;
COMMIT;
SQL
  # health 表也要按同一天数裁。它每小时才 60 行（一年 52 万），单看体积
  # 可以永不清理 —— 但「保留策略」不该有例外：用户写了 --days 30，
  # 就不该有某张表偷偷留着三年前的数据。
  #
  # 必须先查表在不在：老库（或还没采过样的库）没有这张表，直接 DELETE 会让
  # sqlite3 报 "no such table" 并以非零退出 —— 实测这让整个 retain 失败，
  # 而明明 event 的清理已经成功了。用 IF NOT EXISTS 做不到，所以先问。
  if [ "$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='health';")" = "1" ]; then
    sqlite3 -cmd ".timeout 5000" "$DB_PATH" "DELETE FROM health WHERE ts_ms < $CUTOFF_MS;"
  fi

  if [ "$VACUUM" -eq 1 ]; then
    echo "▸ VACUUM（重写库文件，把空闲页还给系统）"
    # VACUUM 不能在事务里，单独一条
    sqlite3 -cmd ".timeout 5000" "$DB_PATH" "VACUUM;"
  else
    echo "  （--no-vacuum：文件不会变小，但空闲页会被后续写入复用）"
  fi
fi

# ---- JSONL ----
if [ -n "$OLD_FILES" ]; then
  echo "▸ 删除 $OLD_FILE_COUNT 个过期 JSONL"
  printf '%s' "$OLD_FILES" | while IFS= read -r f; do
    [ -z "$f" ] && continue
    rm -f "$f"
    echo "  $(basename "$f")"
  done
fi

# ---- 校验 ----
AFTER_OLD=0
[ -f "$DB_PATH" ] && AFTER_OLD=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM event WHERE ts_ms < $CUTOFF_MS;")
if [ "$AFTER_OLD" -ne 0 ]; then
  echo "✗ 清理后仍有 $AFTER_OLD 行早于 ${CUTOFF_DAY}，请检查" >&2
  exit 1
fi

echo "✓ 清理完成"
echo "  现在: $(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM event;" 2>/dev/null || echo '?') 行，$(du -sh "$DB_PATH" 2>/dev/null | cut -f1) 库 + $(du -sh "$JSONL" 2>/dev/null | cut -f1) 目录"
