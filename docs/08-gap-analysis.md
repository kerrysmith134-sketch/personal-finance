# 08 · PRD 全面对照审计（差距分析）

> **2026-10-08 更新**：§7 清单中的 1/2/3/4/5/8/10 项已在本轮关闭——
> 语音输入（SFSpeechRecognizer + 语音按钮 + 权限声明）、Ledger/Me Tab UI、
> ai_runs 审计落库（迁移 003 + RecordingLLMGateway）、NL 转账目标解析（外部·对方占位账户）、
> 批量确认（drafts 队列）、提醒真实调度（UNUserNotificationCenter）、
> 实时汇率源（frankfurter.app fetcher + 缓存回退）。
> 性能基准已建（解析 100 条 <0.5s；1 万笔入账+重放阈内，10 万笔属 CI 长跑）。
> 剩余：⑥StoreKit 骨架（待定价拍板）、⑨WidgetKit target（待真机签名）、
> 用户重命名/删除分类 UI、onboarding 引导、CloudKit 同步、TestFlight 联调。

日期：2026-10-08 ｜ 对照基准：原始 PRD v1.0（原文 1–543 行）、v2.0 AI-native PRD（2485–3619）、最终冻结架构（204519–206882）。
状态图例：✅ 已实现 ｜ 🟡 部分/降级实现 ｜ ❌ 未实现 ｜ 🔒 代码不可关闭（需人工/合规/硬件）

## 1. 原始 PRD v1.0 · MVP 范围（§5.1）逐项对照

| PRD 项 | 状态 | 说明 |
|---|---|---|
| 自然语言记账（文本） | ✅ | 规则引擎 + 云端补全 + 学习闭环，33 Golden Cases |
| **自然语言记账（语音）** | ❌ | **PRD 最高频场景未实现**：无 SFSpeechRecognizer 集成，首页无语音按钮。App 只有文本输入 |
| 交易类型区分 | 🟡 | 类型/报表区分 ✅；**NL 转账目标解析缺失**：「给妈妈转了 2000」会因无转入账户在确认时报错（无外部/对方账户占位机制） |
| AI 分类学习 | ✅ | 商户→分类学习 + 已记住覆盖关键词 |
| 确认卡片（右滑/左滑/改金额） | ✅ | 右滑确认/左滑丢弃/金额可改 |
| **确认卡片「修改分类/账户」** | 🟡 | 编辑仅金额；分类/账户修改无 UI（数据层可支持） |
| **连续多笔堆叠批量确认** | ❌ | 单草稿模式 |
| 本地优先存储 | ✅ | SQLite WAL + Fail Closed 迁移 |
| AI 洞察（基础版） | ✅ | Ask v0 + Brief + 每周 Review |
| 多币种 | ✅ | 原币种真值 + FX 快照；**实时汇率源未接**（CachedFXProvider 有钩子无真实源） |
| 默认账户 | ✅ | 自动创建 + NL 指定账户匹配 |
| 扁平分类体系 | 🟡 | 预置 20 类 + 自动建目；**用户重命名/删除分类无 UI 无 Repository 方法** |
| Siri 快捷指令 | ✅ | App Intents（QuickRecordIntent） |
| **锁屏小组件** | ❌ | **无 WidgetKit Extension target** |
| **首次启动引导（一键添加 Siri/组件）** | ❌ | 冷启动静默建账户，无 onboarding 流程 |

## 2. PRD v1.0 · 界面（§9）对照

| 页面 | 状态 | 说明 |
|---|---|---|
| 首页 | ✅ | Safe-to-Spend 首卡 + 输入 + 卡片 + 最近交易 |
| **语音按钮（长按说话）** | ❌ | 随语音能力缺失 |
| **账本 Tab（流水+报表）** | ❌ | 无 LedgerView：无交易列表页、无周/月/年报表、无饼图/折线/账户分布、无分类下钻 |
| **我的 Tab** | ❌ | 无 MeView：账户管理、分类管理、云端 AI 开关、货币设置、导出入口、隐私说明、订阅管理、自主授权中心（Autonomy Center）全部无 UI |
| 洞察页 | ✅（降级） | 按冻结 IA 合并进 Home（Brief）+ Ask |

