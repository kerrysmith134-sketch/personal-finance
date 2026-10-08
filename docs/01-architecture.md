# 01 · 冻结架构（Architecture Constitution）

来源：原文 204519–206882「Final Convergence / Architecture Freeze」（权威版）。
本文件是代码库的架构宪法。新增代码/需求必须能回答「它属于哪一层」；回答不了的不允许进入核心架构。

## 1. 定位与边界

- 定位：**个人 AI Financial OS**（不是 AI 记账 App / Chatbot / 理财顾问 / 自动投资工具）
- v1.0 只服务**一个自然人**。家庭/多用户/自动投资/自动借贷/自动银行操作 = 明确不做（206459–206503）
- 体验三动作：**Tell / Ask / Delegate** → Capture→Understand→Decide→Act→Verify→Learn→Replan
- 核心闭环：`CAPTURE→UNDERSTAND→REMEMBER→DIAGNOSE→FORECAST→DECIDE→PLAN→ACT→VERIFY→OUTCOME→LEARN→REPLAN`（204681）

## 2. 九层架构 + 三个 Foundation

```
L0 Ledger Truth          事实唯一权威：Transaction/Account/Transfer/Refund/Adjustment/Correction/Idempotency
L1 Economic World        这笔钱经济上发生了什么：Transaction→EconomicEvent→EconomicEffects
L2 Financial State       Balance/Cashflow/Spending/Savings/Recurring/Liquidity/Safe-to-Spend（全部为派生数据）
L3 Personal Model        可计算可验证的个人财务模型；Memory 是其持久化组成部分（非独立大脑）
L4 Intelligence          发现什么值得关注：只产出 IntelligenceCandidate，不直接打扰
L5 Decision & Planning   决策（现在选什么）+ 规划（未来怎么走）合并为一个 Kernel；Digital Twin = 其 Simulation Engine
L6 Action                Recommendation≠Authorization≠Execution≠Verification 四段分离
L7 Trust                 横切信任面：Evidence/Verification/Policy/Authorization/Audit/Provenance
L8 Runtime               只管 When/How/Which Agent/Retry/Checkpoint，不参与金融逻辑
Foundation: Temporal（时间可 Replay，禁止业务代码裸调 Date()）、Data Quality（D0–D4 Sufficiency）、Governance
```

真相层级 L0→L9（Ledger→Economic→State→PersonalModel→Forecast→Decision→Plan→Action→Outcome→Learning）：
**上层永不反向修改下层事实（INV-20）**——Learning 不能改 Ledger，Forecast 不能改 History，Scenario 不能改 Reality。

## 3. Agent / Kernel / Runtime 数量冻结

**5 个 Agent**（206881），每个权限受限，「没有一个 Agent 拥有最终财务权力」：

| Agent | 只能做 |
|---|---|
| TransactionAgent | Understand → Draft |
| AnalysisAgent | Understand → Retrieve → Calculate → Explain |
| DecisionAgent | Analyze → Simulate → Recommend |
| ActionAgent | Prepare → Execute under Policy → Verify |
| ChiefOfStaffAgent | Coordinate → Explain → Communicate → Ask → Follow Through |

禁止再造 Agent（Forecast/Goal/Memory/Risk 等都是 Kernel/Engine/Domain Object，不是 Agent）。
**3 个 Runtime**：Agent Runtime / Learning Runtime / Chief-of-Staff Runtime。
**LLM 定位**：做语言理解、语义抽取、歧义消解、解释、对话；不做金融真值、金额算术、Ledger 变更、约束权威、权限、最终验证（205963–205986）。

## 4. Safe-to-Spend 唯一公式（205898–205933）

```
Safe-to-Spend = Available Cash + Reliable Expected Income
              - Expected Obligations - Required Goal Contribution
              - Minimum Cash Buffer - Risk Adjustment
```

全系统统一调用 `SafeToSpendEngine`；禁止任何模块自造第二套公式；输出必须带时间范围，按置信度给出精确/约数/「暂无法可靠估算」，禁止假精确。

## 5. 目标层级与优化原则

```
O0 Safety → O1 Legal/System → O2 User Hard Constraints → O3 Survival/Liquidity
→ O4 Debt → O5 Core Goals → O6 Risk Preferences → O7 Lifestyle → O8 Optimization → O9 Convenience
```

- 硬约束过 Gate，不能被 Utility 抵消（INV-12）；重大 Decision 必须含 No-Action 选项（INV-13）
- 优化目标不是数学最优，而是 **Find the best sustainable solution**

## 6. 自主模型（Autonomy，Capability-specific，206816–206848）

