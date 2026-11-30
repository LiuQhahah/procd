#!/bin/bash
# uninstall.sh — 卸载 procd 的 launchd 服务
#
# 默认保留已采集的数据（那是你的记录，删不删由你决定）。
# 加 --purge 才连数据一起删。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 安装位置与数据路径统一定义在 paths.sh
# shellcheck source=paths.sh
. "$HERE/paths.sh"
PURGE=0

for a in "$@"; do
  case "$a" in
    --purge) PURGE=1 ;;
    -h|--help)
      echo "用法: ./uninstall.sh [--purge]"
      echo "  --purge  连已采集的数据一起删掉"
      exit 0 ;;
    *) echo "未知参数: $a" >&2; exit 2 ;;
  esac
done

echo "▸ 停止保留任务"
launchctl bootout "gui/$(id -u)/$RETAIN_LABEL" 2>/dev/null && echo "  ✓ 已停止" || echo "  · 本来就没装"
if [ -f "$RETAIN_PLIST" ]; then rm -f "$RETAIN_PLIST"; echo "  ✓ $RETAIN_PLIST"; fi

echo "▸ 停止服务"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null && echo "  ✓ 已停止" || echo "  · 本来就没在跑"

echo "▸ 移除 LaunchAgent"
if [ -f "$PLIST" ]; then rm -f "$PLIST"; echo "  ✓ $PLIST"; else echo "  · 不存在"; fi

echo "▸ 移除 app"
if [ -d "$APP" ]; then rm -rf "$APP"; echo "  ✓ $APP"; else echo "  · 不存在"; fi

if [ "$PURGE" -eq 1 ]; then
  echo "▸ 删除数据"
  if [ -d "$DATA_DIR" ]; then
    # 先算一下要删什么，别让用户糊里糊涂丢掉几个月的数据
    SIZE="$(du -sh "$DATA_DIR" 2>/dev/null | awk '{print $1}')"
    echo "  将删除 ${DATA_DIR}（${SIZE}）"
    rm -rf "$DATA_DIR"
    echo "  ✓ 已删除"
  else
    echo "  · 不存在"
  fi
  [ -f "$LOG" ] && { rm -f "$LOG"; echo "  ✓ 已删除日志"; }
  [ -f "$RETAIN_LOG" ] && { rm -f "$RETAIN_LOG"; echo "  ✓ 已删除保留任务日志"; }
else
  echo
  echo "数据保留在: $DATA_DIR"
  echo "日志保留在: $LOG"
  echo "保留任务日志: $RETAIN_LOG"
  echo "要连数据一起删: ./uninstall.sh --purge"
fi

echo
echo "✓ 卸载完成"
