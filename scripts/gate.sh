#!/usr/bin/env bash
# 可信门禁：**任何一步失败就失败**。
#
# 为什么需要脚本：此前我用 `grep -c 'error: -['` 统计失败数——
# **编译失败时那个计数是 0**，于是"构建挂了"被误报成"全绿"。
# 数失败行不等于验证，必须看**退出码**。
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== 构建 =="
swift build 2>&1 | tail -3

echo "== 测试 =="
# swift test 的退出码已经覆盖"编译失败"与"用例失败"两种情况，直接信它
swift test 2>&1 | grep -E "^Test Suite 'All tests'|Executed [0-9]+ tests, with .* failures" | tail -3

echo "== App（模拟器）=="
xcodebuild -project App/yuzhang.xcodeproj -scheme yuzhang -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' -configuration Debug \
  build CODE_SIGNING_ALLOWED=NO 2>&1 | grep -E "BUILD SUCCEEDED|BUILD FAILED|error:" | tail -3

echo "== 门禁通过 =="