## 3. 非功能需求（§13）对照

| 项 | 状态 | 说明 |
|---|---|---|
| 解析 <500ms / 冷启动 / 10 万笔不卡 | ❌ 未测量 | **无性能基准测试**（索引已建，但无验证） |
| 语音转写 <1.5s | ❌ | 随语音能力 |
| 隐私（本地/脱敏/Privacy Manifest） | ✅ | PrivacyInfo.xcprivacy + 本地优先 + 云端可选脱敏 |
| 无账号体系/不收集 | ✅ | 架构即隐私 |

## 4. 商业模式（§15）对照

| 项 | 状态 | 说明 |
|---|---|---|
| 免费/订阅功能分层 | ❌ | **无 StoreKit 2 集成、无功能门控**：云端 AI 增强、高级洞察、导出目前全免费 |
| ¥68/年定价 | 🔒 | 文档自身标记「可能低估」，定价分析待做（docs/07 §6） |
| IAP | 🔒 | 需开发者账号 + 协议签署 |

## 5. 冻结架构项对照

| 项 | 状态 | 说明 |
|---|---|---|
| P0 12 能力 | ✅ 11/12 | 第 12 项 Proactive Chief-of-Staff：产品面（Brief/周报）✅，**持续运行时**（后台刷新/通知调度）❌ |
| AI Run 审计链 | ❌ | **ai_runs / ai_tool_calls 表未建**（迁移 002 只含 goals/actions）；LLM Gateway 不落审计——违反冻结设计「AI Run 必须成为审计链」（原文 17388） |
| 提醒真实调度 | ❌ | ReminderSchedulingPort 只有协议；无 UNUserNotificationCenter 实现 |
| iCloud 同步（CloudKit private DB） | ❌ | 冻结数据原则含 CloudKit；未实现（需 entitlement + 真机） |
| 实时汇率源 | 🟡 | 缓存/回退策略 ✅；真实源（frankfurter 等）未接 |
| Evidence 追溯 UI | 🟡 | Answer.evidence 数据 ✅；「3 次点击回到原始交易」的追溯 UI 无 |
| Financial Trace 可观测 | ❌ | 无请求→决策全链路 trace |
| Degraded Mode | ✅ | 本地规则兜底 + 网关失败回落（INV-18 有测试） |

## 6. P1/P2（冻结清单）

| 项 | 状态 |
|---|---|
| 收入建模 / 人生事件 / 自主阶梯 / What-if / 规划 / FX | ✅ v0（104 测试） |
| 高级外部情报（财经环境） | ❌ |
| 高级职业/收入建模 | 🟡 v0 |
| 高级自主委托 / 高级执行 | ❌（依赖真机+合规） |
| Household OS / 多人 | 🔒 用户已拍板 P2；Domain 已预留扩展缝 |
| 投资执行 / 生态 | 🔒 合规封锁 |

## 7. 结论：按优先级排列的补课清单

**代码可立即关闭（建议下一迭代）：**
1. 语音输入（SFSpeechRecognizer + 首页语音按钮 + 麦克风权限）——PRD 最高频场景
2. ai_runs 审计落库（迁移 003 + Gateway 钩子）
3. Ledger Tab + Me Tab 基础 UI（交易列表/账户/分类管理/导出入口）
4. NL 转账目标解析（外部账户占位）
5. 批量确认（卡片堆叠）
6. StoreKit 2 订阅骨架 + 功能门控
7. 性能基准测试（10 万笔导入/查询、解析延迟）
8. 提醒真实调度（UNUserNotificationCenter 实现）
9. WidgetKit 锁屏小组件 target
10. 实时汇率源接入（frankfurter.app 免费 API）

**需要人工/资源才能关闭：**
- TestFlight 真机联调（语音权限/通知/iCloud）、商标 M0、LLM 供应商签约、ICP 备案、IAP 协议、定价分析

**明确不做（合规/架构冻结）：**
- 投资执行、银行 API、自动借贷；Household OS（你拍板 P2，Domain 已预留）
