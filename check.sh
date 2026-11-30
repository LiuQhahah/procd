#!/bin/bash
# check.sh — procd 的唯一质量门。改完代码跑这一个就够了。
#
# 为什么需要它：这个项目没有 git、没有 CI、没有测试文件。历史上所有验证都是
# 在 /tmp 里现写探针、跑完就扔 —— 于是「修好了」这件事没有任何东西守着。
# 两轮评审修掉的 14 个 bug 里，一个都没有留下能变红的断言。
#
# 现在：`--selftest` 里 23 条回归断言 + 这个脚本的四道门。
# 任何一道门变红就非零退出，可以直接挂 pre-commit 或 CI。
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

FAIL=0
step() { printf '\n▸ %s\n' "$1"; }
ok()   { printf '  ✓ %s\n' "$1"; }
bad()  { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL+1)); }

# ── 门 1：编译 ───────────────────────────────────────────────
# 用 swiftc 而不是 swift build：~/Library/Caches/org.swift.swiftpm 不可写。
step "编译"
mkdir -p .build/cache .build/bin
if swiftc -O -swift-version 5 -module-cache-path .build/cache \
     -o .build/bin/procd Sources/procd/main.swift -lsqlite3 2>/tmp/procd-build.err; then
  ok "swiftc 编译通过"
else
  bad "编译失败"; sed -n '1,20p' /tmp/procd-build.err; exit 1
fi

# ── 门 2：自检 + 回归断言 ────────────────────────────────────
step "自检"
if OUT=$(./.build/bin/procd --selftest 2>&1); then
  PASS=$(printf '%s\n' "$OUT" | grep -c '✓')
  ok "$PASS 项断言全部通过"
else
  bad "自检有失败项"
  printf '%s\n' "$OUT" | grep '✗'
fi
# 断言数量本身也要守住：有人删断言比改坏代码更隐蔽。
# 低于 35 说明回归测试被削减了（当前 37）。
N=$(printf '%s\n' "$OUT" | grep -c '✓')
if [ "$N" -lt 35 ]; then bad "断言数只有 ${N}，少于 35 —— 回归测试被删过？"; fi

# ── 门 3：查询食谱能跑通 ─────────────────────────────────────
# 用临时库跑，不碰生产库；schema 由 --selftest 建。
step "查询食谱"
TMPDB=$(mktemp -t procd-check).db
if ./.build/bin/procd --db "$TMPDB" --jsonl-dir "$(dirname "$TMPDB")" --selftest >/dev/null 2>&1; then
  if sqlite3 -header -column "$TMPDB" < tools/queries.sql >/tmp/procd-queries.out 2>/tmp/procd-queries.err; then
    ok "tools/queries.sql 全量跑通（$(wc -l < /tmp/procd-queries.out | tr -d ' ') 行输出）"
  else
    bad "queries.sql 报错"; sed -n '1,5p' /tmp/procd-queries.err
  fi
else
  bad "建临时库失败"
fi
rm -f "$TMPDB" "$TMPDB-wal" "$TMPDB-shm"

# ── 门 4：CLI 契约 ───────────────────────────────────────────
# 参数解析的边界行为是评审里修过的 bug（--db 吞掉后面的 flag），
# 而且它不影响自检，只能在这里守。
#
# 必须带超时：这个 bug 一旦回归，`procd --db --only-jsonl` 不会报错退出，
# 而是**真的把 daemon 启动起来**并在前台跑下去（--only-jsonl 被当成库路径，
# SQLite 照写）。没有超时的话门 4 会永久挂住 —— 实测踩到，卡了 4 分钟。
# macOS 没有 timeout(1)，所以自己实现：后台跑 + 轮询 + kill。
step "CLI 契约"
run_with_timeout() {
  local secs="$1"; shift
  "$@" >/dev/null 2>&1 &
  local pid=$!
  local waited=0
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge $((secs * 10)) ]; then
      kill -9 "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      return 124   # 和 GNU timeout 的超时退出码一致
    fi
    sleep 0.1
    waited=$((waited + 1))
  done
  wait "$pid" 2>/dev/null
  return $?
}

if run_with_timeout 5 ./.build/bin/procd --help; then ok "--help 退出码 0"; else bad "--help 非零退出或挂住"; fi

run_with_timeout 5 ./.build/bin/procd --db --only-jsonl
RC=$?
if [ "$RC" -eq 2 ]; then
  ok "--db 缺参数时退出码 2（不吞掉后面的 flag）"
elif [ "$RC" -eq 124 ]; then
  bad "--db 吞掉了后面的 flag，daemon 直接跑起来了（挂住 5 秒被 kill）"
else
  bad "--db 缺参数时退出码是 ${RC}，契约要求 2"
fi

# 上面那条如果回归，会在 cwd 建出名叫 `--only-jsonl` 的库和锁 —— 清掉，
# 免得留在工作区里被误当文件提交。
rm -f -- "./--only-jsonl" "./--only-jsonl-wal" "./--only-jsonl-shm" "./--only-jsonl.lock" 2>/dev/null

if run_with_timeout 5 ./.build/bin/procd --bogus-flag; then
  bad "未知参数竟然成功退出"
else
  ok "未知参数非零退出"
fi

# 帮助里列出的每个 flag 都必须真的被 parseArgs 认领
MISSING=$(./.build/bin/procd --help 2>&1 | grep -oE '^\s+--[a-z-]+' \
          | tr -d ' ' | sort -u \
          | while read -r f; do
              grep -q "case \"$f\"" Sources/procd/main.swift || echo "$f"
            done)
if [ -z "$MISSING" ]; then ok "帮助里的 flag 全部有实现"; else bad "帮助里有未实现的 flag: ${MISSING}"; fi

# ── 结果 ─────────────────────────────────────────────────────
printf '\n'
if [ "$FAIL" -eq 0 ]; then
  printf '✓ 全部通过\n'
  exit 0
else
  printf '✗ %d 项失败\n' "$FAIL"
  exit 1
fi
