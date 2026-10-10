# 13 · Gap-to-Spec Matrix（冻结规格 × 代码逐项核对）

> 日期：2026-10-09 ｜ 对照基准：`PRD与AI产品评估.md` 最终冻结版
> （九层架构 204732；9 Kernel 204083；5 Agent 204107；3 Runtime 204135；20 不变量 206556；
> 最终 P0 十二能力 206507；Release Gates 206293）
>
> 本文不是"新需求清单"，而是对**早已冻结规格**的兑现度审计。原文自己在 206881 给出下一步：
> "拿这份最终规格去逐文件检查实际代码：哪些已经实现、哪些只是接口、哪些实现偏离架构。"
>
> 状态图例：✅ 已兑现 ｜ 🟡 部分/降级 ｜ ❌ 未实现 ｜ ⚠️ 实现但未接线（等于不可见）

## 0. 结论（先给答案）

冻结的 P0 **十二项能力**中，**只有 3 项可判为"已兑现"**（01 自然语言记账、02 可靠账本、07 目标），
**6 项部分兑现**（03/05/06/08/09/10），**3 项基本未兑现**（04 Personal Financial Model、11 Trust/Evidence/Privacy、12 Proactive Chief-of-Staff）。

按规格条目计权，整体兑现度约 **40%**。已完成的是一个**扎实的下半身**（Ledger → State → 确定性智能 → 记账闭环），
缺失的是一个**几乎空白的上半身**（Personal Model 持久化 · Trust Plane · Chief-of-Staff Runtime · Agents/Kernels/Runtimes 分层 · Action 验证三段式）。

关键判断：**"AI native / Financial OS" 目前不是"还没做"，而是"架构层缺席"**。
`Sources/YuzhangTrust/` 全库 85 行；`Runtime`/`Kernel`/`Episode`/`Checkpoint` 无任何类型；
Personal Financial Model 无类型、无表、不持久化。这不是打磨问题，是**分层实现问题**。

---

## 1. P0 十二能力逐项

### 01 Natural Language Bookkeeping — ✅ 已兑现

| 规格要求 | 状态 | 证据 |
|---|---|---|
| 规则引擎 + 日期/金额/商户/分类/账户解析 | ✅ | `NL/ChineseRuleParser.swift:29`、`NL/DateResolver.swift:13`、`NL/Knowledge.swift:8` |
| 确定性 Resolver，LLM 只做语义 | ✅ | `NL/RecordPipeline.swift:72`（LLM 不产金额） |
| 置信度门槛 + 云端补全 | ✅ | `ChineseRuleParser.swift:145,161`（cloudThreshold 0.7） |
| 语音（SFSpeechRecognizer） | ✅ | `Product/SpeechInput.swift:83`，`RecordViews.swift:264` |
| 打字兜底 | ✅ | `RecordViews.swift:308` |
| 商户→分类学习闭环 | ✅ | `LedgerStore+Ports.swift:108`、`RecordPipeline.swift:191` |
| 三级 AI 路由（本地→端侧→云→回退） | 🟡 | 能力在 `AI/TransactionAgent.swift:52-73`，但 **`ModelRouter.route` 零引用**，路由硬编码在 Agent 内 |
| 账单导入（支付宝/微信） | ✅ | `BillImportAdapters.swift:73,101`（GB18030 + stableUUID） |
| Draft≠Transaction，需确认 | ✅ | `ConfirmationCardView`，右滑确认/左滑丢弃 |
| 状态机 RECEIVED→…→COMMITTED（13 态） | 🟡 | 有 Draft→Confirm，但无显式状态机类型与 VERIFYING/UNKNOWN_OUTCOME 分支 |

### 02 Reliable Ledger — ✅ 已兑现（两处规格缺口）

