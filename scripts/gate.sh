#!/usr/bin/env bash
# 可信门禁：**任何一步失败就失败**。
#
# 为什么需要脚本：此前我用 `grep -c 'error: -['` 统计失败数——
# **编译失败时那个计数是 0**，于是"构建挂了"被误报成"全绿"。
# 数失败行不等于验证，必须看**退出码**。
#
# 2026-10-20 加固（三处，都是"看起来绿、其实没验"的形态）：
#   1. **假绿**：`Executed 0 tests, with 0 failures` 会一路打印"门禁通过"。
#      → 现在硬断言"真的跑了 ≥$YZ_MIN_TESTS 条用例，且失败数为 0"；
#   2. **假红**：`swift test | grep … | tail -3` 在输出格式变化、grep 不匹配时返回 1，
#      全绿也报失败。→ 现在先落日志、判退出码，再解析（解析不出来算**失败**，不算绿）；
#   3. **只绿代码、不绿产物**：设置改了但没进包（版本号/主语言/设备族）不会被发现。
#      → 现在构建完直接读产物的 Info.plist 做断言。
set -euo pipefail
cd "$(dirname "$0")/.."

LOG_DIR="${TMPDIR:-/tmp}/yz-gate-$$"
mkdir -p "$LOG_DIR"
trap 'rm -rf "$LOG_DIR"' EXIT

# 用例数下限：只增不减的护栏（当前 1400+；空跑/被 filter 缩小会立刻红）。
MIN_TESTS="${YZ_MIN_TESTS:-1300}"

step() { printf '\n== %s ==\n' "$1"; }
fail() { printf '✗ %s\n' "$1"; exit 1; }

# ---------- 构建 ----------
step "构建"
if ! swift build > "$LOG_DIR/build.log" 2>&1; then
  grep -E "error:" "$LOG_DIR/build.log" | tail -20
  fail "构建失败"
fi
tail -1 "$LOG_DIR/build.log"

# ---------- 测试 ----------
step "测试"
if ! swift test > "$LOG_DIR/test.log" 2>&1; then
  grep -E "error: -\[|Executed [0-9]+ tests, with [1-9]" "$LOG_DIR/test.log" | tail -20
  fail "测试失败（见上）"
fi

# 每个 bundle 的 "All tests" 汇总行后面跟着它的用例数；求和得到总数（不会重复计数）。
executed=$(grep -A2 "Test Suite 'All tests' passed" "$LOG_DIR/test.log" \
  | grep -oE "Executed [0-9]+ tests" | grep -oE "[0-9]+" | awk '{s+=$1} END {print s+0}')
failures=$(grep -oE "with [0-9]+ failures" "$LOG_DIR/test.log" | grep -oE "[0-9]+" | sort -n | tail -1)

[[ "${executed:-0}" -gt 0 ]] || {
  tail -20 "$LOG_DIR/test.log"
  fail "解析不到用例数（输出格式变了？）——解析失败不等于通过"
}
[[ "${failures:-1}" == "0" ]] || fail "有 ${failures} 个失败"
[[ "$executed" -ge "$MIN_TESTS" ]] || {
  fail "只执行了 $executed 条用例（期望 ≥ $MIN_TESTS）——空跑不算绿"
}
echo "用例 $executed 条，失败 0"

# ---------- App（模拟器）----------
step "App（模拟器）"
DD=".build/gate-dd"
if ! xcodebuild -project App/yuzhang.xcodeproj -scheme yuzhang -sdk iphonesimulator \
    -destination 'generic/platform=iOS Simulator' -configuration Debug \
    -derivedDataPath "$DD" \
    build CODE_SIGNING_ALLOWED=NO > "$LOG_DIR/app.log" 2>&1; then
  grep -E "error:|BUILD FAILED" "$LOG_DIR/app.log" | tail -20
  fail "App 构建失败"
fi
grep -E "BUILD SUCCEEDED" "$LOG_DIR/app.log" | tail -1

# ---------- 产物断言（设置必须真的进了包）----------
step "产物断言"
APP="$DD/Build/Products/Debug-iphonesimulator/yuzhang.app"
[[ -d "$APP" ]] || fail "找不到产物：$APP"
plist="$APP/Info.plist"

plist_get() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null || echo ""; }

region=$(plist_get CFBundleDevelopmentRegion)
[[ "$region" == "zh-Hans" ]] || fail "主语言是 '$region'，期望 zh-Hans（界面全中文，这一项错了 App Store 会判错主语言）"

family=$(plist_get "UIDeviceFamily:0")
[[ "$family" == "1" ]] || fail "UIDeviceFamily[0] 是 '$family'，期望 1（v1.0 只做 iPhone；iPad 声明与竖屏实现不匹配）"

version=$(plist_get CFBundleShortVersionString)
[[ "$version" == "$(grep -E '^ *MARKETING_VERSION' App/project.yml | head -1 | sed -E 's/.*"([^"]*)".*/\1/')" ]] \
  || fail "包内版本是 '$version'，与 project.yml 的 MARKETING_VERSION 不一致（版本没走构建设置？）"

[[ -f "$APP/PrivacyInfo.xcprivacy" ]] || fail "隐私清单没随包分发"

echo "主语言 $region / 设备族 iPhone($family) / 版本 $version / 隐私清单已随包"

echo
echo "== 门禁通过 =="
