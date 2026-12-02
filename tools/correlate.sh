#!/bin/bash
# correlate.sh — 跑跨库关联查询（procd × activityd）
#
# tools/correlate.sql 里的 ATTACH 路径是字面量占位符（SQLite 不接受变量），
# 这个脚本负责替换成真实路径再跑。这样 SQL 文件本身可以跟着仓库走，
# 换机器、换路径都不用改它。
#
# 用法:
#   ./tools/correlate.sh              # 全部 6 条查询
#   ./tools/correlate.sh --query 3    # 只跑第 3 条
#   ./tools/correlate.sh --list       # 列出 6 条查询各自回答什么
#
# 环境变量:
#   PROCD_DB     默认 ~/.local/share/procd/procd.db
#   ACTIVITYD_DB 默认 ~/.local/share/activityd/activity.db
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQL="$HERE/correlate.sql"

PROCD_DB="${PROCD_DB:-$HOME/.local/share/procd/procd.db}"
ACTIVITYD_DB="${ACTIVITYD_DB:-$HOME/.local/share/activityd/activity.db}"

QUERY=""
for arg in "$@"; do
  case "$arg" in
    --list)
      cat <<'LIST'
1  每个 App 里实际打了多少字（以「谁在前台」为准）
2  前台切换之后多久才开始打字（换 App 的启动摩擦）
3  前台是 A 但按键来自 B —— 找出「后台在吃按键」的异常
4  两库一致率体检（判断两个采集器还在不在同一页上）
5  复制之后多久粘贴（跨 App 的那种）
6  系统睡眠期间到底有没有漏采
LIST
      exit 0
      ;;
    --query) QUERY="NEXT" ;;
    --query=*) QUERY="${arg#--query=}" ;;
    --help|-h)
      sed -n '2,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      if [ "$QUERY" = "NEXT" ]; then QUERY="$arg"
      else echo "未知参数: $arg（用 --help 看用法）" >&2; exit 2
      fi
      ;;
  esac
done

[ -f "$PROCD_DB" ]    || { echo "✗ 找不到 procd 库: $PROCD_DB" >&2; exit 3; }
[ -f "$ACTIVITYD_DB" ] || { echo "✗ 找不到 activityd 库: $ACTIVITYD_DB" >&2; echo "  这个库由 activityd 产生，没装就无从关联。" >&2; exit 3; }

# 替换占位符。用 python3 而不是 sed，因为路径里可能有 / 和 &，
# sed 的替换串会把这些当特殊字符（换机器时最容易在这里翻车）。
RENDERED="$(mktemp -t correlate).sql"
trap 'rm -f "$RENDERED"' EXIT
python3 - "$SQL" "$RENDERED" "$ACTIVITYD_DB" "$PROCD_DB" <<'PY'
import sys
src, dst, act, prc = sys.argv[1:5]
s = open(src, encoding='utf-8').read()
# 单引号是 SQL 字面量的边界，路径里出现单引号会破坏语法。
# 这不是理论问题：家目录带撇号的用户名（O'Brien）很常见。
for path in (act, prc):
    if "'" in path:
        sys.stderr.write(f"✗ 路径里有单引号，SQLite 的 ATTACH 字面量无法安全表示: {path}\n")
        sys.exit(1)
s = s.replace('__ACT_DB__', act).replace('__PRC_DB__', prc)
open(dst, 'w', encoding='utf-8').write(s)
PY

# --query N：从文件里切出第 N 条（以 "-- N. " 开头的注释块为单位）
if [ -n "$QUERY" ]; then
  case "$QUERY" in
    1|2|3|4|5|6) ;;
    *) echo "✗ --query 只接受 1–6，收到: $QUERY" >&2; exit 2 ;;
  esac
  # 保留 ATTACH 头 + 第 N 条查询
  awk -v n="$QUERY" '
    /^-- [0-9]+\. / { cur = $2; sub(/\.$/, "", cur) }
    cur == n { print }
  ' "$RENDERED" > "$RENDERED.q"
  # 把 ATTACH 那两行补回去（awk 只切了查询体）
  { grep '^ATTACH DATABASE' "$RENDERED"; cat "$RENDERED.q"; } > "$RENDERED.2"
  mv "$RENDERED.2" "$RENDERED"
  rm -f "$RENDERED.q"
fi

# 主库必须是 :memory: —— 两个库都有 event 表，同名表会以主库优先，
# 直接打开 procd.db 当主库再 ATTACH activity.db，写 event 会静默读到 procd 自己的。
sqlite3 -header -column :memory: < "$RENDERED"