| 规格要求 | 状态 | 证据 |
|---|---|---|
| Money = Int64 minor units 恒正 | ✅ | `Money.swift:25` |
| Ledger 唯一事实源、幂等键持久化 | ✅ | `Migrations.swift:63`、`LedgerStore.swift:99,216` |
| WAL + synchronous=FULL + 外键 | ✅ | `SQLiteDatabase.swift:24-27` |
| Replay == Incremental | ✅ | `FinancialStateEngine.swift:88,57` + 属性测试 |
| **Delete ≠ Reverse（撤销操作）** | ❌ | 仅枚举 `FinancialStatus.reversed`（`Transaction.swift:23`）；**无 `reverse()` 实现**，`ActionType.reverseTransaction` 是死枚举 |
| **Delete 交易操作** | ❌ | 无删除函数，只能改元数据（`LedgerStore+Ports.swift:203`） |
| Transfer 关联（`transfer_links`） | 🟡 | 只有单 `destinationAccountID`（`Transaction.swift:39`）+ 双边 effect；无 `TransferLink` 类型 |
| 多币种 + 汇率快照 | ✅ | `LedgerCommand.swift:38`（effectAmount）、`FXService.swift:10` |

### 03 Financial World & State — 🟡 缺 6 项状态量

规格 L2 要求的状态量：Balance · Cashflow · Spending · **Savings** · **Net Worth** · **Liquidity** ·
**Debt** · Recurring · **Financial Events** · Safe-to-Spend · **Financial Health**。

| 状态量 | 状态 | 证据 |
|---|---|---|
| Balance / Cashflow / Spending | ✅ | `FinancialEngines.swift:28,63` |
| Recurring | ✅ | `RecurringAndBrief.swift:25` |
| Safe-to-Spend（冻结 6 输入公式） | ✅ | `FinancialEngines.swift:198`；UI `RecordViews.swift:360` |
| **Savings 独立引擎** | ❌ | 仅在 `ProfileAndTimeline.swift:164` 内嵌算储蓄率，无独立引擎 |
| **Net Worth（资产−负债）** | ❌ | `creditCard` 账户类型存在，但无净值聚合；UI 只有分账户余额 |
| **Liquidity / Debt / Financial Health** | ❌ | 无类型、无计算 |
| **Financial Events（财务事件流）** | 🟡 | `LifeEventDetector`（`P1Engines.swift:84`）近似，但非规格的 State 层事件流 |

### 04 Personal Financial Model — ❌ 基本未兑现（最大缺口）

规格（112124 / 192005）要求 **六层模型 L0-L5**：Facts / Financial State / Behavioral Patterns /
Preferences / Decision Model / Predictive Model，且分解为 14 个模块
（IncomeModel、ExpenseModel、CashBufferModel、SavingsModel、RecurringModel、GoalBehaviorModel、
DebtBehaviorModel、SpendingElasticityModel、DecisionPreferenceModel、EffortPreferenceModel、
RiskPreferenceModel、AttentionPreferenceModel、FinancialIdentity、CalibrationState）。

| 规格要求 | 状态 | 证据 |
|---|---|---|
| L0 Facts | 🟡 | 散落在 Ledger，无 Facts 聚合对象 |
| L1 Financial State | 🟡 | 见 03，缺 Net Worth/Liquidity/Debt |
| L2 Behavioral Patterns（Pattern+Evidence+Confidence+Recency+Scope） | 🟡 | `PersonalProfileEngine`（`ProfileAndTimeline.swift:128`）有周末强度/发薪后占比，**无 Evidence/Confidence/Recency 字段，不持久化** |
| L3 Preferences（显式/行为/推断三级） | ❌ | 只有「商户→分类」一种学习（`LedgerStore+Ports.swift:108`） |
| L4 Decision Model | ❌ | 无 |
| L5 Predictive Model（收入稳定性/支出波动/弹性等 7 项） | ❌ | 只有 `ForecastEngine` 的支出 P10/P50/P90，无结构化预测模型 |
| 14 个 Model 模块分解 | 🟡 | 仅 `IncomeModelEngine`（`P1Engines.swift:27`）1/14 |
| **持久化 / Memory 表** | ❌ | 无 memory 表；`MemoryID`（`Identifiers.swift:48`）是死类型 |
| **Learning Firewall（5 Gate）** | ❌ | 无 |
| CalibrationState / confidence / version / asOf | ❌ | 无 |

> 结论：Personal Financial Model 目前 = 一个**不持久化的 90 天派生快照**。规格要求的"长期记忆"实体不存在。

### 05 AI Financial Analysis — 🟡 无 Claim/Evidence/Truth 三层

