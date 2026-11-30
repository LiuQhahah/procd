#!/bin/bash
# paths.sh — procd 安装位置与数据路径的**唯一来源**
#
# install.sh / uninstall.sh 都 source 这个文件。之前两边各写一遍同一组路径，
# 改一处忘另一处会让卸载删不掉东西（或者更糟，删错地方）。
#
# 这里定义的是「装到哪、数据放哪」，不含任何逻辑 —— 想换位置改这一个文件即可。
# Swift 侧的默认值（Sources/procd/main.swift 的 Config）和 README 的路径表
# 无法跨语言共享，改动时三处要一起改；但两个 shell 脚本之间不再有第二份。

APP_DIR="$HOME/Applications"
APP="$APP_DIR/procd.app"
BIN="$APP/Contents/MacOS/procd"

DATA_DIR="$HOME/.local/share/procd"
DB="$DATA_DIR/procd.db"
JSONL_DIR="$DATA_DIR"
LOG="$HOME/Library/Logs/procd.log"

PLIST_DIR="$HOME/Library/LaunchAgents"
PLIST="$PLIST_DIR/local.procd.plist"
LABEL="local.procd"

# 保留策略（retain.sh + 每天 03:30 的 launchd 任务）
#
# retain.sh 和它 source 的 paths.sh 一起被复制到 DATA_DIR：launchd 任务的
# 可执行路径必须是稳定的绝对路径，指向源码目录会在 checkout 被移动/删除后失效。
# 两个文件放一起，retain.sh 里的 `. "$HERE/paths.sh"` 就还能找到。
RETAIN_SH="$DATA_DIR/retain.sh"
RETAIN_LABEL="local.procd.retain"
RETAIN_PLIST="$PLIST_DIR/local.procd.retain.plist"
RETAIN_LOG="$HOME/Library/Logs/procd-retain.log"
