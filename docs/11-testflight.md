# 11 · TestFlight 发布手册

> 本机现状（2026-10-09 探测）：Xcode 27 已装；**未登录开发者账号**（无签名证书/团队/API Key），
> 仅模拟器。以下三步完成后，`scripts/release-testflight.sh` 一条命令即可上传。

## 〇、当前账号是 Personal Team？先看这里

**Personal Team（免费）无法使用 TestFlight 与 App Store**——这是 Apple 的硬限制，不是配置问题。
但真机联调几乎不受影响：

| 能力 | Personal Team | 说明 |
|---|---|---|
| 真机安装调试 | ✅ | `scripts/run-device.sh` 一键装（签名 7 天到期，重跑续签） |
| 语音 / 本地通知 / Siri / 端侧 AI / 账单导入 | ✅ | 联调清单 8 项中 7 项今天可测 |
| 周报推送 / 主动通知 | ✅ | 用的是**本地**通知（UNUserNotificationCenter），个人团队可用 |
| TestFlight / App Store / CloudKit / 远程推送 | ❌ | 需升级 Apple Developer Program（$99/年，通常 1-3 天审核） |

**两条路径**：
- **A（今天）**：`YZ_TEAM_ID=你的TeamID ./scripts/run-device.sh` → 真机跑起来 → 按 §四 清单联调
- **B（决策后）**：加入 Apple Developer Program → 回到本文档 §一 → TestFlight 一键上传

## 一、一次性准备（约 15 分钟）

### 1. 登录开发者账号
Xcode → Settings → Accounts → **+** → 登录 Apple ID（需已加入 Apple Developer Program）
→ 选中团队，双击确认 **Team ID**（10 位，如 AB12CD34EF）。

验证：
```bash
defaults read com.apple.dt.Xcode IDEProvisioningTeams
```

### 2. App Store Connect 创建 App 记录
[appstoreconnect.apple.com](https://appstoreconnect.apple.com) → 我的 App → **+** 新建 App：
- 平台 iOS ｜ 名称 **语账**（若被占用，先用备选名，`docs/07` §1 有商标检查清单）
- 主要语言：简体中文
- Bundle ID：`com.yuzhang.app`（若被占用，改 `project.yml` 的 `PRODUCT_BUNDLE_IDENTIFIER` 后 `xcodegen generate`）
- SKU：任意唯一串（如 `yuzhang-ios-1`）

### 3.（可选）App Store Connect API Key（无头/CI 上传用）
App Store Connect → 用户和访问 → 集成 → 生成 API Key（App Manager 权限）
→ 下载 `.p8`，记下 Key ID 与 Issuer ID。

## 二、一键上传

```bash
# 方式 A：Xcode 已登录账号（自动签名）
YZ_TEAM_ID=你的TeamID ./scripts/release-testflight.sh

# 方式 B：API Key
YZ_TEAM_ID=XXX ASC_KEY_ID=XXX ASC_ISSUER_ID=XXX ASC_KEY_PATH=~/Download/AuthKey_XXX.p8 \
  ./scripts/release-testflight.sh
```

脚本做的事：全量测试门禁 → `xcodegen generate` → 构建号自增（时间戳）→ Release 归档 →
导出并**直接上传** → 打印下一步。

## 三、TestFlight 侧配置

1. 构建上传后 5–30 分钟出现在 App Store Connect → TestFlight
2. 首次构建需填 **测试信息**（Beta 描述、反馈邮箱）；出口合规已通过
   `ITSAppUsesNonExemptEncryption=false` 声明免除
3. **内部测试**：添加团队成员 Apple ID（最多 100 人，无需审核）
4. **外部测试**：建测试组 → 提测 → 通常 1 日内审核

## 四、真机联调清单（TestFlight 构建到位后逐项验收）

| # | 功能 | 验收点 | 相关代码 |
|---|---|---|---|
| 1 | 语音记账 | 首次按住麦克风弹权限 → 说「咖啡 35」→ 识别文本 → 确认卡片 | `SpeechInput.swift` |
| 2 | 周报推送 | 引导页开启 → 周日 20:00 收到本地通知（可临时改 `nextWeekday` 验证） | `OnboardingView` / `AppModel` |
| 3 | 主动通知 | 有 Primary 级洞察时（如支出飙升）进 App 后 60 秒内收到通知，每天至多 1 条 | `maybeNotifyPrimaryInsight` |
| 4 | Siri 快捷指令 | 「用语账记一笔 咖啡 35」直接入账 | `QuickRecordIntent` |
| 5 | 端侧 AI | 支持 Apple Intelligence 的设备上，低置信度语句由端侧模型补全（飞行模式可控验证） | `FoundationModelsProvider` |
| 6 | 账单导入 | 微信/支付宝导出 CSV → 我的 → 导入 → 幂等重导零新增 | `BillImportAdapters` |
| 7 | 手感校准 | 确认卡片拖拽阈值/触觉强度/Dynamic Type 大字号版式 | UI 打磨轮 |
| 8 | 冷启动 | 首笔记账从打开到确认 < 60 秒 | Onboarding |

> 每次联调发现的问题，按 docs/06 纪律：先加测试用例，再修。

## 五、常见错误速查

| 报错 | 原因/修复 |
|---|---|
| `No signing certificate "iOS Development" found` | Xcode → Settings → Accounts 登录并双击团队（自动签名会创建证书） |
| `No profiles for 'com.yuzhang.app'` | App Store Connect 未创建该 Bundle ID 的 App 记录（步骤 1.2） |
| `The app's bundle identifier is not available` | Bundle ID 被占用 → 换 ID（改 project.yml + 同步 ASC 记录） |
| `ITMS-90189 duplicated build number` | 构建号重复 → 脚本用时间戳自增，重跑即可 |
| `Missing compliance` | 已通过 ITSAppUsesNonExemptEncryption=false 解决；若仍提示，ASC 页面手动回答一次 |
| `DEVICE ... not paired` | 真机直装需 `xcrun devicectl device pair`；TestFlight 分发不需要 |