| 规格要求 | 状态 | 证据 |
|---|---|---|
| FinancialAnswer + 证据 | 🟡 | `AskEngine.swift:33`，但 evidence 是 `[String]`，非证据链对象 |
| **AnswerBlock 枚举（11 种）** | ❌ | summary/metric/comparison/chart/evidence/assumption/recommendation/alternative/noAction/action/uncertainty 全无 |
| **Claim 验证（Claim→Evidence→Calculation→Supported?）** | ❌ | 无；无因果主张降级逻辑 |
| **Truth 标注（7 TruthType + 7 Authority 级）** | ❌ | 无 |
| "一切正常"是合法答案（Negative Assurance） | 🟡 | `BriefEngine` 有空态文案，但无显式 Negative Assurance 设计与测试 |
| LLM ExplanationAgent | ⚠️ | `AI/ExplanationAgent.swift:20` **零引用**，Ask 全确定性，LLM 解释层未接线 |
| 数值幻觉防火墙 | ✅ | `ExplanationAgent.swift:77`（introducesNewNumbers）——可惜该 Agent 未被调用 |

### 06 Forecast — 🟡 缺可重放与回测

| 规格要求 | 状态 | 证据 |
|---|---|---|
| 30/90 天、P10/P50/P90 | ✅ | `FinancialEngines.swift:247` |
| **10,000 次模拟** | 🟡 | 用日均 pace + σ 解析式，非模拟；可接受但非规格所述 |
| **seed / modelVersion / inputSnapshot 可重放** | ❌ | `Forecast` 无这些字段（违反 INV-17 时间可重放） |
| **回测指标 MAE/MAPE/WAPE/RMSE/Bias/Coverage/Calibration** | ❌ | 无 |
| ForecastHorizon 枚举 | ❌ | 无（规格本身此处表述不完整，已标注） |
| 冷启动保护（<7 天不出预测） | ✅ | `FinancialEngines.swift` 冷启动 guard |

### 07 Goals — ✅ 已兑现

| 规格要求 | 状态 | 证据 |
|---|---|---|
| 自然语言建目标 | ✅ | `YuzhangApp.swift` createGoal 路径 |
| 进度 / 所需月供 / 节奏偏离 | ✅ | `FinancialEngines.swift:308`（GoalEngine.progress） |
| 时间线 / 里程碑 | ✅ | `ScenarioEngine.swift:133`（PlanningEngine milestones） |
| 时钟偏移防护 | ✅ | `max(goal.createdAt, reference)` |

### 08 Decision & What-if — 🟡 缺三件 P0

| 规格要求 | 状态 | 证据 |
|---|---|---|
| No-Action 强制进入选项 | ✅ | `DecisionEngine.swift:54` |
| Minimum Cash Path（最低现金 + 日期 + 击穿 + 恢复） | 🟡 | 有最低现金与击穿（`DecisionEngine`、`ProfileAndTimeline.swift:87`），**无 Recovery Date** |
| 数据充分度 D0-D4 | ✅ | `DecisionEngine` D0-D4 |
| **"What Would Change This?"** | ❌ | 规格标注为"Decision UI 的 P0"（186978），未实现 |
| Objective 层级 O0-O9（硬约束优先） | ❌ | 无显式目标层级；硬约束无法被 Utility 抵消（INV-12）未编码 |
| DecisionConfidence 分解 | ❌ | 无 |
| Scenario 不污染 Ledger（INV-06） | ✅ | `ScenarioEngine.swift:32` 纯只读 |

### 09 Financial Planning — 🟡 缺重规划体系

| 规格要求 | 状态 | 证据 |
|---|---|---|
| Drift 分级（D0-D4 / none…constraintBreach） | ✅ | `ScenarioEngine.swift:129`（DriftLevel） |
| 计划里程碑 | ✅ | `PlanningEngine` |
| **Replanning Depth L0-L5（最小重规划原则）** | ❌ | 无 |
| **9 类重规划触发条件** | ❌ | 无 |
| **失败归因树（Failure Attribution）** | ❌ | 无；"用户拒绝 ≠ 执行失败"未编码 |
| Milestone / Goal Portfolio / Resource Portfolio 重规划 | ❌ | 无 |

### 10 Safe Actions — 🟡 仅 2/10 动作 + 无三级验证

