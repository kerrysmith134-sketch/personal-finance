# 03 · SQLite Schema 与迁移规范

来源：Sprint 74 §24–37（154512–154736）、Sprint 75 §12–34（156615–157142）、Sprint 76（158129–158668）。

## 1. 总原则

- P0 约 **29–45 张核心表封顶**；禁止 per-Agent 建表（`forecast_agent_table` 之类一律否决）
- SQLite PRAGMA：`journal_mode=WAL`、`synchronous=FULL`、`foreign_keys=ON`、`busy_timeout=5000`
- 所有写经 DatabaseActor 串行化；金融写在 `BEGIN IMMEDIATE` 事务内按 12 步契约执行（见 docs/02 §6）
- **核心查询字段禁止 JSON 化**：amount/currency/account_id/occurred_at/status/type/deadline/ledger_version 必须结构化列；JSON 仅限 AI 元数据、配置、解释、弹性 payload（157104–157138）
- Snapshot 是缓存/回放优化，不是真值

## 2. Migration 001（本仓库已实现的基线）

`Migrations/001_initial.sql` —— Truth 表族（7 张）+ Ledger 版本表：

| 表 | 说明 |
|---|---|
| `accounts` | id/name/type/currency_code/is_default/status |
| `transactions` | amount_minor 恒正 + CHECK(amount_minor>0)、type/status 枚举 CHECK、FK accounts |
| `transaction_operations` | `idempotency_key TEXT UNIQUE` —— 幂等兜底（P0 critical safety table） |
| `economic_events` | transaction_id FK、event_type |
| `economic_effects` | event_id/account_id FK、effect_direction、amount_minor |
| `ledger_metadata` | 单行版本表 `CHECK(id=1)`，`current_version` 原子递增 |
| `categories` / `merchants` | **蒸馏补充**：冻结版 DDL 漏列（transactions 有 FK 目标但无建表）；扁平分类（无层级），商户表承载 merchant→category 学习 |

后续迁移按 Sprint 74 §36 序列：002_accounts → 010_learning（goals/memory/ai_runtime/actions/learning 等表族随 Phase 3/5 加入）。

## 3. 表族规划（Phase 3+ 逐步落地，156522–154612）

```
Truth      accounts transactions transaction_operations categories merchants
           currencies fx_rates economic_events economic_effects ledger_metadata
World      account_balances financial_snapshots financial_change_events transfer_links
Personal   memories memory_evidence behavior_patterns preferences personal_model_versions
Decision   goals goal_progress scenarios scenario_runs decision_records
Action     plans work_items actions action_executions
AI Runtime ai_runs ai_tool_calls agent_tasks runtime_events checkpoints
Trust      evidence audit_events permissions
Learning   experiences learning_candidates learning_evaluation_runs model_versions
```

关键表（冻结 DDL 摘录，全文见原文 156615–157142）：

- `transactions`: `id TEXT PK, account_id FK, type, amount_minor INTEGER CHECK(amount_minor>0), currency_code, occurred_at, merchant_id, category_id, note, source, status, created_at, updated_at` + 索引 occurred_at/account/category/merchant
- `transaction_operations`: `idempotency_key TEXT NOT NULL UNIQUE`（DB 约束兜底幂等，应用层不信任内存判重）
- `financial_snapshots`: `ledger_version, snapshot_at, payload BLOB, schema_version` —— 只作 cache/replay optimization
- `memories.confidence REAL` 可存库（模型元数据，非 monetary truth）
- `audit_events`: actor/action/target/result/metadata —— 不是 debug log，长期可审计
- `permissions`: principal/capability/scope/status/valid_from/valid_until/version —— 「确认一次 ≠ 永久授权」

## 4. 迁移纪律（154685–154736）

- 版本化顺序执行，禁止 App 启动时「自动猜结构」或「顺便偷偷修数据库」（Fail Closed：invariant 不过就拒绝启动写入）
- 每个迁移 = Forward + Validation + Rollback Strategy + Data Transformation
- 必测：vN→vN+1→vN+2 升级 + 历史数据 replay
- 数据退出：Current Truth / Historical Audit / Derived Artifact 三分；删除级联有明确语义（Correction ≠ Delete）

## 5. 实现现状

- `YuzhangData/SQLiteDatabase.swift`：系统 SQLite3 最小封装（零外部依赖、构建可复现；GRDB 可后续替换，接口不变），PRAGMA 已按 §1 冻结
- `YuzhangData/Migrations.swift`：迁移执行器（user_version 版本化、Fail Closed、新库报错拒绝写入），001 基线与 `Migrations/001_initial.sql` 同步维护
- `YuzhangData/LedgerStore.swift`：actor，`record(command)` 实现 12 步事务契约（BEGIN IMMEDIATE：幂等→校验→交易→事件→效应→版本递增→审计→COMMIT，失败整体回滚）
- 事件工厂 `EconomicEventFactory` 位于 Domain（纯函数，Data/Finance 共用——Data 不依赖 Finance，维持冻结依赖图）
- Repository：协议随 Phase 2 需要补充；当前 LedgerStore 即统一读写入口
