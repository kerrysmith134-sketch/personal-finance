# 29 · App Store 上架清单与审核应对

状态：2026-10-17。目标：首次提交 `com.yuzhang.app` 1.0.0（build 1）。

分成三部分：**A. 代码侧已完成的加固（有门禁保证）**、
**B. 只有账号持有者能做的外部步骤**、**C. 审核风险与应对话术**。

---

## A. 代码侧已完成（本轮）

| 项 | 做了什么 | 怎么保证不复发 |
| --- | --- | --- |
| **调试后门不进商店版** | `yuzhang.debugPro`（白给 Pro）、`debugBaiduCredentials`（按任意路径读文件）、`debugHideTips` 全部用 `#if DEBUG` 隔离 | `testDebugBackdoorsAreCompiledOutOfRelease`（逐行判断是否在 DEBUG 区块内，且**跳过注释**） |
| **移除 `try!`** | 3 处 `try! NSRegularExpression` → `SafeRegex.makeOrNeverMatch`（失败即"永不匹配"，不崩） | `testNoTryBangInShippingPaths` |
| **隐私清单可核对** | 核对清单只申报了 UserDefaults/CA92.1；全仓**没有**文件时间戳、磁盘空间、开机时间、活动键盘这些 Required-Reason API（唯一 `attributesOfItem` 只读 `.size`，不属于时间戳） | `testPrivacyManifestDeclaresEveryUsedRequiredReasonAPI`：以后谁引入这些 API 而没申报，测试先失败（避免 ITMS-91053 拒收） |
| **AI 可选性说明** | 新增 `LegalText.aiOptionalNotice`：明说"不联网也能用"、哪些在本机算、云端只参与语义、模型数字对不上账本会被拦下 | `LegalCopyTests`（4 项，含必须提到"不联网也能用"与数字核对机制） |
| **财务免责声明** | 新增 `LegalText.financialDisclaimer`：记账工具 ≠ 理财顾问，不提供投资/税务/法律建议，预测是估算 | `LegalCopyTests`（必须点明三类建议、不得出现"保证"） |
| **首启引导** | 最后一页加入上面两段（"关于「智能」与边界"） | 同上 |
| **付费墙区分失败** | 加载失败 → 具体原因 + 「重新加载」；成功但为空 → "没有可订阅的商品" | `SubscriptionProductsResultTests` |
| **零配置可用** | 记账/分类/余额/Safe-to-Spend/预算/洞见回测全部本机确定性完成；云端是**可选增强** | 首启文案 + `LegalText.aiOptionalNotice` |

| **小组件扩展随包** | `yuzhangWidget`（WidgetKit）已建成并嵌入 App；只读 App Group 快照，账本不出沙盒（门禁 `testWidgetNeverOpensLedgerDatabase`）；视图层 `WidgetSummaryView` 有渲染级测试 | `assert-release-config.sh` §6.5 检查扩展存在、类型为 `com.apple.widgetkit-extension`、`CFBundlePackageType=XPC!`、bundle id 正确 |

另外，此前几轮已建成的上架相关保障：
- 隐私清单随包分发；`ITSAppUsesNonExemptEncryption = false`（仅系统 HTTPS）；
- 无第三方分析/崩溃上报/广告 SDK，无 IDFA，`NSPrivacyTracking = false`；
- 出网面**四处**（Apple PCC / 自带 Key / 百度 OCR / 汇率），全部默认关闭或按需触发，
  由 `testNetworkSurfaceIsPinnedToTheDeclaredCalls` 与隐私政策同步约束；
- 麦克风/语音权限文案已写清"音频不上传"；
- `Info.plist`：`CFBundleShortVersionString 1.0`、`CFBundleVersion 1`、显示名「语账」。

---

## A2. 提交链路已实测（2026-10-29）

不只是"代码能编译"，而是把**真正会被提交挡住的三步**都跑过一遍：

| 步骤 | 结果 |
| --- | --- |
| Release 构建（真机构建，非模拟器） | `xcodebuild -configuration Release build` → **BUILD SUCCEEDED** |
| 归档 | `xcodebuild archive` → **ARCHIVE SUCCEEDED**，产物含 `yuzhang.app` |
| 产物断言 | `assert-release-config.sh` 对归档产物**全通过**（版本、小组件扩展类型与 bundle id、无 .storekit、隐私清单随包） |

