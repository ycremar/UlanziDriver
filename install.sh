#!/bin/bash
# 编译并安装 vibekeyd，注册为当前用户的 LaunchAgent（登录自启、崩溃自动重启）。
# 用法: ./install.sh
set -euo pipefail

LABEL="com.local.vibekeyd"
REPO="$(cd "$(dirname "$0")" && pwd)"
INSTALL_DIR="$HOME/Library/Application Support/vibekeyd"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
CONFIG="$HOME/.config/vibekey/config.json"
LOG="$HOME/Library/Logs/vibekeyd.log"
DOMAIN="gui/$(id -u)"

if pgrep -x UlanziDeck >/dev/null; then
  echo "⚠️  Ulanzi Studio 正在运行，它会和 vibekeyd 抢设备。请先退出 Ulanzi Studio 再安装。" >&2
  exit 1
fi

command -v swiftc >/dev/null || { echo "需要 Swift 编译器：xcode-select --install" >&2; exit 1; }

echo "==> 编译"
mkdir -p "$INSTALL_DIR"
swiftc -O -o "$INSTALL_DIR/vibekeyd.new" "$REPO/vibekeyd/main.swift" "$REPO/vibekeyd/voice.swift" \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$REPO/vibekeyd/Info.plist"
codesign -s - -f --identifier "$LABEL" "$INSTALL_DIR/vibekeyd.new" 2>/dev/null
"$INSTALL_DIR/vibekeyd.new" --selftest

echo "==> 安装到 $INSTALL_DIR"
launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
mv -f "$INSTALL_DIR/vibekeyd.new" "$INSTALL_DIR/vibekeyd"
cp -f "$REPO"/vibekeyd/*.swift "$INSTALL_DIR/"

if [ ! -f "$CONFIG" ]; then
  mkdir -p "$(dirname "$CONFIG")"
  cp "$REPO/config/config.example.json" "$CONFIG"
  echo "==> 已写入默认配置 $CONFIG"
else
  echo "==> 保留已有配置 $CONFIG"
fi

echo "==> 注册 LaunchAgent"
mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG")"
sed -e "s#__BIN__#$INSTALL_DIR/vibekeyd#" -e "s#__LOG__#$LOG#" \
  "$REPO/launchd/com.local.vibekeyd.plist.template" > "$PLIST"
plutil -lint "$PLIST" >/dev/null
launchctl bootstrap "$DOMAIN" "$PLIST"
sleep 2
tail -n 4 "$LOG" || true

cat <<EOF

✅ 安装完成。
如果日志显示「辅助功能权限: 未授予」：
  系统设置 → 隐私与安全性 → 辅助功能 → 打开 vibekeyd
  （每次重新编译后都要先关掉再打开一次，因为签名变了）
然后运行：launchctl kickstart -k $DOMAIN/$LABEL
EOF
