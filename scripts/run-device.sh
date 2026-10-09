#!/bin/zsh
# 语帐 · Personal Team 真机调试脚本（免费账号路径，无需 TestFlight）
# 用法: YZ_TEAM_ID=你的TeamID ./scripts/run-device.sh
#
# 限制提醒：Personal Team 签名 7 天过期，到期后重跑本脚本即可；
# 同时最多 3 个个人团队 App 安装在设备上。

set -euo pipefail
cd "$(dirname "$0")/.."

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; NC='\033[0m'
step() { echo "\n${GREEN}==>${NC} $1"; }
fail() { echo "${RED}✗ $1${NC}"; exit 1; }
warn() { echo "${YELLOW}!${NC} $1"; }

step "预检"
if [[ -z "${YZ_TEAM_ID:-}" ]]; then
  warn "未设置 YZ_TEAM_ID。查看方式：Xcode → Settings → Apple Accounts → 双击你的 Personal Team"
  warn "或运行: defaults read com.apple.dt.Xcode IDEProvisioningTeams"
  fail "缺少团队 ID"
fi

DEVICE_UDID="${YZ_DEVICE_UDID:-}"
if [[ -z "$DEVICE_UDID" ]]; then
  step "探测已连接的真机（请先用数据线连接 iPhone 并在设备上点『信任』）"
  DEVICE_UDID=$(xcrun devicectl list devices 2>/dev/null | awk '/physical/ {print $3}' | head -1 || true)
  if [[ -z "$DEVICE_UDID" ]]; then
    warn "未发现已配对真机。步骤："
    warn "  1. 数据线连接 iPhone → 手机上点『信任此电脑』"
    warn "  2. Xcode → Window → Devices and Simulators 确认设备出现"
    warn "  3. 手机：设置 → 隐私与安全性 → 开发者模式 → 打开并重启"
    fail "无可用设备"
  fi
fi
echo "设备: $DEVICE_UDID"

step "全量测试（门禁）"
swift test 2>&1 | tail -2

step "重新生成工程"
(cd App && xcodegen generate)

step "构建（Debug, device, 个人团队签名）"
xcodebuild build \
  -project App/yuzhang.xcodeproj \
  -scheme yuzhang \
  -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_UDID" \
  -derivedDataPath build/Derived \
  DEVELOPMENT_TEAM="$YZ_TEAM_ID" \
  CODE_SIGN_STYLE=Automatic \
  -allowProvisioningUpdates

APP_PATH="build/Derived/Build/Products/Debug-iphoneos/yuzhang.app"
[[ -d "$APP_PATH" ]] || fail "构建产物未找到: $APP_PATH"

step "安装到设备"
xcrun devicectl device install app --device "$DEVICE_UDID" "$APP_PATH"

step "完成 ✅ 请在手机上打开语帐"
echo "提示：个人团队签名 7 天后过期，重跑本脚本即可续签；首次运行如提示『不受信任的开发者』，"
echo "在手机 设置 → 通用 → VPN与设备管理 中信任你的开发者证书。"