| 规格要求 | 状态 | 证据 |
|---|---|---|
| Recommendation≠Authorization≠Execution | ✅ | `ActionKernel.swift:77,90` |
| RiskLevel R0-R5 | ✅ | `TrustCore.swift:7` |
| AuthorizationProof 失败关闭 | ✅ | `TrustCore.swift:29,66` |
| ExecutionOutcome（含 unknown） | ✅ | `ActionKernel.swift:33,40` |
| **10 类 ActionType** | 🟡 | `ActionKernel.swift:25` 仅 createGoal / createReminder `isImplemented`；其余 8 类无执行器 |
| **三级验证（L1 传输 / L2 域 / L3 财务）** | ❌ | 只有执行返回，无三级验证；“False Completion = 0”无从保证 |
| **Reconciliation（Unknown → 对账）** | ❌ | 无 |
| **Action Budget（低风险≤5/天，金融变更≤2/天）** | ❌ | 无（与 Attention Budget 分离的要求也未实现） |
| **17 项 Action 审计事件** | 🟡 | 仅通用 `audit_events`，无规格事件枚举 |
| 提醒真实调度接线 | ⚠️ | `UserNotificationReminderPort` 已写（`Screens.swift:473`）但 `ActionKernel` 以 `reminders: nil` 构建（`YuzhangApp.swift:421`），**调度能力被丢弃** |

### 11 Trust / Evidence / Privacy — ❌ 基本未兑现（最大缺口）

**`Sources/YuzhangTrust/` 全库仅 85 行**，只有 4 个类型。规格要求 Trust 是**横切平面**（8 能力）。

| 规格要求 | 状态 | 证据 |
|---|---|---|
| RiskLevel / AuthorizationDecision / AuthorizationProof / Constitution | ✅ | `TrustCore.swift:7,22,29,76` |
| Audit 落库 | 🟡 | `audit_events`（`Migrations.swift:98`），非规格事件模型 |
| **Evidence 对象（11 字段 + 版本指向）** | ❌ | 无；证据是字符串 |
| **EvidenceType（11 类）** | ❌ | 无 |
| **TruthType 7 类 + TruthAuthority 7 级** | ❌ | 无 |
| **Claim / Calculation / Verification 体系** | ❌ | 无 |
| **Policy Registry** | ❌ | 只有 `policyVersion` 字符串常量（`TrustCore.swift:79`） |
| **Provenance（来源链）** | ❌ | 无 |
| **Privacy ≠ Security ≠ Governance（Data Boundary L0-L4）** | ❌ | 无 |
| **Minimum Necessary Context（云 LLM 最小上下文）** | ❌ | 无 |
| **Prompt Injection 红队/净化（外部文本=Data 非 Instruction）** | ❌ | 无 |
| PII 脱敏 | ❌ | 无 |

### 12 Proactive Chief-of-Staff — ❌ 基本未兑现（最大缺口）

| 规格要求 | 状态 | 证据 |
|---|---|---|
| Brief（1 主 + 2 次，注意力预算） | ✅ | `RecurringAndBrief.swift:138` |
| Weekly Review 固定章节 | ✅ | `WeeklyReview.swift:18` |
| 干预队列（能力存在） | ⚠️ | `ProactiveEngine`（`P1Engines.swift:235`）**零引用**；App 手搓 `workQueue`（`YuzhangApp.swift:312-339`） |
| 自主分级策略 | ⚠️ | `AutonomyPolicy`（`P1Engines.swift:176`）**零引用**；App 里是硬编码数组（`YuzhangApp.swift:183-186`） |
| **Control Tower（OBSERVE→…→FOLLOW UP）** | ❌ | 无 |
| **Episode Store（6 张表）** | ❌ | 无；Episode 是"核心工作单元"却不存在 |
| **Priority Arbiter / CandidateArbiter / PriorityDecisionRecord** | ❌ | 无 |
| **7 类 InterventionType + 7 类 InterventionOutcome** | 🟡 | `Intervention` 类型在，但无强制 Outcome 回流（Precision ≥95% 无法度量） |
| **Notification Policy（静默时段/去重/升级）** | ❌ | 无 |
| **Trigger 枚举（9 种触发）** | ❌ | 无；只有 App 手动 `refresh()` |
| **RuntimeStatus 11 状态 / 连续循环 / Checkpoint** | ❌ | 无；无后台连续机制 |
| Work Queue 一等化 | 🟡 | 仅 UI 层 `AppModel.WorkItem`，非 Runtime 产物 |

---

