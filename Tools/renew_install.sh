#!/usr/bin/env bash
# 免费 Apple ID 的签名描述文件只有 7 天。到期后 iPhone 上的 MFX 打不开（图标变灰 /
# 「无法验证 App」）。这个脚本重新签名并覆盖安装，走的就是 Xcode ⌘R 那条路，
# 只是不用开图形界面。
#
# 用法：
#   Tools/renew_install.sh              # 自动挑当前连着的 iPhone
#   Tools/renew_install.sh <UDID>       # 指定设备
#
# 前提：
#   - Xcode → Settings → Accounts 里已登录 Apple ID（免费个人账号即可；账号掉了会报
#     "No Accounts"，得先加回去）
#   - iPhone 用线连着、已信任本机、开发者模式已开、亮屏解锁（安装时设备要解锁）
#
# 数据：覆盖安装保留 bundle id 与 Team，Documents/sessions/ 里的历史会话不丢。
set -euo pipefail
cd "$(dirname "$0")/.."

PROJECT="MFXApp.xcodeproj"
SCHEME="MFXApp"
DD="${MFX_DERIVED_DATA:-/tmp/mfx-dd}"
LOG="$DD/build.log"

# ---- 1. 设备 ----
UDID="${1:-}"
if [ -z "$UDID" ]; then
  UDID=$(xcrun devicectl list devices 2>/dev/null \
    | grep -E 'connected.*physical' \
    | grep -oE '[0-9A-F]{8}-[0-9A-F]{12,16}' | head -1 || true)
fi
if [ -z "$UDID" ]; then
  echo "✗ 没找到已连接的真机。检查：线是不是充电线、是否点了「信任」、开发者模式是否打开。" >&2
  xcrun devicectl list devices 2>&1 | sed 's/^/  /' >&2
  exit 1
fi
echo "→ 设备 $UDID"

# ---- 2. Team（取自本机 Apple Development 证书的 OU 字段）----
TEAM="${DEVELOPMENT_TEAM:-}"
if [ -z "$TEAM" ]; then
  TEAM=$(security find-certificate -c "Apple Development" -p 2>/dev/null \
    | openssl x509 -noout -subject 2>/dev/null \
    | sed -n 's/.*OU=\([A-Z0-9]*\).*/\1/p' || true)
fi
if [ -z "$TEAM" ]; then
  echo "✗ 本机没有 Apple Development 证书。先在 Xcode → Settings → Accounts 登录 Apple ID，" \
       "再到工程的 Signing & Capabilities 选一次 Team。" >&2
  exit 1
fi
echo "→ Team $TEAM"

# ---- 3. 构建（-allowProvisioningUpdates 会顺带换一张新的 7 天描述文件）----
mkdir -p "$DD"
echo "→ 构建中（首次或改代码后约 1–2 分钟）…"
if ! xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Debug \
      -destination "id=$UDID" -derivedDataPath "$DD" \
      -allowProvisioningUpdates DEVELOPMENT_TEAM="$TEAM" build > "$LOG" 2>&1; then
  echo "✗ 构建失败，日志：$LOG" >&2
  if grep -q "No Accounts" "$LOG"; then
    echo "  原因：Xcode 里没有可用的 Apple ID 账号。打开 Xcode → Settings → Accounts → + → 登录 Apple ID，再跑一次。" >&2
  elif grep -q "No profiles for" "$LOG"; then
    echo "  原因：Portal 没给新描述文件。确认登录的是同一个 Apple ID、网络正常；bundle id 被占用时换一个唯一的。" >&2
  elif grep -q "requires a development team" "$LOG"; then
    echo "  原因：没传 Team。用 DEVELOPMENT_TEAM=$TEAM Tools/renew_install.sh 重跑。" >&2
  fi
  tail -15 "$LOG" | sed 's/^/  /' >&2
  exit 1
fi

APP="$DD/Build/Products/Debug-iphoneos/MFX.app"
[ -d "$APP" ] || { echo "✗ 构建成功但没找到 $APP" >&2; exit 1; }

# ---- 4. 安装 ----
echo "→ 安装到设备…"
xcrun devicectl device install app --device "$UDID" "$APP"

# ---- 5. 报告新的到期时间 ----
EXP=$(security cms -D -i "$APP/embedded.mobileprovision" 2>/dev/null \
  | plutil -extract ExpirationDate raw -o - - 2>/dev/null || true)
echo "✓ 装好了。描述文件到期：${EXP:-未知}（免费账号固定 7 天，到期再跑一次本脚本）"
echo "  若首启提示「不受信任的开发者」：iPhone → 设置 → 通用 → VPN 与设备管理 → 信任该 Apple ID。"