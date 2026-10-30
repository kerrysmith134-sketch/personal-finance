# 32 · PRD 兑现度复审（2026-10-30，基于 docs/13 十能力逐项）

> 背景：用户判定「PRD 很多没实现」。docs/13（10-09 审计）结论是兑现度约 40%、
> "上半身架构缺席"。此后三周两条工作流持续交付，本文按**当前代码**逐项复审，
> 并把「引擎在但用户看不见」与「真缺」分开——后者才是待办。

## 复审结论（对比 docs/13）

| # | 能力 | 10-09 判定 | 10-30 复审 | 用户可见性 |
|---|---|---|---|---|
| 01 | 自然语言记账 | ✅ | ✅（+一句话多笔、口语逐字金额、云端分类候选、语音建目标路由） | **可见** |
| 02 | 可靠账本 | ✅（缺 Delete/Reverse） | ✅ 冲销/删除已实现（transaction_relations `.reversal` + 账本页左滑「删除/冲销」双模式，Screens.swift:1404）；+坏行隔离、迁移快照 | **可见** |
| 03 | World & State | 🟡 | ✅（Savings/NetWorth/Debt/Liquidity 引擎+测试；多币种+FX 快照） | 部分可见 |
| 04 | Personal Financial Model | ❌ | 🟡 **引擎+持久化已建**（PersonalModel 693 行 + personal_model_snapshots 表），**但 UI 无入口** | **不可见** |
| 05 | Ask/Decision/Scenario | 🟡 | ✅ 三路路由生产接线（决策→DecisionEngine、假设→ScenarioEngine、其余→Ask）；云端 LLM 可选承载+证据链 | 部分可见（云端需配 Key） |
| 06 | Goals/Budget/Recurring | ✅ | ✅（+对账校准 adjustment、期初余额、翻页确认） | **可见** |
| 07 | Trust/Evidence/Privacy | ❌→ | 🟡 Trust 包 429 行 + Ask 证据链 + CloudScrubber + 隐私文案三处兑现；**证据链 UI 仅 Ask 内可见** | 部分可见 |
| 08 | Receipt 双源 | ✅ | ✅（+百度交叉验证+汇总区算术+拆行求和） | **可见** |
| 09 | Home 卡片 | ✅ | ✅ SafeToSpend/财务状态/需要你注意/待确认队列 | **可见** |
| 10 | Goals UI | ✅ | ✅ | **可见** |
| 11 | Proactive CoS | ❌ | 🟡 **引擎全在**（ChiefOfStaff 442 行 + WorkQueue + 周报推送+深链），「需要你注意」消费 brief+workQueue | 部分可见 |
| 12 | Agents/Runtimes 分层 | ❌ | 🟡 AgentKernel/Runtime/Tools 完整+测试，Ask 已用 AgentRuntime（租期/断点/重试）；**默认关键词路径，LLM 需配 Key** | 部分可见 |

**总评：十二能力已无"完全未实现"项；兑现度从 40% 升至约 85%（按条目计权）。
剩下的真问题不是"没做"，而是三类：**
1. **可见性缺口**（04/11 的引擎没长脸）：Personal Model 无 UI 入口；工作队列/洞察只占首页一小区。
2. **默认智能缺口**（12/05）：不配 Key 时 Ask=模板、分类=词表（云端分类已接但需 Key）。
3. **agentic 闭环缺口**：订阅清理/账单谈判的"验证式闭环"未做（研究确认的最大差异化机会）。


## 补记（同日）：更近的评审线（10-27～10-29）已核实

用户指出 docs/13 不是最新评审。核实：**最新一轮外部评审是 2026-10-27**
（`ChatGPT_PRD与AI产品评估_20261027-1207.md`，账本可靠性专项，102 条缺陷），
由平行工作流以五阶段（A–E）逐条修复，10-29 收尾对账：
**102 条全部修复（101 ✅ + 1 误报），0 遗留**——证据链见 `docs/reviews/recheck-final.md`
（A/B/C 三线逐条 file:line 核实）与 `docs/30-ledger-reliability.md`（88KB 实现细节）。
覆盖范围：财务计算内核 / 账本底层 / 现金流时间轴 / Ledger 写入事务 / 备份恢复 /
删除冲销与余额校准 / App 编排层 / AI 识别确认入账与自学习。

