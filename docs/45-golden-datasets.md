# 45 · 五套 Golden Dataset（审计 §九 验收标准）

审计要求：**不只验证代码不崩溃，还要验证财务结论正确**。每套数据集一份可读、可审、可增补的 JSON，
放在 `Tests/YuzhangFinanceTests/GoldenCases/`，由 `GoldenDatasetsTests` 加载并跑整套引擎。

| # | 数据集 | 文件 | 测的是什么 | 用例数 |
|---|--------|------|-----------|--------|
| 1 | Ledger & Financial Truth | `ledger_truth.json` | 现金流（收入/支出/净额/退款）、退款超过原始支出、转账中性、分类榜 | 3 |
| 2 | Financial Forecasting | `forecasting.json` | 支出预测 P50、事件驱动现金流（月中最低点/透支日/期末）、校准记分卡（覆盖率/偏差/方向/区间倍数） | 3 |
| 3 | Personal Model | `personal_model.json` | 收入规律（regular / irregular / 样本不足）、月均归一化、画像（周末强度、观察充分度） | 4 |
| 4 | Decision & Planning | `decision_planning.json` | 多目标可行性（截止日优先/缺口）、债务优化（雪崩 vs 雪球 vs 只还最低、还不清）、安全可花 | 4 |
| 5 | Agent Execution & Recovery | `agent_execution_recovery.json` | 槽位渲染、语义归属拦截、数字防火墙、证据保留 | 4 |

另有既有的 `nl_record.json`（NL 记账解析 33 条，`GoldenRunnerTests`）。

## 怎么增补

1. 在对应 JSON 的 `cases` 里加一条（id 用 `前缀-序号-描述`）。
2. 期望值必须**能从口径复算出来**（不接受"跑一遍把输出抄进去"——那是拍照，不是 golden）。
3. 跑 `swift test --filter GoldenDatasetsTests` 一次列全偏差。

## 纪律

- `feasible: false` 的目标要有差额与差额对象；`irregular` 收入不给下次到账日期；样本不足的月均必须为 nil/缺省（禁假精确）。
- 预测/回测同一口径：外币按写入时快照折算、退款抵支出、单日下限 0、只算完整天。
- 数字防火墙之外还要过语义归属（收入与支出说反 → 整条拒绝）。
