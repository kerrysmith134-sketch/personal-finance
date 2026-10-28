#!/usr/bin/env bash
# 发布产物断言：在**上传之前**检查"设置真的进了包"，以及"不该进包的东西没进包"。
#
# 用法：
#   ./scripts/assert-release-config.sh <path/to/yuzhang.app>
#   （release-testflight.sh 归档后会自动调用它）
#
# 为什么需要：这些检查每一条都对应过一次真实踩坑——
#   · 版本号硬编码 → 构建号自增失效 → 第二次上传被 ITMS-4238 拒；
#   · 主语言落成 en → App Store 判错主语言；
#   · 设备族含 iPad 但只有竖屏 → iOS 27 起被强制缩放（TN3192）；
#   · 开发用的 .storekit / 调试配置混进安装包。
# 它们全都是"构建成功、上传才炸"或"审核才退回"的类型，所以必须在本地拦住。
set -euo pipefail
cd "$(dirname "$0")/.."

APP="${1:-}"
[[ -n "$APP" && -d "$APP" ]] || { echo "用法: $0 <yuzhang.app 路径>"; exit 2; }
PLIST="$APP/Info.plist"
[[ -f "$PLIST" ]] || { echo "✗ 找不到 Info.plist：$PLIST"; exit 1; }

BUNDLE_ID_EXPECTED="com.yuzhang.app"
fail() { echo "✗ $1"; exit 1; }
get() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null || echo ""; }

echo "检查 $APP"

# ---------- 1. 身份 ----------
[[ "$(get CFBundleIdentifier)" == "$BUNDLE_ID_EXPECTED" ]] \
  || fail "CFBundleIdentifier 是 '$(get CFBundleIdentifier)'，期望 $BUNDLE_ID_EXPECTED"

# ---------- 2. 版本：必须来自构建设置 ----------
version=$(get CFBundleShortVersionString)
build=$(get CFBundleVersion)
[[ -n "$version" && -n "$build" ]] || fail "版本号为空（Info.plist 没走 \$(MARKETING_VERSION)/\$(CURRENT_PROJECT_VERSION)？）"
[[ "$version" != *'$('* ]] || fail "版本号里残留了未展开的构建设置：$version"
[[ "$build" != *'$('* ]] || fail "构建号里残留了未展开的构建设置：$build"
echo "  版本 $version ($build)"

# ---------- 3. 主语言 / 本地化 ----------
[[ "$(get CFBundleDevelopmentRegion)" == "zh-Hans" ]] \
  || fail "CFBundleDevelopmentRegion 是 '$(get CFBundleDevelopmentRegion)'，期望 zh-Hans（界面全中文）"

# ---------- 4. 设备族：v1.0 只做 iPhone ----------
family=$(get "UIDeviceFamily:0" || true)
[[ "$family" == "1" ]] || fail "UIDeviceFamily[0] 是 '$family'，期望 1"
[[ "$(get "UIDeviceFamily:1")" == "" ]] || fail "包内仍声明了第二设备族（iPad）；v1.0 只做 iPhone"

# ---------- 5. 隐私清单随包 ----------
[[ -f "$APP/PrivacyInfo.xcprivacy" ]] || fail "PrivacyInfo.xcprivacy 没有随包分发（App Store 会校验）"

# ---------- 6. 开发期产物不许进包 ----------
# 注意：`build-for-testing` 会把测试 bundle 嵌进 App 的 PlugIns/（里面有 .storekit），
# 那是**测试产物**、不会进发布归档。只检查 App 自身的内容，别把测试包算进来。
# -print -quit：find 自己停，无管道——管道 + head/grep -q 在 pipefail 下会被 SIGPIPE 炸掉
storekit_hits=$(find "$APP" -name "*.storekit" -not -path "*/PlugIns/*" -not -path "*.xctest/*" -print -quit 2>/dev/null)
if [[ -n "$storekit_hits" ]]; then
  fail "安装包里混入了 .storekit（开发期商品模拟配置，不能随包分发）"