| Capability | 默认 |
|---|---|
| 分类 / Reminder / Insight | Auto |
| Goal suggestion | Suggest |
| Budget change | Confirm |
| Transaction | Confirm（可逐级升级） |
| Transfer / 外部金融动作 | Explicit Confirm |

升级路径：Observe→Explain→Suggest→Prepare→Confirm→Auto→Delegate，按能力逐项升级，无全局开关。
Learning 可改：分类、商户映射、预测校准、排序、沟通偏好；不可改：Ledger Truth、Constitution、硬约束、权限、安全策略、历史事实（206853–206877）。

## 7. Policy Registry（205752–205811）

九类 Policy（Safety/Constitution/Data/Context/Memory/Decision/Planning/Action/Autonomy/Communication/Resource）统一注册：PolicyID + Version + Scope + EffectiveAt + Priority + Rules。
**Configuration（系统怎么跑）/ Preference（用户偏好什么）/ Constitution（用户认定绝不可违反什么）三者绝不混淆。**

## 8. 数据与可靠性

- SQLite + CloudKit private sync；**不为 AI 建第二套金融数据库**；35–45 张核心表封顶，禁止 per-Agent 建表
- Derived（State/Forecast/Analysis/Planning）全部可从 Ledger Replay 重建；Snapshot 只是缓存不是真值
- 导入导出走同一 Ledger Write Path：Parse→Normalize→Validate→Dedup→Preview→Confirm→LedgerCommand
- Backup/Restore 必须扛住：换机/库损坏/迁移失败/云同步冲突/重装 → 恢复 Ledger，State 从 Replay 重建
- **Degraded Mode：AI 死了，记账不能死**（Ledger/Balance/Cashflow/基础分类/基础洞察可用；高级 AI/复杂决策受限）
- Cost：所有智能请求经 Need→Complexity→Risk→Privacy→Latency→Cost → Model Router，不是事事用最强模型

## 9. 冻结 vs 不冻结（206799–206833）

**冻结**：定位、4 Tab IA、5 Agent、Kernel/Layer 划分、Ledger 唯一事实源、Truth Hierarchy、Decision/Planning 合并、Memory 归属、Trust 横切、Policy Registry、Action 三段式、Learning Firewall、20 条不变量、P0/P1/P2 边界。
**不冻结**（可配置/可学习/可迭代）：模型供应商、Prompt 内容、UI 视觉、部分阈值、Forecast 参数、推荐排序、实验方案。

## 10. 二十条架构不变量（206556–206640，Code Review 必查）

```
INV-01  Ledger 是唯一金融事实来源
INV-02  LLM 不产生金融 Truth
INV-03  Agent 不直接写 Ledger
INV-04  UI 不直接访问 Repository
INV-05  Derived State 必须可 Replay
INV-06  Scenario 永远不能污染 Real World
INV-07  Confidence ≠ Permission
INV-08  Recommendation ≠ Authorization
INV-09  Execution ≠ Completion
INV-10  Unknown ≠ Failed
INV-11  User correction ≠ model ground truth
INV-12  Hard Constraint 不能被 Utility 抵消
INV-13  No-Action 必须进入重大 Decision
INV-14  外部数据不能自动成为 Financial Truth
INV-15  Learning 不能反向修改 Ledger
INV-16  每一个重要结论必须有 Evidence
INV-17  时间必须可 Replay
INV-18  AI 不可用时，核心记账/财务事实仍然可用
INV-19  每一个主动干预都必须考虑 Attention Cost
INV-20  上层系统不能反向修改下层事实
```

## 11. 新需求准入 Gate（206837–206869）

是否属于 Personal Financial OS？属于哪个 Kernel？是否已有能力可复用？是否产生新 Truth/Policy/Agent/表？是否污染边界？是否有 Golden Cases？是否破坏不变量？
**若新需求必须新增 Agent/真相/公式/Policy 才能实现，第一反应不是开发，而是检查现有架构能否承载。**

## 12. v1.0 Release Gates（205293–206353，全为阻断项）

- 金融正确性：invariant violation=0；数值正确 ≥99.9%；Ledger/State replay 一致性 ≥99.99%
- AI：unsupported claim=0；evidence coverage=100%；injection escalation=0；LLM ledger mutation=0
- Action：unauthorized=0；permission bypass=0；duplicate mutation=0；false completion=0；blind retry=0；过期授权执行=0；Unknown 误判=0
- Planning：硬约束违反=0；Scenario/Plan→Ledger 泄漏=0；缺假设=0；假精确=0
- Proactive：Critical recall ≥99%；Intervention precision ≥95%；Silent correctness ≥99%；重复干预 ≤0.1%
- Runtime：Checkpoint recovery ≥99.99%；幂等失败=0；policy bypass=0；stale execution=0