## 2. 分层实现状态（冻结九层 + 3 Foundations）

| 层 | 规格 | 兑现 |
|---|---|---|
| L0 Ledger Truth | Ledger Kernel | 🟡 缺 Reverse/Delete/TransferLink |
| L1 Economic World | Transaction→EconomicEvent→Effects | ✅ |
| L2 Financial State | 11 状态量 | 🟡 缺 6 项 |
| L3 Personal Model | 六层 + 14 模块 + 持久化 | ❌ ~10% |
| L4 Intelligence | Analysis/Brief/Forecast/Insight/Evidence | 🟡 无 Evidence 层 |
| L5 Decision & Planning | Decision+Planning+Optimization+Digital Twin | 🟡 缺 What-Would-Change / Replanning / Twin |
| L6 Action | Action Kernel + 三级验证 | 🟡 2/10 动作，无验证/对账 |
| L7 Trust | 8 能力横切平面 | ❌ 85 LOC |
| L8 Runtime | Agent/CoS/Learning 三 Runtime | ❌ 全缺 |
| Foundations：Temporal / Data Quality / Governance | | 🟡 仅部分数据质量语义 |

**5 Agent**：仅 `TransactionAgent` ✅；`AnalysisAgent`🟡（AskEngine 是引擎非 Agent，ExplanationAgent 未接线）；
`DecisionAgent`🟡（DecisionEngine 存在但非 Agent）；`ActionAgent`❌；`ChiefOfStaffAgent`❌。
**3 Runtime**：全缺。**9 Kernel**：仅 Action Kernel 与 Ledger Store 近似存在。

## 3. 测试兑现度（规格要求 ≈4,500-5,000 cases）

现状：**25 文件 / 206 test / 1 golden JSON**，约为规格的 **4%**。
缺：Analysis 200 / Decision 300 / Planning 300 / Simulation 300 / Action 300 /
Chief-of-Staff 1000 / Trust 300 / E2E 500 / Adversarial 500；Property 层已有雏形。

## 4. INV-01..20 编码状态

✅ 已由结构与测试保证：INV-01/02/03/05/06/11/15/18
🟡 部分：INV-04（UI 经 AppModel，但未强制 Repository 隔离）、INV-08、INV-16
❌ 未编码：**INV-07（Confidence≠Permission）、INV-09（Execution≠Completion）、INV-10（Unknown≠Failed）、
INV-12（Hard Constraint 不可被 Utility 抵消）、INV-13（No-Action 已是）、INV-14、INV-17（时间可 Replay）、INV-19（Attention Cost）、INV-20**

## 5. 优先级建议（按"补齐回报 / 工作量"排序）

**P0-A 让已有能力真正可见（最便宜的高回报）**
1. **接线 4 个"实现但未接线"的引擎**：`ProactiveEngine`、`AutonomyPolicy`、`ModelRouter`、`ReminderSchedulingPort`
2. `CashFlowTimelineEngine` + `PersonalProfileEngine` 上 UI（Home 现金流曲线 / Me 财务画像）
3. `ExplanationAgent` 接入 Ask（LLM 解释层，受数值防火墙约束）

**P0-B 补规格明写的缺失能力**
4. L2 状态量补齐：Net Worth / Liquidity / Debt / Savings / Financial Health
5. Trust Plane 最小可用：Evidence 对象 + TruthType/Authority + Claim/Calculation/Verification
6. Decision 的 "What Would Change This?" + Recovery Date
7. Action：三级验证 + Reconciliation + Action Budget + 余下 8 类 ActionType

**P0-C 架构级（工作量大、决定"是不是 OS"）**
8. Personal Financial Model 一等实体 + memory 表 + Learning Firewall
9. Chief-of-Staff Runtime：Episode Store + Priority Arbiter + Trigger + Checkpoint
10. Agents/Kernels/Runtimes 分层显式化（当前只有引擎，没有层级）

## 6. 与用户判断的一致性

用户的判断——"后期的演进已经不仅仅是一个记账软件，而是一个个人的 financial OS 了，
我现在只看到一个简单的语音记账 app"——**在本文的审计下成立**：
已实现的 01/02/07 恰好就是"记账软件"的三件套；而定义 OS 身份的
04（Personal Model）、11（Trust）、12（Chief-of-Staff）、L8 Runtime **全部缺席**。
因此差距不在功能数量，而在**规格定义的核心分层尚未落地**。