### 法律页已生成（政策 URL 的硬阻塞之一已消除）

`scripts/gen-legal-pages.py` 从 `LegalText.swift`（单一来源）生成 `privacy/index.html`
与 `privacy/terms-of-service.html`，**可直接推到 GitHub Pages** 作为 ASC 的 https 链接。

防漂移：`testPublishedLegalPagesMatchSource` 逐行比对**纯文本**内容——
政策改了但忘了重新生成网页，这条会失败并指出缺哪一句。
（实测过：故意改一行，测试精确报出「缺『不上传你的账目…（测试改动）』」。）

生成器踩过的坑（记下来免得再犯）：源文本里节标题与列表项之间**没有空行**，
按块渲染会把整节挤成一个巨型段落；必须逐行渲染，且用"续行缩进更深"来判断
列表项的续行。

---

## B. 只有你能做的外部步骤（代码无法代劳）

按顺序做，缺一步就会在提交时被挡住：

1. **App Store Connect 建 App 记录**
   标识 `com.yuzhang.app`，名称「语账」，主语言简体中文，SKU 自定。
   （此前 `exportArchive` 报的正是"App record with bundle identifier not found"。）
1.5 **为 App ID 启用 App Groups**（小组件需要）
   在开发者后台 Identifiers → `com.yuzhang.app` → 勾选 App Groups，创建
   `group.app.yuzhang.shared` 并关联。**命令行做不到**：Xcode GUI 会自动重签 profile，
   纯 `xcodebuild` 不会——项目注释记录了实测现象（构建成功但签名里没有 application-groups）。
   没启用时小组件显示「打开 App 同步数据」，设置页「隐私事实 → 小组件」会写明原因；
   启用后无需改代码即可生效。

2. **创建三个内购商品**（与代码里一致，必须逐字相同）：
   - `com.yuzhang.pro.monthly`
   - `com.yuzhang.pro.yearly`
   - `com.yuzhang.pro.lifetime`（非消耗型）
   价格见 `docs/23`（中国 ¥12/¥68/¥168；美国 $9.99/$39.99/$89.99）。
   **注意**：定价研究建议后续把终身档上调（¥198 / $119.99），但**首次提交按现价**，
   上架后再调价用户需要同意，别在审核期改动。
3. **隐私政策 URL**（必填）：把 `LegalText.privacyPolicy` 原文发布到一个公开可访问页面
   （GitHub Pages 即可），并把链接填进 ASC 与 App 内「我的 · 隐私」。
4. **App 隐私问卷**（ASC）：所有项选"不收集"（我们确实不收集）。
   例外：若启用了百度 OCR 且用户开启，图片会离开设备——**隐私政策已披露**，
   但问卷里"数据收集"仍按"不收集到我们的服务器"填（我们没有服务器）。
   建议在审核备注里说明这一点，避免审核员与问卷对不上。
5. **截图与文案**：6.7"/6.5"/5.5" 至少各一套；首图建议直接表达"说一句话就记好账"。
6. **分类与年龄分级**：财务（Finance）；年龄分级 4+（无用户生成内容、无广告）。
7. **TestFlight 上传**（`YuzhangApp` 需要 ASC API Key 或 Xcode 登录账号；
   此前的阻塞点是 App 记录不存在，做完第 1 步即可）。

---

## C. 审核风险与应对话术

### C1. "为什么 AI 功能要用户自带 API Key？"（最可能被问）

**应答**：AI 是可选的增强，不是前置条件。默认完全本机运行（规则分类 +
已学到的映射 + 确定性计算），不联网也能记账、分类、算"还能花多少"。
云端有三条路可选：Apple 的免费通道（PCC，若可用）、用户自己的 Key、或完全关闭。
账目真值永远由本机计算；模型给出的数字必须能在账本里对上，否则会被拦下并说明。

### C2. "这是不是给投资建议？"（财务 App 高危项）

**应答**：不是。App 不含任何投资/税务/法律建议，也不推荐金融产品。
首启与设置页有明确免责声明；所有预测都标注为基于用户已记录数据的估算。

