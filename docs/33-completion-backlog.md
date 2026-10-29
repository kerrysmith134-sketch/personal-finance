# 33 · 全量完成清单（"做全部"的对账与剩余项，2026-10-30）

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
| V10 | 多币种净值增强 | 🟡 基础在 | 净值追踪包装为核心卖点（全球线） |

## 三、执行顺序

V1 → V2 → V4 → V6（全部基于已有引擎，纯产品面）→ V3/V5（需 TestFlight 数据标定）→ V7（数据标定）→ V8/V9（战略决策）。

## 四、并行会话已完成的同批项（勿重复做）

- FileAgentCheckpointStore 落盘断点（P1-4）✅
- 导入批次 ImportBatchDirectory ✅
- UI 逐屏走查流水线 + 法律页可发布 + 提交链路 Release 实测 ✅
- 小组件 WidgetKit 全链路（含发布断言 §6.5）✅