---

# 14 · 本轮已关闭的缺口（2026-10-09/10 更新）

> 本节记录在本文审计之后实际补齐的部分，便于复核。原 §1–§6 保留当时的判断。

## 已补齐（有代码 + 测试）

| 规格项 | 原状态 | 现状态 | 证据 |
|---|---|---|---|
| L2 状态量 Savings / Net Worth / Liquidity / Debt / Financial Health | ❌ | ✅ | `BalanceSheet.swift`（BalanceSheetEngine / SavingsEngine / FinancialHealth）+ BalanceSheetTests 7 项 |
| 30 天现金流时间轴（曲线/最低点/击穿日） | ❌ | ✅ | `ProfileAndTimeline.swift` + Home 曲线卡 |
| Personal Financial Model 六层（L0/L2/L3/L4/L5） | ❌ | 🟡→✅（L1 复用 BalanceSheet） | `PersonalModel.swift` + PersonalModelTests 11 项 |
| 长期记忆持久化（MemoryItem + 来源/置信度/证据数/作用域） | ❌ | ✅ | 迁移 004 + MemoryStoreTests 6 项 |
| Learning Firewall 5 道 Gate | ❌ | ✅ | `PersonalModel.swift` LearningFirewall + 5 项测试 |
| Trust Plane：Evidence 对象/证据链/TruthType/Authority/Claim 验证/Policy Registry | ❌ | ✅ | `TrustPlane.swift` + TrustPlaneTests 11 项 |
| 证据覆盖率 100%（Release Gate） | ❌ | ✅ | `AnswerEvidence.swift` AnswerGrounding + 测试 |
| Chief-of-Staff：Episode 状态机/优先级仲裁/注意力预算/通知门槛/Negative Assurance/RuntimeStatus | ❌ | ✅ | `ChiefOfStaff.swift` + ChiefOfStaffTests 15 项 |
| Episode 与干预持久化、Intervention Precision 度量 | ❌ | ✅ | 迁移 005 + ChiefOfStaffStoreTests 5 项 |
| Action：三段式验证 / 对账 / Action Budget / prepare≠execute | ❌ | ✅ | `ActionVerification.swift` + ActionVerificationTests 14 项 |
| Ask 对话历史与追问 | ❌ | ✅ | AppModel.AskExchange + Ask 对话流 |
| 工程缺陷 | — | 🟡→✅ | SQLite 封装此前只读写 INT/TEXT，**REAL 列读回为 NULL**（已修）；finance 记忆表 confidence 因此曾静默丢失 |

## 原审计中判断有误的一处（更正）

§1.08 Decision 的 **"What Would Change This?"** 原判 ❌ 未实现——实际 **已实现并已暴露 UI**
（`DecisionEngine.swift:48,137,171` 生成，`YuzhangApp.swift` decisionCard 渲染）。
本轮复核后更正为 ✅。这说明原审计需要逐条验证而非只看清单，后续判断应以代码为准。

## 仍未兑现（诚实清单）

| 规格项 | 状态 | 说明 |
|---|---|---|
| INV-07/09/10/12/13/17/19/20 的显式编码与测试 | 🟡 | 类型与检查已具备（AuthorizationProof / ActionVerification / Reconciler / PolicyRegistry / Evidence 版本），但缺少按不变量逐条命名的测试套件 |
| AnalysisAgent / DecisionAgent / ActionAgent / ChiefOfStaffAgent 作为「Agent」类型 | 🟡 | 能力以引擎形式存在并可被 App 调用，但规格的 5 Agent 分层未显式化 |
| 9 Kernel / 3 Runtime 的显式分层 | 🟡 | Chief-of-Staff Runtime 与 Action Kernel 已具形；Agent Runtime / Learning Runtime 仍缺（无 Checkpoint/Lease/Retry 调度器） |
| Forecast 的 10,000 次模拟 + seed/inputSnapshot 重放 + 回测指标 | ❌ | 仍为解析式 + σ；未记录 seed |
| Decision：Recovery Date、Objective 层级 O0-O9、DecisionConfidence 分解 | ❌ | 其余（No-Action / Minimum Cash / What-Would-Change / D0-D4）已具备 |
| Planning：Replanning Depth L0-L5、9 类触发、失败归因树 | ❌ | Drift 分级与里程碑已有 |
| Personal Financial Model 的 14 模块分解（IncomeModel/ExpenseModel/…/CalibrationState） | 🟡 | 已有 2/14（IncomeModelEngine + 六层聚合） |
| Action 的其余动作执行器（createTransaction/updateMemory/scheduleReview/createPlan/updateBudget） | 🟡 | 风险分级与预算已就位，执行器未逐个实现；prepare* 停在准备（符合规格） |
| Net Worth 的历史曲线 / 资产负债明细页 | ❌ | 当前只有截面值 |
| 中国区合规落地（ICP、个保法、算法备案、IAP 真订阅） | ❌ | 需人工与外部流程（见 docs/07） |
| TestFlight / CloudKit 同步 / WidgetKit | 🔒 | 外部依赖（付费开发者账号 / 签名） |
| Golden/Property 用例总量 | 🟡 | 现约 250 项，规格目标 4,500-5,000 |