fi
xcprivacy_hits=$(find "$APP" -name "*.xcprivacy" -not -name "PrivacyInfo.xcprivacy" -not -path "*/PlugIns/*" -not -path "*.xctest/*" -print -quit 2>/dev/null)
if [[ -n "$xcprivacy_hits" ]]; then
  fail "安装包里有多余的隐私清单文件"
fi

# ---------- 6.5 小组件扩展：必须在包里、且是 WidgetKit 类型 ----------
# 这一条对应"扩展目标建成但没被嵌入"或"Info.plist 缺键导致安装被判无效"两类坑：
# 构建成功、真机/模拟器安装才知道坏——等到那时已经太晚。
WIDGET="$APP/PlugIns/yuzhangWidget.appex"
[[ -d "$WIDGET" ]] || fail "小组件扩展没有随包嵌入（缺 PlugIns/yuzhangWidget.appex）"
WIDGET_PLIST="$WIDGET/Info.plist"
[[ -f "$WIDGET_PLIST" ]] || fail "小组件扩展缺 Info.plist"
widget_point=$(/usr/libexec/PlistBuddy -c "Print :NSExtension:NSExtensionPointIdentifier" "$WIDGET_PLIST" 2>/dev/null || echo "")
[[ "$widget_point" == "com.apple.widgetkit-extension" ]] \
  || fail "小组件扩展类型是 '$widget_point'，期望 com.apple.widgetkit-extension"
widget_pkg=$(/usr/libexec/PlistBuddy -c "Print :CFBundlePackageType" "$WIDGET_PLIST" 2>/dev/null || echo "")
[[ "$widget_pkg" == "XPC!" ]] || fail "小组件扩展的 CFBundlePackageType 是 '$widget_pkg'，期望 XPC!"
widget_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$WIDGET_PLIST" 2>/dev/null || echo "")
[[ "$widget_id" == "com.yuzhang.app.widget" ]] \
  || fail "小组件扩展 bundle id 是 '$widget_id'，期望 com.yuzhang.app.widget"
echo "  小组件扩展：$widget_id"

# ---------- 7. 图标 ----------
ls "$APP"/AppIcon*.png >/dev/null 2>&1 || fail "包内没有 AppIcon 切片（Asset Catalog 没编进去？）"

# ---------- 8. 不许出现的 Info.plist 键 ----------
if /usr/libexec/PlistBuddy -c "Print :UIRequiresFullScreen" "$PLIST" >/dev/null 2>&1; then
  fail "包内出现 UIRequiresFullScreen（iOS 27 起不豁免缩放，且会挡住「支持全部方向」的迁移）"
fi
if /usr/libexec/PlistBuddy -c "Print :NSAppTransportSecurity:NSAllowsArbitraryLoads" "$PLIST" 2>/dev/null | grep -qi true; then
  fail "出现 ATS 例外 NSAllowsArbitraryLoads（会被审核追问，且与「仅系统 HTTPS」的出口合规声明冲突）"
fi

# ---------- 9. 出口合规声明 ----------
if ! /usr/libexec/PlistBuddy -c "Print :ITSAppUsesNonExemptEncryption" "$PLIST" >/dev/null 2>&1; then
  echo "  ! 缺少 ITSAppUsesNonExemptEncryption（每次上传都会被问一次出口合规）"
fi

# ---------- 10. 签名（只在已签名时检查）----------
if codesign -dv "$APP" >/dev/null 2>&1; then
  ent=$(codesign -d --entitlements - "$APP" 2>/dev/null || true)
  if grep -q "get-task-allow" <<<"$ent"; then
    echo "  ! 当前是**开发签名**（get-task-allow=true）：能装真机，但不能上传 App Store"
    echo "    → 归档导出时必须用 Apple Distribution 证书（见 docs/29 §6）"
  fi
  # 先收全输出再解析：awk 的 exit 会让 codesign 吃 SIGPIPE，pipefail 下=141（归档必已签名，必触发）
  codesign_out=$(codesign -dv --verbose=4 "$APP" 2>&1 || true)
  authority=$(printf '%s\n' "$codesign_out" | awk -F'=' '/^Authority/{print $2; exit}')
  echo "  签名：${authority:-未签名}"
else
  echo "  ! 未签名（模拟器构建）：跳过签名检查"
fi

echo "✅ 产物断言通过"