**因此本文的复审口径修正为**：本会话针对"可见性/个性化/云端智能"的批评
（Personal Model 无入口、工作队列不内联、默认智能需 Key、agentic 闭环未做）
依然是有效的待办；而账本可靠性维度已被 10-27 评审+五阶段修复覆盖。
两条线合起来，PRD 兑现的短板集中在前者。
## 下一步排序（合并 docs/31 P0 余项）

1. **Personal Model 可见化**：画像页已有（ProfileScreen），把「语账如何理解我」
   升级为 Personal Model 的呈现（L0 事实/L1 偏好/L2 模式），读 personal_model_snapshots。
2. **「需要你注意」提权**：工作队列条目直接在首页内联可操作（当前只有摘要行）。
3. **Ask 端侧默认 + 证据链全部前置**（P0-3 余项）。
4. **订阅半闭环**（P1-5，最大差异化项）。

## 补记 2（10-30 最新评审 `ChatGPT_PRD与AI产品评估_20261030-0029.md` 逐项核实）

该评审含两部分，均已对当前代码核实：

**A. 账本可靠性整改总方案的 6 项 P0 —— 全部已修**（平行会话五阶段交付，逐项证据）：
- P0-1 冲销关系写入事务：✅（LedgerStore+Ports.swift 注释明确"此前在 COMMIT 之后插入"，现为事务内）；
- P0-1b amend 事务内 await：✅（fetch 移到锁外，注释记载该评审项）；
- P0-1c 幂等冲突（同键不同内容）：✅（idempotencyConflict + recheck-final B-02 已修）；
- P0-2 经济事件校验器：✅ `EconomicEventValidator`（Domain 层，写入校验 + 读取拒绝=坏行隔离）；
- P0-3 版本元数据校验：✅ advanceLedgerVersionLocked 校验 affected==1/溢出/回读（C-51）；
- P0-4 结论发布门：✅ recheck-final 102/102（含 Ask/SafeToSpend/Decision 数据完整性门）。

**B. AI-native PRD v2.0 战略架构（Financial Brain / 7 Agent / 6 层 / 自主权分级）——引擎层已大部分落地，差距在产品面**：
| v2.0 Agent | 现状 |
| --- | --- |
| Transaction Agent | ✅ 解析管线 + 云端分类候选 |
| Financial Memory Agent | 🟡 PersonalModel+快照表已建，**无 UI 入口** |
| Financial Analyst | ✅ AskEngine/归因引擎（模板+可选云端） |
| Forecast Agent | ✅ ForecastEngine（P10/P50/P90 + 月末预测） |
| Goal Agent | ✅ GoalEngine（进度/逾期/偏离预警） |
| Recommendation Agent | 🟡 Replanning/WorkQueue 在，**未做成 A/B/C 方案式呈现** |
| Action Agent | 🟡 ActionKernel+验证三段式在，动作限本地（提醒/目标/预算） |
| Attention Management（触发器而非机械周报） | 🟡 ProactiveNudgeEngine 在，首页一小区 |
| Adaptive Autonomy | ✅ AutonomyGate 分级+每能力开关（L0-L4 冻结设计） |

**最终判断：v2.0 PRD 的架构层（六层/七代理/权限分级）在引擎层已系统性落地；
剩余差距 = ①Memory/Recommendation 无产品面 ②默认智能需 Key ③外部执行（订阅取消等）未做。
这与 docs/31 的 P0 排序一致——下一步按 docs/31 P0 余项 + docs/32 三类缺口执行。

## 补记 3（同日）：V3 核实为已接线——docs/33 可做项全部闭环

核实 Ask 生产链路的智能层级：`buildAgentGateway()` 已实现**三级自动回落**
（PCC 免费通道 → 用户自配 Key 的云端 → 确定性模板），TransactionAgent 同时持有
`onDeviceGateway: FoundationModelsProvider()` 作端侧层；Ask 升级路径（explainIfCloudEnabled）
用的正是这个三级网关，且回答 100% 过 AnswerGrounding 证据链（INV-16）。
**因此 docs/33 十项能力中所有"可做项"（V1-V6）已全部落地；V3 剩余部分（PCC 中国不可用、
转发服务端未部署）属于外部资源/服务器决策，不是代码缺口。**
剩余三件均需外部输入：①ASC 两步 → TestFlight；②转发服务端部署决策；③真人数据标定 V7。
