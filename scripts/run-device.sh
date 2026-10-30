#!/bin/zsh
# 语账 · 真机安装与验证（Personal Team 免费账号路径，无需 TestFlight）
#
# 用法：
#   ./scripts/run-device.sh                    # 自动探测设备与团队
#   YZ_TEAM_ID=XXXXXXXXXX ./scripts/run-device.sh   # 指定团队
#   YZ_DEVICE_UDID=0000...  ./scripts/run-device.sh # 指定设备
#   YZ_RELEASE=1 ./scripts/run-device.sh       # Release 构建（测性能用这个）
#
# 三个前置条件（缺哪个脚本会明确告诉你）：
#   1. iPhone 开启「开发者模式」：设置 → 隐私与安全性 → 开发者模式 → 打开 → 重启
#   2. 数据线连接并在手机上点「信任此电脑」
#   3. Xcode 登录 Apple ID：Xcode → Settings → Accounts → 登录（免费 Personal Team 即可）
#
# Personal Team 限制：签名 7 天过期（到期重跑本脚本）、同时最多 3 个 App。

set -euo pipefail
cd "$(dirname "$0")/.."

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; NC='\033[0m'
step() { echo "\n${GREEN}==>${NC} $1"; }
ok()   { echo "${GREEN}✓${NC} $1"; }
warn() { echo "${YELLOW}!${NC} $1"; }
fail() { echo "${RED}✗ $1${NC}"; }

# xcodegen 解析：PATH → 工程内置 .tools/xcodegen/bin（见 docs/29）
XCODEGEN="${XCODEGEN:-$(command -v xcodegen || true)}"
if [[ -z "$XCODEGEN" && -x ".tools/xcodegen/bin/xcodegen" ]]; then
  XCODEGEN=".tools/xcodegen/bin/xcodegen"
fi
[[ -n "$XCODEGEN" ]] || fail "未找到 xcodegen（brew install xcodegen，或放到 .tools/xcodegen/bin/xcodegen）"

# ---------- 1. 找设备 ----------
step "探测真机"
DEVICE_UDID="${YZ_DEVICE_UDID:-}"
if [[ -z "$DEVICE_UDID" ]]; then
  DEVICE_UDID=$(xcrun devicectl list devices 2>/dev/null \
    | awk '/available|connected/ && !/simulated/ {print $3}' | head -1 || true)
fi
if [[ -z "$DEVICE_UDID" ]]; then
  fail "没有发现真机。请：1) 数据线连接 iPhone  2) 手机上点「信任此电脑」"
  exit 1
fi
ok "设备 $DEVICE_UDID"

# ---------- 2. 找团队 ----------
step "探测签名团队"
TEAM_ID="${YZ_TEAM_ID:-}"
# 来源 2：Xcode 里选过 Team 后，会写进工程文件（最可靠的可读来源）
if [[ -z "$TEAM_ID" && -f App/yuzhang.xcodeproj/project.pbxproj ]]; then
  TEAM_ID=$(grep -oE 'DEVELOPMENT_TEAM = [A-Z0-9]{10}' App/yuzhang.xcodeproj/project.pbxproj \
    | head -1 | awk '{print $3}' || true)
  [[ -n "$TEAM_ID" ]] && ok "团队 $TEAM_ID（读自工程文件；已记入 project.yml，后续生成不会丢）"
fi
# 来源 3：Xcode 偏好（部分版本写在这里）
if [[ -z "$TEAM_ID" ]]; then
  TEAM_ID=$(defaults read com.apple.dt.Xcode 2>/dev/null \
    | grep -oE '[A-Z0-9]{10}" *= *\{' | head -1 | tr -d '" ={' || true)
fi
# 读到的团队写回 project.yml，避免每次 xcodegen 生成后丢失
if [[ -n "${TEAM_ID:-}" && -f App/project.yml ]]; then
  if ! grep -q "DEVELOPMENT_TEAM" App/project.yml; then
    python3 - "$TEAM_ID" <<'PY'
import sys
team = sys.argv[1]
path = "App/project.yml"
s = open(path).read()
if "DEVELOPMENT_TEAM" not in s:
    # 注入到**所有** target 的 settings.base（主 App + 小组件扩展——
    # 平行会话加入 yuzhangWidget 后，只注主 target 会让扩展报
    # "No profiles for com.yuzhang.app.widget"，整机构建失败）。
    s = s.replace("""    settings:
      base:""", f"""    settings:
      base:
        # 由 scripts/run-device.sh 自动写入（真机安装用）
        DEVELOPMENT_TEAM: {team}
        CODE_SIGN_STYLE: Automatic""")
    open(path, "w").write(s)
PY
  fi
fi
if [[ -z "$TEAM_ID" ]]; then
  warn "在 Xcode 里还没登录 Apple ID（或未选择团队），这一步无法用命令行代替。"
  echo "  1. 打开 Xcode → Settings（⌘,）→ Accounts 标签"
  echo "  2. 点左下角 ⊕ → Apple ID → 登录（免费账号即可，无需付费）"
  echo "  3. 登录后左侧选中你的 Apple ID，右侧会列出 Team，形如"
  echo "     「Personal Team (ABCDE12345)」——括号里 10 位就是 Team ID"
  echo "  4. 然后重跑：YZ_TEAM_ID=ABCDE12345 ./scripts/run-device.sh"
  echo ""
  echo "  另外请在 iPhone 上保持解锁（首次连接需要装载开发镜像，锁屏会失败）。"
  exit 1
