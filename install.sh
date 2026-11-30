#!/bin/bash
# install.sh — 把 procd 装成开机自启的 launchd 服务（用户级，不需要 sudo）
#
# 和 activityd 一样跑 .app 里的可执行文件而不是裸二进制：
# LaunchServices 索引、系统设置里显示的路径、以及将来可能的 TCC 授权
# 都依赖外层 bundle 身份。
#
# procd 目前不需要任何 TCC 授权 —— 用的都是无需授权的系统接口。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILT_APP="$HERE/.build/procd.app"
# 安装位置与数据路径统一定义在 paths.sh，避免 install/uninstall 各写一份
# shellcheck source=paths.sh
. "$HERE/paths.sh"
SCAN_MS="${PROCD_SCAN_MS:-1000}"
IDLE_SEC="${PROCD_IDLE_SEC:-60}"
# 0 = 不装保留任务（想自己管数据的人用这个）
RETAIN_DAYS="${PROCD_RETAIN_DAYS:-90}"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

if [ ! -x "$BUILT_APP/Contents/MacOS/procd" ]; then
  echo "✗ 找不到 $BUILT_APP" >&2
  echo "  先打包: '$HERE/build.sh'" >&2
  exit 1
fi

mkdir -p "$DATA_DIR" "$PLIST_DIR" "$(dirname "$LOG")" "$APP_DIR"
touch "$LOG"

# 已加载就先卸载，便于重复执行
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true

echo "▸ 安装 app 到 $APP"
rm -rf "$APP"
cp -R "$BUILT_APP" "$APP"
"$LSREGISTER" -f "$APP" 2>/dev/null || true

sed -e "s|__BIN__|$BIN|g" \
    -e "s|__DB__|$DB|g" \
    -e "s|__JSONL_DIR__|${JSONL_DIR}|g" \
    -e "s|__SCAN_MS__|$SCAN_MS|g" \
    -e "s|__IDLE_SEC__|$IDLE_SEC|g" \
    -e "s|__LOG__|$LOG|g" \
    "$HERE/launchd/local.procd.plist.tmpl" > "$PLIST"

plutil -lint "$PLIST" >/dev/null || { echo "✗ plist 语法错误" >&2; exit 1; }

# 保留策略：脚本装到 DATA_DIR（launchd 需要稳定的绝对路径，指源码目录会在
# checkout 移动后失效），再挂一个每天 03:30 的定时任务。
if [ "$RETAIN_DAYS" -gt 0 ] 2>/dev/null; then
  echo "▸ 安装保留策略（保留最近 ${RETAIN_DAYS} 天）"
  cp "$HERE/retain.sh" "$RETAIN_SH"
  cp "$HERE/paths.sh" "$DATA_DIR/paths.sh"
  chmod 755 "$RETAIN_SH" "$DATA_DIR/paths.sh"
  touch "$RETAIN_LOG"
  launchctl bootout "gui/$(id -u)/$RETAIN_LABEL" 2>/dev/null || true
  sed -e "s|__RETAIN_SH__|$RETAIN_SH|g" \
      -e "s|__RETAIN_DAYS__|$RETAIN_DAYS|g" \
      -e "s|__RETAIN_LOG__|$RETAIN_LOG|g" \
      "$HERE/launchd/local.procd.retain.plist.tmpl" > "$RETAIN_PLIST"
  plutil -lint "$RETAIN_PLIST" >/dev/null || { echo "✗ 保留任务的 plist 语法错误" >&2; exit 1; }
  launchctl bootstrap "gui/$(id -u)" "$RETAIN_PLIST"
  launchctl enable "gui/$(id -u)/$RETAIN_LABEL"
else
  echo "▸ 跳过保留策略（PROCD_RETAIN_DAYS=0）"
  RETAIN_DAYS="未启用"
fi

launchctl bootstrap "gui/$(id -u)" "$PLIST"
launchctl enable "gui/$(id -u)/$LABEL"
launchctl kickstart -k "gui/$(id -u)/$LABEL"

sleep 2
PID="$(launchctl print "gui/$(id -u)/$LABEL" 2>/dev/null | awk '/^\tpid = /{print $3}')"
N="$(sqlite3 "$DB" 'select count(*) from event' 2>/dev/null || echo 0)"

echo "✓ 已安装并启动"
echo "  label   : $LABEL"
echo "  app     : $APP"
echo "  pid     : ${PID:-?}"
echo "  sqlite  : ${DB}（已采集 $N 条事件）"
echo "  jsonl   : $DATA_DIR/events-YYYY-MM-DD.jsonl"
echo "  log     : $LOG"
echo "  扫描    : 每 ${SCAN_MS}ms，空闲阈值 ${IDLE_SEC}s"
echo "  保留    : ${RETAIN_DAYS} 天（每天 03:30 清理，日志 ${RETAIN_LOG}）"
echo "  签名    : $(codesign -dvvv "$APP" 2>&1 | awk -F= '/^Authority=/{print $2}')"
echo
echo "状态: launchctl print gui/$(id -u)/$LABEL | head -20"
echo "日志: tail -f '$LOG'"
echo "查询: sqlite3 '$DB' < '$HERE/tools/queries.sql'"
echo
cat <<TIP
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
procd 不需要任何 TCC 授权，装完即开始采集。

它只记录「原料」，不做任何聚合判断：
  procStart / procExit  进程启停（含存活时长 duration_ms、累计 CPU cpu_ms）
  foreground            前台 App 切换
  idleStart / idleEnd   空闲开始/结束
  lock / unlock         锁屏/解锁
  sleep / wake          系统睡眠/唤醒

「用了多久」由你用 SQL 算（见 tools/queries.sql），口径自己定。

常用：
  launchctl kickstart -k gui/$(id -u)/$LABEL   # 重启
  launchctl bootout   gui/$(id -u)/$LABEL      # 停止（卸载见 uninstall.sh）
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
TIP
