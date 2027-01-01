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
# --disable-swift-testing：项目只用 XCTest；CI runner 上 Swift Testing 入口进程会偶发
# "freed pointer was not the last allocation" + signal 6（与代码无关的工具链/runner 问题）。
if ! swift test --disable-swift-testing > "$LOG_DIR/test.log" 2>&1; then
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
# 用 build-for-testing 而不是 build：它会**同时编译挂在 App 上的测试 target**
# （StoreKit 端到端测试必须挂在 App 上，见 docs/29 §7）。只 build 的话，
# 测试代码坏掉了门禁也不会说话。
if ! xcodebuild build-for-testing -project App/yuzhang.xcodeproj -scheme yuzhang \
    -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -configuration Debug \
    -derivedDataPath "$DD" \
    CODE_SIGNING_ALLOWED=NO > "$LOG_DIR/app.log" 2>&1; then
  grep -E "error:|BUILD FAILED" "$LOG_DIR/app.log" | tail -20
  fail "App / 测试 target 构建失败"
fi
grep -E "TEST BUILD SUCCEEDED|BUILD SUCCEEDED" "$LOG_DIR/app.log" | tail -1

# ---------- 产物断言（设置必须真的进了包）----------
step "产物断言"
# 断言逻辑单独成脚本：发布归档后（真机包）跑的是**同一份**检查，
# 避免"门禁里一套、发布时另一套"——本项目最大的历史问题就是两套口径慢慢分叉。
APP="$DD/Build/Products/Debug-iphonesimulator/yuzhang.app"
./scripts/assert-release-config.sh "$APP"

# ---------- 可选：Release 构建（-O + 严格并发；Debug 过不代表 Release 过）----------
if [[ "${YZ_RELEASE:-0}" == "1" ]]; then
  step "Release 构建（可选）"
  RDD=".build/gate-release-dd"
  if ! xcodebuild -project App/yuzhang.xcodeproj -scheme yuzhang -sdk iphonesimulator \
      -destination 'generic/platform=iOS Simulator' -configuration Release \
      -derivedDataPath "$RDD" \
      build CODE_SIGNING_ALLOWED=NO > "$LOG_DIR/release.log" 2>&1; then
    grep -E "error:" "$LOG_DIR/release.log" | tail -20
    fail "Release 构建失败（Debug 通过不代表 Release 通过）"
  fi
  grep -E "BUILD SUCCEEDED" "$LOG_DIR/release.log" | tail -1
  ./scripts/assert-release-config.sh "$RDD/Build/Products/Release-iphonesimulator/yuzhang.app"
fi

# ---------- 可选：App 宿主测试（StoreKit 购买链路，需要模拟器运行时）----------
if [[ "${YZ_E2E:-0}" == "1" ]]; then
  step "App 宿主测试（StoreKit E2E）"
  # 优先已启动的设备：一台"状态可疑但列表里仍在"的设备会给出误导性的失败（docs/29 §7）。
  udid=$(xcrun simctl list devices available 2>/dev/null | awk -F'[()]' '/iPhone/ && /Booted/ {print $2; exit}')
  [[ -n "$udid" ]] || udid=$(xcrun simctl list devices available 2>/dev/null | awk -F'[()]' '/iPhone/ {print $2; exit}')
  [[ -n "$udid" ]] || fail "没有可用的 iPhone 模拟器（xcrun simctl list runtimes 看看运行时装了没）"
  xcrun simctl boot "$udid" >/dev/null 2>&1 || true
  e2e_run() {
    xcodebuild test -project App/yuzhang.xcodeproj -scheme yuzhang \
      -destination "id=$udid" -derivedDataPath "$DD" \
      -only-testing:yuzhangTests > "$1" 2>&1
  }
  if ! e2e_run "$LOG_DIR/e2e.log"; then
    # StoreKit 的**退款撤销传播偶发超过 20 秒**（实测 3 次；监听与查询都是对的：
    # observeUpdates 在 bootstrap 启动、currentEntitlement 每次向 StoreKit 重查、无缓存）。
    # 只在**唯一失败就是这条已知偶发**时重试一次——真失败（第二次还挂、或有别的用例挂）照常失败。
    total_failures=$(grep -acE "error: -\[" "$LOG_DIR/e2e.log")
    known_failures=$(grep -acE "error: -\[yuzhangTests\.StoreKitPurchaseE2ETests testRefundRevokesEntitlement\]" "$LOG_DIR/e2e.log")
    if [[ "${known_failures:-0}" -ge 1 ]] && [[ "${total_failures:-0}" -le "${known_failures:-0}" ]]; then
      echo "  第一次失败只含已知偶发（StoreKit 退款传播），重试一次…"
      sleep 3
      if ! e2e_run "$LOG_DIR/e2e-retry.log"; then
        grep -aE "error: -\[|Executed [0-9]+ tests" "$LOG_DIR/e2e-retry.log" | tail -20
        fail "App 宿主测试失败（重试后仍失败——不是偶发）"
      fi
      mv "$LOG_DIR/e2e-retry.log" "$LOG_DIR/e2e.log"
      echo "  重试通过（StoreKit 偶发已消化）"
    else
      grep -aE "error: -\[|Executed [0-9]+ tests" "$LOG_DIR/e2e.log" | tail -20
      fail "App 宿主测试失败"
    fi
  fi
  # 防空跑：Executed 0 tests 也是"成功"，但那等于没验
  executed_e2e=$(grep -aoE "Executed [0-9]+ tests" "$LOG_DIR/e2e.log" | grep -oE "[0-9]+" | sort -n | tail -1)
  [[ "${executed_e2e:-0}" -ge 1 ]] || fail "App 宿主测试执行了 0 条（空跑不算绿）"
  echo "App 宿主测试 $executed_e2e 条通过"
fi

echo
echo "== 门禁通过 =="
