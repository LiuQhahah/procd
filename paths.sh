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