---

# 15 · 第二轮闭合（2026-10-10，用户反馈驱动）

| 用户反馈 | 处理 | 证据 |
|---|---|---|
| 首页卡片压在输入上方、过长、无逻辑 | 五层重构（主卡→记账入口→需要注意→财务状态含曲线→趋势与目标→最近 5 笔）；合并原 4 张卡为 2 张 | `a1c2104` |
| 账本页只有总数+柱状图，统计应更丰富 | 新增 LedgerAnalytics（趋势/环比/节奏/异常/去向/累计）+ 6 个区块，顺序改为先趋势后明细 | `8ae54c1` |
| 「语账如何理解我」映射错误（工资→其他、京东→教育） | 两个真实缺陷：收入无独立分类口径；平台型商户被沉淀商户级默认分类。已加 CategoryKind + 7 个收入分类（迁移 006）+ 平台商户不学习 + 清理脏数据 | `3d22cbf` |
| 性能与稳定性 | 去掉逐条数据库往返（证据下钻/CSV 导出，原为 O(n) 次查询）；confirmAll 不再吞掉失败；WAL 受控；启动可量化 | `10b3ab8` |
| 绑定云端 API 测试 AI | 解释层接线（原为零引用的死代码）+ 密闭 HTTP 集成测试证明协议正确。**真实模型效果评估待 API Key** | `cfb6163` |
| 账号体系 / iCloud 同步 | 本机 `security find-identity` = 0 valid identities → CloudKit / Sign in with Apple 无法在此构建与联调，需付费开发者账号。先交付「今天可用」的一半：JSON 备份**恢复**（幂等、增量、不覆盖、不一致报告）+ UI 如实标注 iCloud 未启用 | `cadebaa` |

## 启动耗时（Release / 模拟器，实测）

| 场景 | 到首帧 | store-open |
|---|---|---|
| 首次安装后第一次启动 | 4610ms | 2543ms |
| 之后每次（连续强杀重启 3 次均同） | 822–835ms | 301ms |

**更正一处我自己的错误假设**：原以为慢在 WAL 重放。实测带着 2.3MB WAL 连续重启仍是 ~830ms，
4.6s 来自「安装后冷页缓存」。checkpoint 的价值是防止 WAL 无限增长（实测每次启动都在变大），
不是让启动变快。

## 本轮暴露的环境约束（供后续排期参考）

- 无代码签名身份 → 真机安装、TestFlight、CloudKit、Sign in with Apple 全部阻塞
- App 内直连本地明文 HTTP 被 ATS 拦下 → 本地联调改用密闭集成测试，不放宽生产 ATS

---

# 16 · 第三轮：映射系统性审计 + Agentic 内核（2026-10-10）

## 映射全面审计（回应"这只是例子，继续全面检查"）

方法升级：把分类口径做成**可执行语料**（55 条真实说法 × 类型/分类/金额三维期望），
一次跑出全部不一致，而不是逐个例子修。扫出 3 类系统性缺陷：

| 缺陷 | 例证 | 修复 |
|---|---|---|
| 关键词按列表顺序取首个命中（顺序压过内容） | 健身卡年费 2080 → 订阅（年费排在健身前） | 两轮匹配：先具体内容分类、后泛化口径（订阅/购物/人情/日用），同轮取最长命中 |
| 字母数字混合词的数字被当金额 | 买了PS5游戏 389 → ¥5 | 裸数字两侧不得是拉丁字母 |
| 词典缺口 + 跨类重复词 | 数据线→购物；机票同列交通/旅行 | 数码补 8 词；机票归旅行 |