### C3. "订阅的价值是什么？（3.1.1 / 2.3.1）"

**应答**：Pro 解锁的是本机能力（无限账本与历史、多账户、预算与洞见、
小票明细拆分、导出备份等），**不靠内容分发**。付费墙在首启引导里不出现，
不影响基础记账。

### C4. Review Notes 草稿（可直接粘贴到 ASC）

```
语账是一款纯本机的记账 App，没有账号体系，也不需要注册。
记账、分类、余额、"还能花多少"全部在设备本地计算。

关于 AI（可选，不是前置条件）：
- 默认完全离线可用；不联网也能记账与分类。
- 想提升语义理解，可在设置里开启云端：优先使用 Apple 的免费云端模型通道；
  也允许用户填入自己的 OpenAI 兼容 Key（BYO key）。
- 云端只参与"理解用户说的话"。任何金额/日期等账目数字都由本地计算，
  模型返回的数字必须能在账本中核对上，否则会被丢弃（数字防火墙）。
- 不含任何投资、税务或法律建议；首启页有免责声明。

隐私：不使用任何第三方分析/广告/崩溃上报 SDK，不追踪，不含 IDFA。
所有数据只存在用户设备上（SQLite 文件），可通过「我的 · 导出备份/JSON」自行带走。
若用户开启"云端小票识别"（默认关闭），该张小票图片会发送到用户自己配置的百度 OCR。

测试要点：首启 → 说一句「咖啡 35」→ 确认；账本页可改分类；
「我的」里可开启 Pro（内购商品见 App Store Connect）。
```

---

## D. 提交前最后一次验收（我这边会跑，也建议你自己跑一遍）

```bash
./scripts/gate.sh      # 构建 + 全部测试（信退出码）+ App 模拟器构建
```

外加（本轮已做，发布前建议再跑一次）：

```bash
cd App
# 上架用的是 Release：必须能构建（#if DEBUG 隔离后尤其要验）
xcodebuild -project yuzhang.xcodeproj -scheme yuzhang \
  -destination 'generic/platform=iOS' -configuration Release build CODE_SIGNING_ALLOWED=NO
```

**提交前验收：先跑自动化（一条命令），再人工过 8 项**

```bash
YZ_E2E=1 YZ_RELEASE=1 ./scripts/gate.sh
```

这一条已自动验证（不必人工重复）：Release 构建 + 归档 + 产物断言（版本、小组件扩展类型与
bundle id、无 .storekit、隐私清单随包）、1790 条单测、24 条 App 宿主测试（含 StoreKit
购买/退款/恢复），以及**核心循环端到端**（记一笔 → 账里有 → 首页不自相矛盾 → Ask 有回答带证据链）、
删除/冲销流程、分类证据链下钻。

**人工只过这 8 项**（自动化覆盖不到的体验判断）：

1. 首启三页读完，最后一页有「不联网也能用」与免责声明；
2. **TipKit 气泡不挡路**：首页/问语账出现提示气泡时，四个 Tab 第一次点击会先关气泡
   （已知现象，docs/30 阶段 AE 有坐标证据）——确认这个体验可接受，或决定缩短气泡展示时长；
3. 说「咖啡 35」→ 确认卡显示商户/分类/金额 → 确认 → 首页「可放心使用」变化合理；
4. **新用户首页不自相矛盾**：只有几笔账时它会说「暂无法可靠估算」，此时**不该**同时出现
   「已优先留出 ¥X」（已修，人工确认一次）；
5. 记错一笔 → 详情 → 删除/冲销 → 列表标「已删除/已冲销」，总额跟着变；
6. 问「这个月花了多少」「怎么省钱」→ 有回答；省钱应给 A/B/C 选项并标「推荐…影响最小」；
7. 账本「明细」页 → 点一个分类 → 能看到构成它的那几笔（证据链下钻）；
8. 付费墙：购买 → 解锁；断网时显示**可重试**而非「没有商品」。

**小组件**：因 App Groups 未启用，当前显示「打开 App 同步数据」（设置页「隐私事实 → 小组件」
写明原因）。启用后应显示本月可放心花 + 7 天趋势。
