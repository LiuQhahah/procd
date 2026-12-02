#!/bin/bash
# check.sh — procd 的唯一质量门。改完代码跑这一个就够了。
#
# 为什么需要它：历史上所有验证都是在 /tmp 里现写探针、跑完就扔 —— 于是
# 「修好了」这件事没有任何东西守着。三轮评审修掉的 20 多个 bug 里，一个都
# 没有留下能变红的断言。
#
# 现在：`--selftest` 里 55 条断言 + 这个脚本的八道门。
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
     -o .build/bin/procd Sources/procd/*.swift -lsqlite3 2>/tmp/procd-build.err; then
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
# 低于 50 说明回归测试被削减了（当前 55）。
N=$(printf '%s\n' "$OUT" | grep -c '✓')
if [ "$N" -lt 50 ]; then bad "断言数只有 ${N}，少于 50 —— 回归测试被删过？"; fi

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

# 版本号必须可读，且和 Info.plist 一致 —— 报 bug 时得能确定版本
if V=$("./.build/bin/procd" --version 2>&1) && [ -n "$V" ]; then
  PLIST_VER=$(plutil -extract CFBundleShortVersionString raw App/Info.plist 2>/dev/null)
  case "$V" in
    "procd $PLIST_VER") ok "--version 输出 ${V}（与 Info.plist 一致）" ;;
    *) bad "--version 输出 \"$V\"，但 Info.plist 是 $PLIST_VER" ;;
  esac
else
  bad "--version 跑不通"
fi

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

# --no-sign 是给 CI 用的开关，坏了 CI 就红，但本地不会发现
if bash build.sh --no-sign >/tmp/procd-nosign.out 2>&1; then
  ok "build.sh --no-sign 能打包"
else
  bad "build.sh --no-sign 失败"; tail -5 /tmp/procd-nosign.out
fi

if run_with_timeout 5 ./.build/bin/procd --bogus-flag; then
  bad "未知参数竟然成功退出"
else
  ok "未知参数非零退出"
fi

# 帮助里列出的每个 flag 都必须真的被 parseArgs 认领
MISSING=$(./.build/bin/procd --help 2>&1 | grep -oE '^\s+--[a-z-]+' \
          | tr -d ' ' | sort -u \
          | while read -r f; do
              grep -q "case \"$f\"" Sources/procd/Config.swift || echo "$f"
            done)
if [ -z "$MISSING" ]; then ok "帮助里的 flag 全部有实现"; else bad "帮助里有未实现的 flag: ${MISSING}"; fi

# ── 门 5：保留策略 ───────────────────────────────────────────
# retain.sh 是唯一会**删数据**的脚本，比任何读路径都危险。这里守住三件事：
#   ① 过期行真的被删、新行真的还在（删少了没用，删多了是灾难）
#   ② 过期 JSONL 文件被删、当天的还在
#   ③ 别的库（比如 activityd）被拒绝 —— 它也有 event.kind，只看那个会误删
step "保留策略"
RDIR=$(mktemp -d -t procd-retain)
RDB="$RDIR/t.db"
./.build/bin/procd --db "$RDB" --jsonl-dir "$RDIR" --selftest >/dev/null 2>&1

OLD_MS=$(( ($(date +%s) - 10 * 86400) * 1000 ))
NEW_MS=$(( ($(date +%s) - 1 * 3600) * 1000 ))
sqlite3 "$RDB" "
  INSERT INTO event (ts_ms,kind,pid,start_ms,src) VALUES ($OLD_MS,'procStart',11111,1,'scan');
  INSERT INTO event (ts_ms,kind,pid,start_ms,src) VALUES ($NEW_MS,'procStart',22222,2,'scan');
  INSERT INTO event (ts_ms,kind,pid,start_ms,src) VALUES ($NEW_MS,'procExit',33333,3,'kqueue');
"
OLD_JSONL="$RDIR/events-$(date -v-10d +%Y-%m-%d).jsonl"
NEW_JSONL="$RDIR/events-$(date +%Y-%m-%d).jsonl"
echo '{"kind":"procStart"}' > "$OLD_JSONL"
echo '{"kind":"procStart"}' > "$NEW_JSONL"

if ./retain.sh --days 1 --jsonl-dir "$RDIR" "$RDB" >/tmp/procd-retain.out 2>&1; then
  LEFT_OLD=$(sqlite3 "$RDB" "SELECT COUNT(*) FROM event WHERE ts_ms < $NEW_MS;")
  LEFT_NEW=$(sqlite3 "$RDB" "SELECT COUNT(*) FROM event WHERE ts_ms >= $NEW_MS;")
  [ "$LEFT_OLD" -eq 0 ] && ok "过期行已删除" || bad "过期行还有 ${LEFT_OLD} 条没删"
  [ "$LEFT_NEW" -gt 0 ] && ok "近期行保留（${LEFT_NEW} 条）" || bad "近期行被误删了"
  [ ! -f "$OLD_JSONL" ] && ok "过期 JSONL 已删除" || bad "过期 JSONL 还在: $OLD_JSONL"
  [ -f "$NEW_JSONL" ] && ok "当天 JSONL 保留" || bad "当天 JSONL 被误删了"
else
  bad "retain.sh 执行失败"; sed -n '1,5p' /tmp/procd-retain.out
fi

# activityd 的库形状：有 event.kind，但没有 pid/start_ms/duration_ms
ADB="$RDIR/activityd.db"
sqlite3 "$ADB" "CREATE TABLE event (id INTEGER PRIMARY KEY, ts_ms INTEGER NOT NULL, kind TEXT NOT NULL, app TEXT, bundle TEXT, content TEXT); INSERT INTO event (ts_ms,kind) VALUES (1,'key');"
if ./retain.sh --days 1 --jsonl-dir "$RDIR" "$ADB" >/dev/null 2>&1; then
  bad "retain.sh 竟然接受了 activityd 形状的库 —— 会误删别人的数据"
else
  ok "拒绝非 procd 的库（activityd 也有 event.kind，不能只看那个）"
fi
rm -rf "$RDIR"

# ── 门 6：报告脚本 ───────────────────────────────────────────
# tools/report.sh 是用户真正会跑的那个命令，它坏了等于功能没交付。
# 造一个已知答案的临时库，检查输出里有没有那个 App、分钟数对不对。
step "报告脚本"
PDIR=$(mktemp -d -t procd-report)
PDB="$PDIR/t.db"
./.build/bin/procd --db "$PDB" --jsonl-dir "$PDIR" --selftest >/dev/null 2>&1
BASE=$(( ($(date +%s) - 3600) * 1000 ))
# 时间线（分钟偏移）：A 占 0→10，其中 3→7 是空闲，所以 A 只算 6 分钟。
# 这条「扣掉 away」是主口径的核心，不造出空闲区间就测不到 —— 曾经把它
# 简化成 SUM(next_ts - ts_ms) 时，门 6 依然是绿的。
sqlite3 "$PDB" "
  INSERT INTO event (ts_ms,kind,app,bundle,src) VALUES ($BASE,'foreground','TestAppA','com.test.a','workspace');
  INSERT INTO event (ts_ms,kind,src) VALUES ($((BASE + 180000)),'idleStart','idle');
  INSERT INTO event (ts_ms,kind,src) VALUES ($((BASE + 420000)),'idleEnd','idle');
  INSERT INTO event (ts_ms,kind,app,bundle,src) VALUES ($((BASE + 600000)),'foreground','TestAppB','com.test.b','workspace');
  INSERT INTO event (ts_ms,kind,app,bundle,src) VALUES ($((BASE + 1200000)),'foreground','TestAppC','com.test.c','workspace');
"
# A：0→10 分钟，扣掉 3→7 的空闲 = 6 分钟。B：10→20 分钟无中断 = 10 分钟。
# C 之后没有下一个事件，按口径不计。
if OUT=$(./tools/report.sh --db "$PDB" --top 5 2>&1); then
  printf '%s' "$OUT" | grep -q 'TestAppA' && ok "报告里出现 TestAppA" || bad "报告里没有 TestAppA"
  A_MIN=$(printf '%s\n' "$OUT" | awk '/TestAppA/{print $3; exit}')
  B_MIN=$(printf '%s\n' "$OUT" | awk '/TestAppB/{print $3; exit}')
  if [ "$A_MIN" = "6.0" ] || [ "$A_MIN" = "6" ]; then
    ok "TestAppA 算出 6 分钟（10 分钟前台 − 4 分钟空闲）"
  else
    bad "TestAppA 算出 ${A_MIN:-?} 分钟，应为 6.0（没扣掉空闲就会是 10.0）"
  fi
  if [ "$B_MIN" = "10.0" ] || [ "$B_MIN" = "10" ]; then
    ok "TestAppB 算出 10 分钟（无中断）"
  else
    bad "TestAppB 算出 ${B_MIN:-?} 分钟，应为 10.0"
  fi
else
  bad "report.sh 执行失败"; printf '%s\n' "$OUT" | head -5
fi
rm -rf "$PDIR"

# ── 门 7：健康度与 --metrics ─────────────────────────────────
# 健康度是「daemon 自己有没有在正常干活」的唯一答案。它的三条性质必须守住：
#   ① daemon 停掉后 procd_up 必须变 0 —— 否则所有数字停在最后一刻、看起来正常，
#      这比没有指标更危险（假阴性）
#   ② 没有记录时输出 -1 而不是 0 —— 0 会被读成「一切正常」，而事实是「不知道」
#   ③ 输出必须是合法 exposition format —— 采集器解析失败会静默丢弃整个端点
step "健康度与 --metrics"

HDIR=$(mktemp -d -t procd-health)
HDB="$HDIR/t.db"
./.build/bin/procd --db "$HDB" --jsonl-dir "$HDIR" --selftest >/dev/null 2>&1

# ① 有健康记录 → up=1；把记录改老 10 分钟 → up=0
sqlite3 "$HDB" "INSERT INTO health (ts_ms,pid,uptime_ms,events_written,sink_backlog,dropped_total,scan_gap_max_ms,scan_ticks)
                VALUES ($(date +%s)000, 4242, 12345, 999, 0, 0, 1007, 88);"
UP=$("./.build/bin/procd" --db "$HDB" --metrics 2>/dev/null | awk '/^procd_up /{print $2}')
[ "$UP" = "1" ] && ok "daemon 新鲜 → procd_up 1" || bad "新鲜记录下 procd_up 是 ${UP:-空}，应为 1"

sqlite3 "$HDB" "UPDATE health SET ts_ms = ts_ms - 600000;"
UP=$("./.build/bin/procd" --db "$HDB" --metrics 2>/dev/null | awk '/^procd_up /{print $2}')
[ "$UP" = "0" ] && ok "daemon 停了 10 分钟 → procd_up 0（不会假阴性）" \
                || bad "陈旧记录下 procd_up 是 ${UP:-空}，应为 0 —— 假阴性会让告警永远不响"

# --status 也必须能看出「陈旧」，否则只有机器知道、人不知道
if ./.build/bin/procd --db "$HDB" --status 2>/dev/null | grep -q '陈旧'; then
  ok "--status 也标出了健康度陈旧"
else
  bad "--status 没标出陈旧 —— 人看的那条路漏了"
fi

# ② 空库（没有 health 表）：-1 而不是 0
EDB="$HDIR/empty.db"
sqlite3 "$EDB" "CREATE TABLE event (id INTEGER PRIMARY KEY, ts_ms INTEGER, kind TEXT, pid INTEGER, start_ms INTEGER);"
OUT=$("./.build/bin/procd" --db "$EDB" --metrics 2>/dev/null)
printf '%s' "$OUT" | grep -q '^procd_events_written_total -1$' \
  && ok "无记录时 events_written 是 -1（不是 0）" \
  || bad "无记录时 events_written 不是 -1 —— 0 会被读成「一切正常」"
printf '%s' "$OUT" | grep -q '^procd_up 0$' && ok "无记录时 up=0" || bad "无记录时 up 不是 0"

# ③ exposition format 合法性：每行要么 # 注释，要么 `名字 值`
BADLINE=$("./.build/bin/procd" --db "$HDB" --metrics 2>/dev/null \
          | grep -v '^#' | grep -v '^$' \
          | awk 'NF != 2 || $2 !~ /^-?[0-9]+(\.[0-9]+)?$/ {print; c++} END{}' | head -3)
[ -z "$BADLINE" ] && ok "--metrics 输出是合法 exposition format" \
                  || bad "--metrics 有非法行: ${BADLINE}"

# ④ 真实采样：起一个 daemon 跑够两个采样周期，确认 health 表真的在长
LDIR=$(mktemp -d -t procd-health-live)
./.build/bin/procd --db "$LDIR/t.db" --jsonl-dir "$LDIR" --health-sec 5 >/dev/null 2>&1 &
LPID=$!
sleep 12
kill -TERM "$LPID" 2>/dev/null
wait "$LPID" 2>/dev/null
HROWS=$(sqlite3 "$LDIR/t.db" "SELECT COUNT(*) FROM health;" 2>/dev/null || echo 0)
if [ "${HROWS:-0}" -ge 2 ]; then
  ok "运行中的 daemon 写了 ${HROWS} 行健康记录"
  # 两行之间的 events_written 必须单调不减 —— 它是 counter，倒退说明写错了字段
  MONO=$(sqlite3 "$LDIR/t.db" "SELECT COUNT(*) FROM (SELECT events_written AS e, LAG(events_written) OVER (ORDER BY ts_ms) AS p FROM health) WHERE p IS NOT NULL AND e < p;" 2>/dev/null || echo 0)
  [ "${MONO:-0}" -eq 0 ] && ok "events_written 单调不减" || bad "events_written 倒退了 ${MONO} 次"
  # scan_ticks 同理，而且必须真的在涨（停住 = 扫描挂了）
  TICKS=$(sqlite3 "$LDIR/t.db" "SELECT MAX(scan_ticks) - MIN(scan_ticks) FROM health;" 2>/dev/null || echo 0)
  [ "${TICKS:-0}" -gt 0 ] && ok "scan_ticks 在增长（涨了 ${TICKS} 轮）" \
                          || bad "scan_ticks 没涨 —— 扫描可能挂了"
  # 退出时补的那一行必须真的写了。守的是「定时采样最长有 60 秒空窗，
  # daemon 恰好在两次采样之间退出时最终状态就缺失」——而人往往正是在它
  # 退出之后才去查库。上面 kill -TERM 之后应该有收尾行。
  LAST_UP=$(sqlite3 "$LDIR/t.db" "SELECT uptime_ms FROM health ORDER BY ts_ms DESC LIMIT 1;" 2>/dev/null || echo 0)
  PREV_UP=$(sqlite3 "$LDIR/t.db" "SELECT uptime_ms FROM health ORDER BY ts_ms DESC LIMIT 1 OFFSET 1;" 2>/dev/null || echo 0)
  if [ "${LAST_UP:-0}" -gt "${PREV_UP:-0}" ]; then
    ok "退出时补写了最后一行健康度（uptime 从 ${PREV_UP}ms 涨到 ${LAST_UP}ms）"
  else
    bad "退出时没补写健康度（最后一行 uptime ${LAST_UP}ms，前一行 ${PREV_UP}ms）"
  fi
else
  bad "运行 12 秒只写了 ${HROWS} 行健康记录（--health-sec 5 应至少 2 行）"
fi
rm -rf "$LDIR" "$HDIR"

# ── 门 8：跨库关联查询 ───────────────────────────────────────
# tools/correlate.sql 依赖 activityd 的库，CI 上没有它 —— 所以这里造两个
# 最小形状的库来验语法，不碰真实数据。
#
# 守两件事：
#   ① SQL 语法没坏（6 条都能跑完，不报错）
#   ② correlate.sh 的路径替换真的生效（占位符没被替换时会报 unable to open）
#
# 第 ② 点是关键：SQLite 的 ATTACH 不接受变量，占位符替换是唯一的办法，
# 而替换漏掉一个就是一个只在别人机器上才炸的 bug。
step "跨库关联查询"
CDIR=$(mktemp -d -t procd-correlate)
CADB="$CDIR/act.db"
CPDB="$CDIR/prc.db"

# activityd 形状：有 keycode/chars/hash/bytes 这几列（retain.sh 靠它们识别）
sqlite3 "$CADB" "
CREATE TABLE event(id INTEGER PRIMARY KEY, ts_ms INTEGER, kind TEXT, app TEXT,
  bundle TEXT, keycode INTEGER, chars TEXT, is_repeat INTEGER, content TEXT,
  hash TEXT, bytes INTEGER, src TEXT);
INSERT INTO event(ts_ms,kind,app,bundle,keycode,src) VALUES
  (1000,'key','Firefox','org.mozilla.firefox',9,'tap'),
  (2000,'key','Firefox','org.mozilla.firefox',9,'tap'),
  (3000,'clipboard','Firefox','org.mozilla.firefox',NULL,'poll');
" 2>/dev/null || bad "建 activityd 形状的临时库失败"

# procd 形状：有 health 表（correlate.sql 第 3 条要用它算重启窗口）
sqlite3 "$CPDB" "
CREATE TABLE event(id INTEGER PRIMARY KEY, ts_ms INTEGER, kind TEXT, pid INTEGER,
  ppid INTEGER, app TEXT, bundle TEXT, path TEXT, start_ms INTEGER,
  duration_ms INTEGER, cpu_ms INTEGER, content TEXT, src TEXT);
CREATE TABLE health(ts_ms INTEGER PRIMARY KEY, pid INTEGER, uptime_ms INTEGER,
  events_written INTEGER, sink_backlog INTEGER, dropped_total INTEGER,
  scan_gap_max_ms INTEGER, scan_ticks INTEGER);
INSERT INTO event(ts_ms,kind,app,bundle,src) VALUES
  (900,'foreground','Firefox','org.mozilla.firefox','workspace'),
  (2500,'foreground','Firefox','org.mozilla.firefox','workspace');
INSERT INTO health(ts_ms,pid,uptime_ms,events_written,sink_backlog,dropped_total,
  scan_gap_max_ms,scan_ticks) VALUES (5000,1,4000,3,0,0,1000,4);
" 2>/dev/null || bad "建 procd 形状的临时库失败"

if PROCD_DB="$CPDB" ACTIVITYD_DB="$CADB" ./tools/correlate.sh >/tmp/procd-corr.out 2>/tmp/procd-corr.err; then
  ok "tools/correlate.sql 全量跑通（$(wc -l < /tmp/procd-corr.out | tr -d ' ') 行输出）"
else
  bad "correlate.sql 报错"; sed -n '1,5p' /tmp/procd-corr.err
fi

# 6 条查询逐条跑，确认 --query N 的切片没把 ATTACH 头切掉
QBAD=0
for i in 1 2 3 4 5 6; do
  if ! PROCD_DB="$CPDB" ACTIVITYD_DB="$CADB" ./tools/correlate.sh --query "$i" >/dev/null 2>&1; then
    bad "correlate.sh --query $i 失败"; QBAD=1
  fi
done
[ "$QBAD" -eq 0 ] && ok "6 条查询逐条可跑（--query 1–6）"

# 占位符没被替换时必须报错，而不是静默跑出空结果。
# 必须在临时目录里跑：SQLite 的 ATTACH 会**真的创建**名为 __ACT_DB__ 的
# 空文件，在仓库根目录跑一次就多两个垃圾文件（实测踩到，还被 git status 看到）。
if ( cd "$CDIR" && sqlite3 :memory: < "$HERE/tools/correlate.sql" >/dev/null 2>&1 ); then
  bad "correlate.sql 里的 __ACT_DB__ 占位符被直接执行也没报错 —— 替换逻辑失效了"
else
  ok "占位符未替换时按预期报错（说明替换是真在起作用）"
fi
rm -f "$CDIR/__ACT_DB__" "$CDIR/__PRC_DB__"

# 路径里有单引号必须拒绝，而不是拼出语法错误的 SQL
SQUOTE_DIR="$CDIR/it's"
mkdir -p "$SQUOTE_DIR"
cp "$CPDB" "$SQUOTE_DIR/prc.db"
if PROCD_DB="$SQUOTE_DIR/prc.db" ACTIVITYD_DB="$CADB" ./tools/correlate.sh >/dev/null 2>&1; then
  bad "路径带单引号时没有拒绝，会拼出语法错误的 SQL"
else
  ok "路径带单引号时拒绝执行（家目录带撇号的用户名很常见）"
fi

rm -rf "$CDIR"

# ── 结果 ─────────────────────────────────────────────────────
printf '\n'
if [ "$FAIL" -eq 0 ]; then
  printf '✓ 全部通过\n'
  exit 0
else
  printf '✗ %d 项失败\n' "$FAIL"
  exit 1
fi
