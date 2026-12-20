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
# 签名：有固定的签名证书就用它（重新编译后辅助功能/麦克风权限不会失效），否则临时签名
# 可用 VIBEKEYD_SIGN_ID 指定证书（SHA-1，用 security find-identity -v -p codesigning 查）；默认用第一张有效的 Apple Development 证书
SIGN_ID="${VIBEKEYD_SIGN_ID:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/ && !/CSSMERR/ {print $2; exit}')}"
if [ -n "$SIGN_ID" ] && codesign -s "$SIGN_ID" -f --identifier "$LABEL" "$INSTALL_DIR/vibekeyd.new" 2>/dev/null; then
  echo "==> 已用证书签名：$(codesign -dvv "$INSTALL_DIR/vibekeyd.new" 2>&1 | sed -n "s/^Authority=//p" | head -1)"
else
  codesign -s - -f --identifier "$LABEL" "$INSTALL_DIR/vibekeyd.new" 2>/dev/null
  echo "==> 没有可用的签名证书，用临时签名（每次重新编译后要重新授权）"
fi
if ! "$INSTALL_DIR/vibekeyd.new" --selftest; then
  echo "==> 用证书签名后无法运行，改用临时签名" >&2
  codesign -s - -f --identifier "$LABEL" "$INSTALL_DIR/vibekeyd.new" 2>/dev/null
  "$INSTALL_DIR/vibekeyd.new" --selftest
fi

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
  （用证书签名时只需授权一次；临时签名时每次重新编译都要删掉再重新添加）
然后运行：launchctl kickstart -k $DOMAIN/$LABEL
EOF
