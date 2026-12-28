#!/bin/bash
# 从连着电脑的 iPhone 上，把 MFX app 的 sessions/ 拉到本机。
# AI（或人）直接读这个目录即可，不需要在手机上点导出。
#
#   用法:  ./pull_sessions.sh [设备 UDID] [目标目录]
#   默认:  自动找第一台 connected 的真机；目标 ~/Documents/mfx-pull
set -euo pipefail

DEV="${1:-}"
DEST="${2:-$HOME/Documents/mfx-pull}"
BUNDLE="com.mfx.velocityapp"

if [ -z "$DEV" ]; then
  DEV=$(xcrun devicectl list devices 2>/dev/null \
        | grep -E 'connected.*physical' \
        | grep -oE '[0-9A-F]{8}-[0-9A-F]{16}' \
        | head -1)
fi
if [ -z "$DEV" ]; then
  echo "没找到连着的 iPhone（要先插线、信任这台电脑）" >&2
  exit 1
fi

mkdir -p "$DEST"
echo "device: $DEV"
echo "dest:   $DEST"

xcrun devicectl device copy from \
  --device "$DEV" \
  --domain-type appDataContainer \
  --domain-identifier "$BUNDLE" \
  --source Documents/sessions \
  --destination "$DEST" >/dev/null

# 最新的三个 session 打出来，方便一眼看有没有刚录的那条
ls -lat "$DEST" | head -8
echo
echo "最新 JSON:"
ls -t "$DEST"/*.json 2>/dev/null | head -1