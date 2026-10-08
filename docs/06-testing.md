# 06 · 测试体系（Golden / Property / Release Gates）

来源：Sprint 74 §61–67（155350–155548）、最终冻结版 §62–63（206357–206405）、Sprint 75 五条验收线（157746–157899）。

## 1. 五层测试 + 发布后三层

```
L1 Unit  L2 Property  L3 Golden  L4 Integration  L5 End-to-End
发布后：Shadow → Canary → Production Monitoring
```

测试目录：DomainTests / FinanceTests / TrustTests / AITests / RuntimeTests / LearningTests / IntegrationTests / ReplayTests / PropertyTests / GoldenTests / UITests。

**LLM 一律 Mock（MockLLMGateway 固定 input→structured output）——模型随机性绝不进入测试不确定性**。

## 2. Golden Case 体系（配额冻结，206357–206381）

统一 JSON 格式 + 统一 Runner（一次可跑几千条），禁止散落成几万个 XCTest：

```json
{
  "id": "TX-001",
  "input": "昨天晚上Uber花了35美元",
  "referenceDate": "2026-10-08",
  "expected": { "type": "expense", "amount": 3500, "currency": "USD", "merchant": "Uber" }
}
```

最终总量约 **4,500–5,000**（Ledger 500+ / TransactionAgent 200+ / World-State 300+ / PersonalModel 200+ / Analysis 200+ / Decision 300+ / Planning 300+ / Simulation 300+ / Action 300+ / Chief-of-Staff 1000+ / Trust-Security 300+ / Integration-E2E 500+ / Adversarial 500+）。

**分阶段建设（本项目裁决，避免一次吃成胖子）**：
- Phase 1：Ledger 500 条 + Property Tests
- Phase 2：NL 记账 300–500 条（中文优先，覆盖原 PRD 15 条基准用例 + 国内外场景扩充到 200 条测试集）
- Phase 3+：Analysis/PersonalModel → 后续各类按 Phase 递增

## 3. 核心 Property（金融系统必备，随机生成 + 不变量验证）

| Property | 断言 |
|---|---|
| **Replay 一致性** | `FinancialState(replay(Ledger)) == IncrementalState` |
| **Transfer Neutrality** | 转账后 Income/Expense/Net Cashflow 不变 |
| **幂等** | 同一 idempotencyKey 执行两次 → 恰好一个 side effect，第二次返回第一次结果 |
| **Scenario Isolation** | 跑 Scenario 永不改变真实 Ledger |
| 金额恒正 | 任何路径不产生负 Money（方向在 Effect 层） |

## 4. 五条工程验收线（实现顺序纪律，157746–157899）

1. 先 Domain→SQLite→Repository→TransactionService→EconomicEvent→Engine→State —— **Truth 不可靠前不做 AI**
2. NL→Transaction→State 通了才做 Memory/Forecast/Goal
3. State+PersonalModel+Forecast+Goal 齐了才做 Decision
4. Decision+Action+Verification 齐了才做 Autonomy
5. Outcome+Evaluation+Learning+Rollback 齐了才做 Self-learning

**不要一开始就做自主 AI CFO。**

## 5. 本仓库已落地的首批测试

- `MoneyTests`：加/减/乘、币种不匹配抛错、恒正约束、minor units
- `TransferNeutralityTests`：转账前后 Income/Expense/净现金流不变
- `IdempotencyTests`：同 key 两次 record → 单笔交易
- `ReplayTests`：增量状态 == 全量重放状态（随机操作序列，固定种子）

## 6. Phase 门禁（合并到 main 的最低要求）

- 全部测试绿；新增金融写路径必须带对应 Golden/Property Case
- INV 清单抽查（docs/01 §10）：PR 描述必须声明未违反哪些不变量或如何保证
- Release Gates（docs/01 §12）作为 v1.0 DoD，逐项验收
