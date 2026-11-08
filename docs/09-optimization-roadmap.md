# 09 · 优化与升级路线图（基于外部研究 + 对账）

日期：2026-10-09 ｜ 前置：docs/08 差距分析、docs/06 §7（14 轮 TDD）

## 一、外部研究摘要

### 1. Apple Foundation Models 框架（iOS 26+）——本项目的最大升级机会
- iOS 26+ 提供**免费、私有、离线**的端侧 LLM（Apple Intelligence 同款 ~3B 模型），Swift 原生 API
- **`@Generable`/`@Guide` 宏做引导式生成**：直接把模型输出约束成强类型 Swift 结构体——与我们的 Schema-first 冻结设计天然契合（docs/04 §1）
- 支持 Tool Calling、流式输出；WWDC26 新增视觉理解、第三方模型接入（LanguageModelExecutor）、**适配器训练**（可用记账语料专精端侧模型——长期护城河）
- 来源：[Apple Newsroom](https://www.apple.com/newsroom/2025/09/apples-foundation-models-framework-unlocks-new-intelligent-app-experiences)、[WWDC26 What's new](https://developer.apple.com/videos/play/wwdc2026/241)、[WWDC26 Bring an LLM provider](https://developer.apple.com/videos/play/wwdc2026/339)、[Adapter training](https://developer.apple.com/apple-intelligence/foundation-models-adapter)、[HackerNoon 指南](https://hackernoon.com/a-developers-guide-to-apples-foundation-models-framework-in-ios-26)、[Create with Swift](https://www.createwithswift.com/exploring-the-foundation-models-framework)、[Stora.sh 集成指南](https://stora.sh/blog/2026-04-21-apple-foundation-models-framework-ios-26-integration-guide)

**对语账的意义**：现有置信度路由是「本地规则 → 云端 LLM」。加入端侧 Provider 后变成三层：
`本地规则 → 端侧 Foundation Models（免费/离线/私有）→ 云端 LLM（仅复杂场景）`。
端侧层消灭了两大障碍：**LLM 供应商签约成本**与**隐私妥协**——大多数用户永远不会需要云端 Key。

### 2. 竞品格局（2026）
- 海外：Monarch（"金标准"，$99.99/年，家庭协作 + AI 助手）、Copilot Money（Apple 原生方向）、Rocket Money（订阅自动取消/账单谈判）、Cleo（对话式）、YNAB
- 中国：钱迹（600 万用户；**免费导入支付宝/微信账单 + AI 自动匹配分类**是核心卖点）、鲨鱼记账（语音记账 ~95% 准确率、1 秒录入）、一木记账（第三方账单迁移）
- 趋势：对话式 AI 洞察、**自主执行**（订阅取消/账单谈判）、家庭协作成为标配
- 来源：[Forbes](https://www.forbes.com/advisor/banking/best-budgeting-apps/)、[CNET](https://www.cnet.com/tech/services-and-software/best-budgeting-apps/)、[Planned 2026 榜单](https://www.getitplanned.com/blog/best-ai-financial-planning-apps-in-2026)、[钱迹导入指南](https://docs.qianjiapp.com/other/import_guide2.html)、[2026 TOP5 记账 App 盘点](https://k.sina.cn/article_7879922977_1d5ae152101901eo26.html)

**对语账的意义**：
1. **支付宝/微信账单导入是中国区的获客必杀**——钱迹以此为最大卖点；我们的 CSV 导入基础设施（Parse→Validate→Dedup→Preview→Confirm）只差格式适配器
2. 定价对标：Monarch $99.99/年、Copilot ~$95/年 → ¥68/年确实偏低（docs/07 §6 的定价实验必要性再+1）
3. 差异化定位清晰：**本地优先 + 端侧 AI + 免费 + 中文口语**——Monarch/Copilot 全是云端订阅制，钱迹/鲨鱼没有 Financial OS 深度

## 二、对账更新（新增差距）

| 项 | 状态 | 说明 |
|---|---|---|
| 端侧 LLM Provider | ✅ 已完成 | `FoundationModelsProvider`（iOS 26 可用性检查 + 老系统回落） |
| 支付宝/微信账单适配器 | ✅ 已完成 | `BillImportAdapters` + GB18030 解码 + 交易号幂等 |
| 交互式锁屏小组件 | 🔒 阻塞 | iOS 17+ WidgetKit + App Intents；需付费账号（快照层已就绪） |
| **Model Router 正式化** | ✅ **2026-10-13 完成** | **已接线**：`TransactionAgent.extract` 按 `ModelRouter.route` 决策。同时发现并修正"短输入被 `inputLength > 12` 静默挡在云端之外"（阈值属不冻结项） |
| Agentic 上下文预算 | ✅ **2026-10-13 补充** | 端侧窗口只有 4,096 token（OS 26 / M1-M2）→ `AgentContextBudget` 按窗口裁剪工具输出并显式告知模型 |
| 10 万笔 CI 长跑基准 | ✅ **2026-11-08 核实已完成** | `.github/workflows/benchmark.yml` 每周一 03:00 UTC 定时（`YZ_LONG_BENCHMARK=1`）+ workflow_dispatch |
| Evidence 追溯 UI | ✅ 已完成 | `AskEvidenceLink` + 证据链下钻（此前评审已确认） |

> 执行明细与新增门禁见 [reviews/REVIEW-2026-10-13.md](reviews/REVIEW-2026-10-13.md) §7。

## 三、升级路线

### 升级 1 · Apple Foundation Models 端侧 Provider（v1.1，最高优先）✅ 已实现
> `FoundationModelsProvider`（canImport + iOS 26 可用性检查 + 老系统回落）已落地；
> TransactionAgent 三层路由（规则→端侧→云端，逐层降级 INV-18）已接线 App；
> 验收：9 个 UpgradeTests 全绿（端层优先/云层回退/本地兜底/不可用路径）。
- `FoundationModelsProvider: LLMGateway`（`#if canImport(FoundationModels)` + iOS 26 可用性检查，老系统自动回落）
- `@Generable` 定义 `TransactionExtractionResponse`——引导式生成天然满足 Schema-first，JSON 解析失败率趋零
- Model Router 三层：规则（置信度≥0.7）→ 端侧 FM → 云端（用户显式开启）
- 验收：端侧路径 Golden Cases 通过率 ≥ 本地规则；App 内无 Key 可用
- 影响：免费版可用性大增；订阅卖点转向「云端深度洞察」而非「基础 AI」

### 升级 2 · 支付宝/微信账单导入适配器（v1.1，中国区获客）✅ 已实现
> `AlipayBillAdapter`/`WechatBillAdapter`（格式探测 + 状态过滤 + 不计收支跳过 +
> 交易号稳定 UUID 幂等）+ `BillTextDecoder`（UTF-8→GB18030 回落）+ Me 页导入入口；
> 验收：幂等重导入零新增、退款→income、不计收支跳过（9 个用例含于 UpgradeTests）。
- `BillFormatAdapter` 协议：`detect(format) / parse(lines) -> [ImportRow]`
- 支付宝 CSV（GBK 编码、交易号做幂等键）、微信 CSV（同构）；复用既有 Preview→Confirm 链路
- 验收：真实导出样本导入成功率 ≥99%、重复导入零新增

### 升级 3 · 交互式锁屏小组件（v1.2，需开发者账号）
- WidgetKit + `AppIntent` 按钮（复用 QuickRecordIntent）直达语音记账

### 升级 4 · 端侧适配器训练（v2.0 预研，护城河）
- 用匿名化记账语料训练 Apple 适配器，专精中文口语记账词汇——竞品拿不到的端侧能力

### 优化项（工程债，不阻塞）
- GRDB 替换评估（封装接口已隔离，团队扩张后决策）
- ~~10 万笔 CI 长跑基准（每周定时任务）~~ ✅ 2026-11-08：`benchmark.yml` 定时任务已接
- ~~Evidence 追溯 UI（数据已结构化）~~ ✅ 已完成
- ~~UNUserNotificationCenter 通知运行时接线（ActionKernel 已有端口）~~ ✅ 已完成：
  `Screens.swift` 的 `ReminderSchedulingPort` 用 UNUserNotificationCenter 实现（每日洞察/周报调度）
  + `NotificationTapBridge` 通知点击深链

## 四、定价再校准（外部证据）

Monarch $99.99/年、Copilot ~$95/年仍居高位；钱迹以「免费导入」获客、靠增值变现。
建议：中国区 ¥68 早鸟价保留为获客价，**记账核心永久免费**（本地 AI 免费 = 竞品做不到的差异），
订阅只卖「云端深度洞察 + 家庭 + 高级自动化」；海外区对标 $59.9-79/年。