fi
ok "团队 $TEAM_ID"

# ---------- 3. 生成工程（带上签名设置）----------
# YZ_SKIP_WIDGET=1：临时摘掉小组件扩展（它的 profile 需要账号在线生成；
# 账号会话不可用时真机验证 App 本体不该被挡）。默认不摘。
if [[ "${YZ_SKIP_WIDGET:-0}" == "1" ]]; then
  python3 - <<'PYEOF'
# 行级替换，不做精确文本匹配——此前的 s.replace("yuzhang: all\\n        yuzhangWidget: all")
# 在 scheme 段插入注释行后就静默失配，widget scheme 没被摘掉，构建照样红
# （2026-10-31 实测）。按"剥掉行首空白后整行等于"判定，注释行/空行插在中间都不影响。
path = "App/project.yml"
lines = open(path).read().split("\n")
out = []
skip_embed_next = False
hit_dep = hit_scheme = False
for line in lines:
    stripped = line.strip()
    if skip_embed_next and stripped == "embed: true":
        out.append("# " + line)
        skip_embed_next = False
        continue
    if stripped == "- target: yuzhangWidget":
        out.append("# " + line)
        skip_embed_next = True
        hit_dep = True
        continue
    if stripped == "yuzhangWidget: all":
        out.append("# " + line + "   # YZ_SKIP_WIDGET")
        hit_scheme = True
        continue
    out.append(line)
open(path, "w").write("\n".join(out))
assert hit_dep and hit_scheme, f"YZ_SKIP_WIDGET 替换未命中：dependencies={hit_dep} scheme={hit_scheme}（project.yml 结构变了，脚本要跟着改）"
PYEOF
fi
step "生成 Xcode 工程"
(cd App && "$XCODEGEN" generate >/dev/null)
ok "工程已生成"

# ---------- 4. 构建 ----------
CONFIG="${YZ_CONFIG:-Debug}"
[[ "${YZ_RELEASE:-0}" == "1" ]] && CONFIG="Release"
step "构建（$CONFIG，自动签名 + 自动生成描述文件）"
if ! (cd App && xcodebuild -project yuzhang.xcodeproj -scheme yuzhang \
        -destination "id=$DEVICE_UDID" -configuration "$CONFIG" \
        -allowProvisioningUpdates \
        CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$TEAM_ID" \
        build > /tmp/yz_device_build.log 2>&1); then
  grep -iE "error:|Developer Mode|requires a development team|no signing certificate|no profiles" /tmp/yz_device_build.log | head -8
  if grep -q "Developer Mode disabled" /tmp/yz_device_build.log; then
    fail "iPhone 未开启开发者模式：设置 → 隐私与安全性 → 开发者模式 → 打开 → 重启手机"
  fi
  fail "构建失败，完整日志：/tmp/yz_device_build.log"
  exit 1
fi
ok "构建成功"

APP_PATH=$(grep -m1 "BUILT_PRODUCTS_DIR" /tmp/yz_device_build.log 2>/dev/null | sed 's/.*= //' || true)
if [[ -z "$APP_PATH" ]]; then
  APP_PATH=$(cd App && xcodebuild -project yuzhang.xcodeproj -scheme yuzhang -configuration "$CONFIG" -showBuildSettings 2>/dev/null \
    | awk -F' = ' '/ BUILT_PRODUCTS_DIR/ {print $2; exit}')
fi
BUNDLE="$APP_PATH/yuzhang.app"
[[ -d "$BUNDLE" ]] || { fail "找不到产物：$BUNDLE"; exit 1; }

# ---------- 5. 安装 + 启动 ----------
step "安装到设备"
# 为什么要重试：`devicectl ... install` 会偶发 `IXRemoteErrorDomain error 6 (Connection interrupted)`，
# 而**紧接着重试就成功**（实测：首次失败、原样重跑即装上，设备侧 Developer Mode 与配对都正常）。
# 这类瞬时 CoreDevice 掉线不该让用户以为是自己没配对好——所以自动重试一次再报错。
install_app() {
  xcrun devicectl device install app --device "$DEVICE_UDID" "$BUNDLE" 2>&1 | tail -12
}
if ! install_app | tee /tmp/yz_device_install.log | grep -q "App installed"; then
  warn "首次安装失败，重试一次（CoreDevice 偶发掉线是已知现象）…"
  sleep 2
  if ! install_app | tee /tmp/yz_device_install.log | grep -q "App installed"; then
    fail "安装失败，完整输出：/tmp/yz_device_install.log"
    echo "  常见原因（按概率）："
    echo "   1) iPhone 锁屏了 —— 解锁并保持亮屏，然后重跑本脚本"
    echo "   2) 数据线接触不良 —— 换线/换口，确认手机上仍显示「已信任此电脑」"
    echo "   3) 设备侧信任被重置 —— 设置 → 通用 → VPN与设备管理 → 信任你的开发者证书"
    exit 1
  fi
fi
ok "已安装"
step "启动"
xcrun devicectl device process launch --device "$DEVICE_UDID" com.yuzhang.app | tail -2

echo "\n${GREEN}完成${NC}。装到手机上后请按 docs/17-device-verification.md 逐项验证。"