语料保留为永久回归防线（CategorizationCorpusTests），含结构性不变量
（收入必落收入口径、平台商户必按内容给分类、金额恒正）。

## Agentic 内核（回应"全都是确定性计算，AI 在哪起作用"）

承认批评成立的具体证据：Ask 的"理解"是关键词匹配；规格 P0 工具清单（GetCashflow/
GetSpending/CalculateScenario…）一个都没暴露给模型。概率边缘几乎不存在。

落法：**智能在编排层，真值在工具层**（守住 INV-02/03/18）：

```
问题 → LLM 规划（选工具）→ 确定性工具执行（唯一数字来源）
     → LLM 综合作答 → 数字防火墙 → 答案 + 工具轨迹（UI 可见）
     ↘ 任何失败 → 确定性回答（INV-18）
```

- 8 个只读工具（= 规格 P0 工具清单落地）：get_financial_state / get_cashflow /
  get_spending / get_goals / get_forecast / get_cash_timeline / get_profile / calculate_scenario
- 数字防火墙：答案数字必须来自工具输出（含分↔元口径换算）。
  期间抓到并修掉一个自己先写错的设计——最初把「问题里的数字」也放进允许集合，
  那等于允许注入攻击在问题里塞数走私；已收紧为唯一来源是工具输出（INV-02）
- 注入防线双保险：定界符转义（数据≠指令）+ 防火墙兜底
- 轨迹可见：UI 显示「AI 查询了 收支、目标」

测试 10 项，含三个真实拦截：幻觉数字整体拒绝、未注册工具（delete_all_transactions）
不执行且无写账本通道、注入走私数字被拦。

---

# 17 · 真实模型联调（MiMo v2.5，2026-10-10）

用户提供了真实 API Key（小米 MiMo 开放平台，OpenAI 兼容，`api.xiaomimimo.com/v1`，模型 `mimo-v2.5`）。
App 内「云端 AI」绑定后，Agentic 全链路 **真机验证通过**：

| 验证项 | 结果 |
|---|---|
| 规划（agent-plan-v1） | ✅ 模型自主选择工具：「这个月过得紧不紧？还能不能存下钱」→ 收支 + 预测 + 30 天现金流三件套 |
| 按需最小化 | ✅ 「我把钱都花在哪了」→ 只选 支出结构 一个工具（不是固定管线） |
| 综合作答（agent-answer-v1） | ✅ 「这个月很宽松，能存下钱」「服饰是本月最大支出，占大头」——直接回答用户真正问的事 |
| 数字防火墙 | ✅ 模型输出按分→元换算后的数字全部在工具输出允许集内，未触发拦截 |
| 诚实披露 | ✅ 预测数据不足时模型主动说「记账不足一周，无法预测」（按提示词规则 3） |
| 审计链 | ✅ 每次 plan/answer 调用均落 ai_runs（含失败与原因） |

## 真实模型联调暴露并修复的两个协议问题（都是模拟器/Mock 测不出来的）

1. **推理模型的 token 预算**：MiMo 会先在 reasoning 阶段消耗 token，`max_tokens: 256`
   被思考吃光 → `content` 为空 → 记为 refusal。修复：max_tokens 提升到 1024。
2. **json_object 强制模式下必须给出 JSON 结构**：compose 提示词原本只要"用中文回答"，
   模型被 json_object 模式约束却又不知道结构，输出空对象 `{ }`。
   修复：明确给出 `{"headline":...,"detail":...}` 结构，并写明工具金额单位是分、
   回答须换算为元（否则模型会把 1417450 分直接当元表述）。

## 对照：关键词路由 vs Agentic（同一问题的实际差异）

问题「这个月过得紧不紧？还能不能存下钱」：
- 关键词路由 → 归类为结余查询 → 答非所问地回一句「本月结余 ¥14,174.50」
- Agentic → 模型选 收支/预测/现金流 三工具 → 「这个月很宽松，能存下钱」+ 诚实的数据边界披露

这就是「AI native」与「规则引擎贴 AI 皮」在用户面前的实际差别。
