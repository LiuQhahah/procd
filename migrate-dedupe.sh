#!/bin/bash
# migrate-dedupe.sh — 清理 v1.0 遗留的重复 procStart 记录
#
# 背景：
#   v1.0 的 daemon 每次重启都会重新枚举进程表，对「一直在跑、从没退出」的进程
#   再记一条 procStart。重启 7 次，同一个 (pid, start_ms) 就在库里出现 7 条。
#   v1.1 起 daemon 启动时会从库里恢复已记录的身份并跳过，新数据不再重复。
#
#   但**旧数据不会自动修好** —— procd 只追加，从不改写历史。这个脚本是给
#   老库用的一次性清理，保留每个身份最早的那条 procStart，删掉后面重复的。
#
# 为什么保留最早的那条：
#   procStart 的 ts_ms 是「procd 观测到这个进程的时刻」，不是进程真实启动时刻
#   （真实启动时刻在 start_ms 里）。最早那条最接近「进程真的出现」，语义最准。
#
# 用法:
#   ./migrate-dedupe.sh              # 清理默认库
#   ./migrate-dedupe.sh <db-path>    # 清理指定库
#   ./migrate-dedupe.sh --dry-run    # 只看会删多少，不动数据
#
# 安全措施：默认先备份（VACUUM INTO），失败就不动原库。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=paths.sh
. "$HERE/paths.sh"

DRY=0
DB_PATH="$DB"
for a in "$@"; do
  case "$a" in
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "✗ 不认识的参数: $a" >&2; exit 2 ;;
    *) DB_PATH="$a" ;;
  esac
done

if [ ! -f "$DB_PATH" ]; then
  echo "✗ 库不存在: $DB_PATH" >&2
  exit 1
fi

# 先确认这个库确实是 procd 的（有 event 表和 kind 列），别在别人的库上跑 DELETE
if ! sqlite3 "$DB_PATH" "SELECT kind FROM event LIMIT 1" >/dev/null 2>&1; then
  echo "✗ $DB_PATH 看起来不是 procd 的库（没有 event.kind 列）" >&2
  exit 1
fi

DUPES=$(sqlite3 "$DB_PATH" "
  SELECT COALESCE(SUM(c - 1), 0) FROM (
    SELECT COUNT(*) AS c FROM event
    WHERE kind='procStart' AND pid IS NOT NULL AND start_ms IS NOT NULL
    GROUP BY pid, start_ms HAVING COUNT(*) > 1
  );")

echo "库:       $DB_PATH"
echo "重复身份: $(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM (SELECT pid,start_ms FROM event WHERE kind='procStart' AND pid IS NOT NULL AND start_ms IS NOT NULL GROUP BY pid,start_ms HAVING COUNT(*)>1);") 个"
echo "多余行:   $DUPES 条（保留每个身份最早的一条）"

if [ "$DUPES" -eq 0 ]; then
  echo "✓ 没有需要清理的重复记录"
  exit 0
fi

if [ "$DRY" -eq 1 ]; then
  echo "（--dry-run，未改动任何数据）"
  exit 0
fi

# 备份：VACUUM INTO 得到一个一致的快照，比 cp 安全（cp 可能撞上正在写入的 WAL）
BACKUP="${DB_PATH}.before-dedupe-$(date +%Y%m%d-%H%M%S)"
echo "▸ 备份到 $BACKUP"
if ! sqlite3 "$DB_PATH" "VACUUM INTO '$BACKUP'"; then
  echo "✗ 备份失败，未改动原库" >&2
  exit 1
fi

echo "▸ 删除重复行"
sqlite3 "$DB_PATH" <<'SQL'
BEGIN IMMEDIATE;
DELETE FROM event
WHERE kind = 'procStart'
  AND pid IS NOT NULL AND start_ms IS NOT NULL
  AND id NOT IN (
    -- 每个身份保留 id 最小（最早写入）的那条
    SELECT MIN(id) FROM event
    WHERE kind='procStart' AND pid IS NOT NULL AND start_ms IS NOT NULL
    GROUP BY pid, start_ms
  );
COMMIT;
SQL

AFTER=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM (SELECT pid,start_ms FROM event WHERE kind='procStart' AND pid IS NOT NULL AND start_ms IS NOT NULL GROUP BY pid,start_ms HAVING COUNT(*)>1);")
if [ "$AFTER" -ne 0 ]; then
  echo "✗ 清理后仍有 $AFTER 个重复身份，请检查" >&2
  exit 1
fi

echo "✓ 清理完成，删除 $DUPES 条重复 procStart"
echo "  备份保留在: $BACKUP"
echo "  确认无误后可删: rm '$BACKUP'"
