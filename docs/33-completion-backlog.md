# 33 · 全量完成清单（"做全部"的对账与剩余项，2026-10-30）

> **2026-11-15 更新**：本清单衡量的是「v2.0 冻结架构的兑现度」。用户判定产品形态仍
> 偏传统记账 App → 产品定位与路线已改由 **docs/36（PRD v3：Agentic Personal Financial OS）**
> 与 **docs/37（S1 执行信封开发计划）** 接手。本清单的"可做项清零"不再等于产品完成。

> 回答"只做了 P0 吗"：评审的 6 项 P0 + 102 条缺陷已全修（docs/32 补记 2）；
> P1 与 v2.0 PRD 全部能力逐项核对如下——**完成 / 已具备 / 待做** 全部列出，无遗漏项。

## 一、评审 P1（10-30 总方案）逐项

| P1 | 状态 | 证据 |
| --- | --- | --- |
| 统一余额/净值/现金流/预测口径 | ✅ | A 线修复（A-03 多币种相加、A-07 净额截断等，recheck-final 102/102） |
| 导入批次恢复 | ✅ | `ImportBatchDirectory`（LedgerStore+Ports.swift:2736 beginImportBatch） |
| 迁移后验证/备份/坏数据修复 | ✅ | 迁移前 VACUUM INTO 快照 + 坏行隔离 + IntegrityReport（7c0454f） |
| **Agent 断点落盘** | ✅ | `FileAgentCheckpointStore`（AgentRuntime.swift:80，App 已接线 4333；内存版已弃用） |
| AI 学习任务重试与追溯 | ✅ | `recordLearningApplication`/`fetchLearningApplications` 持久化追溯 |

**结论：评审 P0+P1 全部完成。**

## 二、v2.0 PRD（AI-native）能力矩阵——剩余待做全表

| # | 能力 | 状态 | 待做内容 |
| --- | --- | --- | --- |
| V1 | Personal Model 画像页 | 🟡 引擎+快照表在 | 「语账如何理解我」升级为分层画像真实呈现（读 personal_model_snapshots） |
| V2 | 工作队列内联操作 | 🟡 首页一小区 | 队列条目首页内联可操作（不用进二级页） |
| V3 | Ask 端侧默认+证据链全前置 | 🟡 云端已接 | PCC 可用时为默认对话引擎；回答数字全部可点开 |
| V4 | Recommendation 的 A/B/C 方案式呈现 | 🟡 Replanning 在 | 洞察升级为"三个选项+推荐+影响最小"范式 |
| V5 | 订阅半闭环 | ❌ | 识别→建议→一键处理→账本验证扣款消失→"已验证节省"累计 |
| V6 | Attention Management | 🟡 NudgeEngine 在 | 触发器式提醒（异常/趋势/目标偏离分级），替代机械周报 |
| V7 | Adaptive Autonomy 渐进授权 | ✅ AutonomyGate L0-L4 | 按接受率自动升档（需真实用户数据标定） |
| V8 | 外部执行（订阅取消/账单谈判） | ❌ 刻意不做 | 需外部系统与合规评估（审阅共识：P2，先做 V5 半闭环） |
| V9 | iCloud 同步/家庭共享 | ❌ 刻意不做 | PRD v1.5；需付费账号能力验证 |
| V10 | 多币种净值增强 | ✅ 已交付（opt-in 折算） | 净值追踪包装为核心卖点（全球线）；外币余额按汇率折算并入净值 |

## 三、执行顺序

V1 → V2 → V4 → V6（全部基于已有引擎，纯产品面）→ V3/V5（需 TestFlight 数据标定）→ V7（数据标定）→ V8/V9（战略决策）。

## 四、并行会话已完成的同批项（勿重复做）

- FileAgentCheckpointStore 落盘断点（P1-4）✅
- 导入批次 ImportBatchDirectory ✅
- UI 逐屏走查流水线 + 法律页可发布 + 提交链路 Release 实测 ✅
- 小组件 WidgetKit 全链路（含发布断言 §6.5）✅

## 五、补记（2026-11-08 逐项核实）：V1–V6 全部落地，剩余项均需外部输入

> 本文§二的矩阵写于 2026-10-30，此后 V1–V6 已全部交付（本轮复核了代码与提交）。
> **别再按 §二 的 🟡 去做"未做"判断**——那是当时的状态快照。

| # | 能力 | 现状 | 证据 |
| --- | --- | --- | --- |
| V1 | Personal Model 画像页 | ✅ 已交付 | 决策风格/可预测性两个 Section 首次可见（26e0b89） |
| V2 | 工作队列内联操作 | ✅ 已交付 | 首页内联 4 条 + 剩余量提示，条目自带知道了/不用了（03b0308） |
| V3 | Ask 端侧默认 + 证据链全前置 | ✅ 已接线 | `buildAgentGateway()` 三级回落（PCC→自配 Key→确定性），答案 100% 过证据链（docs/32 补记 3 核实）；PCC 中国不可用属外部资源限制 |
| V4 | Recommendation A/B/C 方案式呈现 | ✅ 已交付 | 引擎 `RecommendationEngine.reductionOptions`（e977ad0）+ Ask 卡内三选项/星标推荐（441e401）；本轮接线口径（关键词/区间/目标钳制）下沉 Product 可测（248047b） |
| V5 | 订阅半闭环 | ✅ 已交付 | 画像页订阅看板（8ab59b5）+ 静默取消→「已验证节省」年化（bfdabd4） |
| V6 | Attention Management（触发器式提醒） | ✅ 已交付 | 洞察条目带证据链可下钻（fec11a9）；silent 留档与打扰口径分家修复（986130e） |
| V7 | Adaptive Autonomy 按接受率升档 | ⏸ 等真实数据 | 引擎与分级在（AutonomyGate L0–L4）；升档阈值需 TestFlight 数据标定 |
| V8 | 外部执行（订阅取消/账单谈判） | ❌ 刻意不做 | 需外部系统与合规评估（审阅共识 P2） |
| V9 | iCloud 同步/家庭共享 | ❌ 刻意不做 | PRD v1.5；需付费账号能力验证 |
| V10 | 多币种净值增强 | ✅ 已交付 | 多币种记账/折算/单笔汇率校正（U1–U5）+ **外币余额并入净值**：`BalanceSheet` 新增 opt-in 折算（`foreignRates`）：正余额计资产、负余额（外币卡）计负债，小数位差由 FXConversion 统一补；拿不到汇率的币种**不折算、只列名**（`foreignUnconvertedCurrencies`），卡片显示「净值（含外币折算）」+ 逐行折算值与汇率；空汇率表 = 与旧口径完全一致 |

**因此"可做且无需外部输入"的代码项已清零。** 剩余三项都需要人/资源决策：
① ASC App 记录 + TestFlight（付费账号）；② 转发服务端（relay）部署（服务器/备案）；
③ 真实用户数据（V7/置信度阈值标定）。
