#!/bin/bash
# 停止并移除 vibekeyd。配置文件默认保留；加 --purge 一并移到废纸篓。
set -euo pipefail

LABEL="com.local.vibekeyd"
INSTALL_DIR="$HOME/Library/Application Support/vibekeyd"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
CONFIG_DIR="$HOME/.config/vibekey"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null && echo "已停止 $LABEL" || true

trash() {
  [ -e "$1" ] || return 0
  local dest="$HOME/.Trash/$(basename "$1")"
  [ -e "$dest" ] && dest="$dest $(date +%Y%m%d-%H%M%S)"
  mv "$1" "$dest" && echo "已移到废纸篓: $1"
}

trash "$PLIST"
trash "$INSTALL_DIR"
if [ "${1:-}" = "--purge" ]; then
  trash "$CONFIG_DIR"
  trash "$HOME/Library/Logs/vibekeyd.log"
fi

echo "完成。辅助功能列表里的 vibekeyd 条目可以在 系统设置 → 隐私与安全性 → 辅助功能 中用「−」移除。"
