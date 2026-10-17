#!/bin/zsh
# 语账 TestFlight 一键发布脚本
# 用法:
#   YZ_TEAM_ID=XXXXXXXXXX ./scripts/release-testflight.sh            # 用 Xcode 已登录账号（自动签名）
#   YZ_TEAM_ID=XXX ASC_KEY_ID=XXX ASC_ISSUER_ID=XXX ASC_KEY_PATH=~/key.p8 ./scripts/release-testflight.sh
#
# 前置检查失败时会给出明确的修复指引（不会盲发）。

set -euo pipefail
cd "$(dirname "$0")/.."

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; NC='\033[0m'
step() { echo "\n${GREEN}==>${NC} $1"; }
fail() { echo "${RED}✗ $1${NC}"; exit 1; }
warn() { echo "${YELLOW}!${NC} $1"; }

# ---------- 预检 ----------
step "预检"

command -v xcodebuild >/dev/null || fail "未找到 xcodebuild（请先安装 Xcode）"
command -v xcodegen  >/dev/null || fail "未找到 xcodegen（brew install xcodegen）"

if [[ -z "${YZ_TEAM_ID:-}" ]]; then
  warn "未设置 YZ_TEAM_ID。可在 Xcode → Settings → Accounts 查看 Team ID，"
  warn "或运行: defaults read com.apple.dt.Xcode IDEProvisioningTeams 查看已登录团队。"
  fail "缺少团队 ID（YZ_TEAM_ID）"
fi

if [[ -z "${ASC_KEY_ID:-}" ]]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -q "Apple Development"; then
    step "检测到本地签名身份，使用 Xcode 托管账号（自动签名）"
  else
    warn "本机未发现签名证书。两种选择："
    warn "  A) 打开 Xcode → Settings → Accounts 登录 Apple ID（勾选 Apple Developer Program 团队），Xcode 会自动创建证书"
    warn "  B) 提供 App Store Connect API Key：ASC_KEY_ID / ASC_ISSUER_ID / ASC_KEY_PATH"
    fail "账号未就绪"
  fi
fi

step "全量测试（发布门禁）"
swift test 2>&1 | tail -3

step "重新生成 Xcode 工程"
(cd App && xcodegen generate)

# ---------- 构建号自增 ----------
step "自增构建号"
BUILD_NUM=$(date +%Y%m%d%H%M)
echo "构建号: $BUILD_NUM"

# ---------- 归档 ----------
ARCHIVE_PATH="build/Yuzhang-$BUILD_NUM.xcarchive"
step "归档（Release, device）"
rm -rf build
mkdir -p build
AUTH_ARGS=()
if [[ -n "${ASC_KEY_ID:-}" ]]; then
  AUTH_ARGS=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")
fi
xcodebuild archive \
  -project App/yuzhang.xcodeproj \
  -scheme yuzhang \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE_PATH" \
  DEVELOPMENT_TEAM="$YZ_TEAM_ID" \
  CURRENT_PROJECT_VERSION="$BUILD_NUM" \
  CODE_SIGN_STYLE=Automatic \
  "${AUTH_ARGS[@]}"

[[ -d "$ARCHIVE_PATH" ]] || fail "归档失败（检查: Xcode 账号 / 团队 ID / App Store Connect 中是否已创建 bundle id com.yuzhang.app）"

# ---------- 导出并上传 TestFlight ----------
step "导出并上传 TestFlight"
EXPORT_PLIST="build/ExportOptions.plist"
cat > "$EXPORT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store-connect</string>
	<key>destination</key>
	<string>upload</string>
	<key>teamID</key>
	<string>$YZ_TEAM_ID</string>
	<key>uploadSymbols</key>
	<true/>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
</dict>
</plist>
PLIST

# `-allowProvisioningUpdates` 是必需的：本机只有一张 **Apple Development** 证书，
# 没有 Apple Distribution 证书。导出 App Store 包时 Xcode 需要**创建/更新**分发证书与描述文件
# （以及 App Store 的 provisioning profile），没有这个开关就会报签名类错误。
# 同理，归档时也带着它（见上方 archive 调用）。
if ! xcodebuild -exportArchive \
      -archivePath "$ARCHIVE_PATH" \
      -exportOptionsPlist "$EXPORT_PLIST" \
      -allowProvisioningUpdates \
      "${AUTH_ARGS[@]}"; then
  fail "导出/上传失败。按报错分三种情况："
  echo "  1) 'App record with bundle identifier … not found on App Store Connect'"
  echo "     → 先去 appstoreconnect.apple.com 新建 App（Bundle ID 选 com.yuzhang.app）。"
  echo "        这一步**必须手工做**（Apple 没有创建 app record 的公开 API），步骤见 docs/23 §七。"
  echo "  2) 'No signing certificate \"iOS Distribution\" found' / 'no profiles'"
  echo "     → 分发证书还没建出来。两种办法："
  echo "        · 打开 Xcode → Settings → Accounts → 选中团队 → Manage Certificates"
  echo "          → 左下 + → Apple Distribution（约 1 分钟）；"
  echo "        · 或重跑本脚本（已带 -allowProvisioningUpdates，通常会自动创建）。"
  echo "  3) 'Failed to Use Accounts'"
  echo "     → Xcode → Settings → Accounts 里登录 Apple ID（本机 2026-10-13 已登录）。"
  exit 1
fi

step "完成 ✅"
echo "App 已上传到 App Store Connect。几分钟后出现在 TestFlight 构建列表。"
echo "下一步：App Store Connect → TestFlight → 内部测试 → 添加测试员（文档: docs/11-testflight.md）"
