# 30 · 账本可靠性整改（Ledger Reliability）执行记录

来源：ChatGPT《语账代码级审计（阶段性收敛）：Financial OS 核心账本可靠性整改总方案》
（`~/Downloads/ChatGPT_PRD与AI产品评估_20261027-1207.md`，2026-10-26；107 条 P0 收敛为 6 项 P0 + 5 项 P1，分 A→D 四阶段）。

本文件只记录**已落地的契约与证据**，不记录计划。逐条核实结果见：

- [audit-verify-a.md](audit-verify-a.md)（第 1–8 轮，25 条 P0）
- [audit-verify-b.md](audit-verify-b.md)（第 9–16 轮，43 条 P0）
- [audit-verify-c.md](audit-verify-c.md)（第 17–28 轮，53 条 P0）

> 核实口径：以 `git HEAD` 为基线逐条 grep；"已修"必须有当前代码行号作证。
> 三份报告合计：**仍存在 102 条**（去重后约 95 个独立问题），误报 5 条。

---

## 阶段 A：账本原子性（2026-10-27 完成）

审计的核心判断是对的：**关键写入只要有一行"安静地没写成"，账本就会以看起来完整的样子提交。**
阶段 A 的目标就是消灭这类"安静的半成品"。

### A-1 冲销关系链进入事务（`correct(.reverse)`）

- **修前**：`INSERT INTO transaction_relations` 在 `COMMIT` **之后**执行。插入失败 → 交易已标为
  `reversed`、事件已作废、版本已推进，但关系链丢失，且不会回滚。
- **修后**：关系链与状态、事件作废、审计、版本推进在**同一个 `BEGIN IMMEDIATE`** 内；
  提交前再由 `assertCorrectionInvariants` 复核（状态 / 事件全作废 / 关系链恰好 1 条 / 版本已推进）。
- 状态检查也从"事务外预检查"改为**事务内重新读取**（`fetchTransactionLocked`），
  消除并发冲销写出两条关系链的窗口。

### A-2 `amend()` 去事务内挂起 + 内容化幂等键

- **修前**：`BEGIN IMMEDIATE` 之后调用 `await fetchAccounts()`（写锁被 actor 跳转拖住）；
  幂等键是 `amend-<txID>-<秒级时间戳>`，同秒两次不同编辑会撞键、隔一秒重试会变成两笔；
  且该键从未写入 `transaction_operations`，实际没有幂等效果。
- **修后**：
  - 账户/原记录在**事务之前**读完；事务内只做同步复核与写入；
  - 幂等键由**编辑内容**决定（交易 + 类型 + 金额 + 币种 + 账户 + 对象账户 + 时间 + 商户 + 分类 + 备注）；
  - 键写入 `transaction_operations`，重试直接返回同一笔替换交易；
  - **幂等查找早于状态检查**（重试时原记录已是 reversed，否则会被 `correctionNotAllowed` 挡掉）；
  - 提交前 `assertAmendInvariants`：原记录已冲销、原事件全作废、替代交易与效应存在、关系链 1 条、版本已推进。

### A-3 唯一的版本推进点

```swift
// Sources/YuzhangData/LedgerStore.swift
@discardableResult
func advanceLedgerVersionLocked() throws -> Int64
```

- `UPDATE ledger_metadata SET current_version = current_version + 1 WHERE id = 1`
  **影响 0 行时 SQLite 不报错**——这是"版本没推进却当成成功"的入口。
- 现在校验 `sqlite3_changes == 1`，否则抛 `LedgerError.invariantViolation` 并回滚。
- 记账 / 冲销 / 编辑三条写入路径统一走它。

### A-4 幂等：重试 vs 冲突

- `assertSameRequest`：同键必须**同财务内容**，否则抛 `LedgerError.idempotencyConflict`。
  修前"同键一律返回旧交易"，用户改了金额再点一次会被静默吞掉。
- **指纹故意不含 `source`**：来源（App/Siri/文字/语音/小票）不是财务内容；
  同一句话从两个入口进来必须去重（`TwoProcessWriteTests` 就是这条）。
  这一步是改严之后被既有测试逼出来的口径，写在这里防止以后又被"加回去"。

### A-5 提交前不变量

`assertRecordInvariants`：交易行存在、经济事件未作废且唯一、效应条数 ≥1（转账恰好 2）、
版本与本次推进一致。任何一条不满足 → 抛错 → 整笔回滚。

### 故障注入测试（`Tests/YuzhangDataTests/LedgerAtomicityTests.swift`，7 条）

| 测试 | 注入的故障 | 断言 |
| --- | --- | --- |
| `testVersionAdvanceFailureRollsBackWholeRecord` | `BEFORE UPDATE ON ledger_metadata → RAISE(IGNORE)`（影响 0 行） | 抛 `invariantViolation`；交易行 0 条 |
| `testReverseRollsBackWhenRelationInsertFails` | `BEFORE INSERT ON transaction_relations → RAISE(ABORT)` | 冲销失败；交易仍 `active`；版本不变；事件未作废 |
| `testReverseWritesRelationInsideTransactionAndAdvancesVersion` | — | 版本 +1；状态 `reversed`；关系链 1 条 |
| `testSameKeySameContentReturnsOriginalWithoutNewRow` | — | 同键同内容返回同一笔，只有 1 行 |
| `testSameKeyDifferentContentThrowsConflict` | — | 同键不同金额 → `idempotencyConflict`，不写入 |
| `testAmendIsIdempotentForSameContent` | — | 同内容重试回到同一笔替换交易，只有 1 笔有效 |
| `testAmendAdvancesVersionAndWritesRelationAndVoidsOriginal` | — | 版本 +1；原记录冲销；关系链 1 条；原事件全作废 |

> 为了注入故障，`LedgerStore` 增加了两个 **internal 且仅在 `@testable` 可见**的入口
> （`executeForTesting` / `rowsForTesting`）。它们不进入公开 API。

---

## 批次 2：让"读取失败"不再伪装成"没有数据"（2026-10-27 完成）

阶段 A 管住的是"写不完整"，这一批管住**"读不完整"**——审计核实报告里最该先修的两条都在这。

| 编号 | 修前 | 修后 | 测试 |
| --- | --- | --- | --- |
| **A-06** | `queryRow`/`rows` 把 `SQLITE_DONE` 与**错误码**都当"没数据"；`rows` 末次返回码不保存，出错会返回**部分结果** | `switch sqlite3_step`：ROW 解码 / DONE 收尾 / 其余抛 `DatabaseError.executionFailed`；`rows` 记录末次 step，非 DONE 抛错 | `testEmptyQueryIsStillNotAnError`（空结果仍然是空，不是错） |
| **C-02 / A-09** | `refresh()` 用 `(try? fetch…) ?? []` 四连 + `version ?? 0`；一次读取失败 → 用"零余额 + 空账本"重建首页/结论/Widget | 四类核心数据读全才发布；失败则**保留上一份成功快照**、`refreshState = .failed`、给用户明说"这是上次的数据"；不构建结论、不写 Widget | App 宿主测试 `testRefreshKeepsLastSnapshotWhenReadFails`（`ALTER TABLE … RENAME` 真实注入读取失败） |
| **A-15** | `restoreBackup` 写入全套账本数据，但**从不推进 `current_version`** | 有新增（`insertedTotal > 0` 或个人化数据）→ `advanceLedgerVersionLocked()`；无变化不推进（版本单调性不被空操作打破）；`RestoreReport.resultingLedgerVersion/advancedLedgerVersion` 如实回报 | `testRestoreAdvancesLedgerVersion`（首次 +1；重复导入不变） |
| **A-14** | `calibrateBalance` 用 `replay(accounts: [account], events: 全量)`——只要用户有第二个账户或有转账，`replay` 必抛 `unknownAccount`，**校准对多账户用户完全不可用**（既有测试只测单账户，正好漏掉） | 重放传**全部账户**；幂等键由内容决定（账户 + 目标余额 + 校准前余额），不再用秒级时间戳 | `testCalibrationWorksWithMultipleAccountsAndTransfer`（两账户 + 一笔转账后校准成功，另一账户不受影响） |
| **A-21** | 校准差额 `expected - current` 与 `abs(delta)` 无溢出保护（`Int64.min` 会 trap） | `subtractingReportingOverflow` + `delta.magnitude`；溢出抛新增的 `LedgerError.amountOverflow`（不截断、不写出"看起来正常"的金额） | `testCalibrationOverflowIsRejectedNotTruncated` |

为注入读取失败，`AppModel` 增加一个 **internal（仅 `@testable` 可见）** `ledgerStoreForTesting()`；
与阶段 A 的 `executeForTesting/rowsForTesting` 同一原则：测试能力不进入公开 API。

## 阶段 B（第一步）：统一经济事件语义（P0-2，2026-10-27 完成）

审计的核心主张：**同一套领域规则必须贯穿手动记账 / AI 记账 / 导入 / 恢复 / 迁移**，
不能各写一套。此前有三种"安静的降级"，全部不报错、只让账本看起来正常而事实是错的：

| 降级 | 修前 | 修后 |
| --- | --- | --- |
| 未知事件类型 → `.adjustment` | 工厂 `?? .adjustment`；**读取路径**同样 `?? .adjustment`（读进来变成一笔改余额的校准） | 工厂：映射失败抛 `invariantViolation`；读取：**隔离 + 分类上报**（`IntegrityReport.unknownEventTypes`），绝不改写 |
| 缺失效应 → 空数组 | 读取时 `effectsByEvent[...] ?? []` 直接放行（事件存在却不动余额） | 读取：`eventsWithoutEffects` 隔离上报；写入：`noEffects` 直接拒绝 |
| 形状/方向/币种无统一断言 | 校验散落在工厂与各调用点 | `EconomicEventValidator.writeIssues`：效应非空、金额 >0、账户已知、币种匹配、方向与类型一致、转账双边（金额相等/账户不同）、事件↔交易引用一致 |

**新增类型**：`Sources/YuzhangDomain/EconomicEventValidator.swift`
（`writeIssues` 供写入路径严格拒绝；`readRejectionReason` 供读取路径隔离上报——两者刻意分开：
新数据不许带病进入账本，历史坏数据不能因为今天变严就读不出来）。

**接线**：
- `LedgerStore.recordDetailed`：工厂产出事件后、写库前校验，任何 issue → `invariantViolation` + 回滚；
- `LedgerStore.amend`：编辑产生的新事件走同一道校验；
- `LedgerStore.fetchEvents`：未知类型/空效应隔离，`IntegrityReport` 分类计数（供 P0-3 的完整性传播消费）。

**测试**：
- `Tests/YuzhangDomainTests/EconomicEventValidatorTests.swift`（11 条：合法支出/转账不误杀，
  空效应、方向错、转账单边、转账双边不等、币种不符、非正金额、交易引用不一致各被拒绝；
  读取路径的未知类型/空效应判定）
- `Tests/YuzhangDataTests/EventIntegrityIsolationTests.swift`（3 条：真实注入 `event_type='mystery'`
  与删除 effects → `fetchEvents()` 不含该事件、**不出现 `.adjustment`**、计数分到对应类别；
  干净数据零隔离）

## 阶段 C（第一步）：财务状态快照与完整性传播（P0-3，2026-10-27 完成）

审计主张：**每份财务状态都必须能追溯到确定的账本版本，并携带"是否完整"**；
上层不得把"重放时静默跳过了几条"藏起来，再当成确定事实发布。

### 新增契约

```text
FinancialSnapshot（Sources/YuzhangFinance/FinancialSnapshot.swift）
├── id / ledgerVersion / computedAt
├── balances: [AccountID: Int64]        ← 唯一来源：FinancialStateEngine.replay
├── cashTotalMinor                      ← 本位币、在用（非归档）现金类账户合计
├── completeness: complete | degraded | unknown
├── integrity: LedgerIntegritySummary   ← 从 Data 层 IntegrityReport 传播过来
└── findings: [String]                  ← 给用户/日志的人话
```

`LedgerIntegritySummary` 放在 **Domain**（`Sources/YuzhangDomain/LedgerIntegritySummary.swift`）：
Finance 与 Product 都需要知道"有没有隔离过坏行"，但都不能依赖 Data。
Data 的 `IntegrityReport.summary` 负责转换。

### 修掉了什么（A-02 的一半）

`SafeToSpendInputBuilder` 此前的可用现金是：

```text
现金类账户「期初余额」之和 + 本月净现金流
```

**跨月必然偏**（上月结转被丢掉），**校准 adjustment 不进这个口径**（越校准越偏）。
现在改为消费快照的 `cashTotalMinor`（逐事件重放，含全部历史与校准方向）。

### 完整性门（P0-3 + C-08 的前半）

`SafeToSpendEngine.compute` 新增三条规则：

| 完整性 | 行为 |
| --- | --- |
| `.unknown`（没有可信快照 / 版本对不上 / 重放失败） | 返回 `.insufficientData`——**宁可不答，也不给错数** |
| `.degraded`（有坏行被隔离） | 最多 `.approximate`，**永不 `.exact`** |
| `.complete` | 沿用原口径（六项齐全才 `.exact`） |

同时把求和改成 `multipliedReportingOverflow` + `addingReportingOverflow`，
任何一步溢出都返回 `.insufficientData`，不再出现"看起来正常的溢出数字"（审计 P0-5 的一部分）。

### 接线

- `AppModel.refresh()`：读全核心数据后构建快照（`fetchEvents` + `integrityReport().summary`）；
  构建失败 → `financialSnapshot = nil`（**不保留旧快照**：旧版本余额用在新数据上比没有数字更危险）；
- `makeHomeState`：只有 `snapshot.ledgerVersion == 本次 version` 才交给构建器；
- `QuickRecordIntent`（Siri）：同一口径构建快照，读不到事件/构建失败 → 引擎拒绝给数；
- 归档账户不再计入"可用现金"（审计 C-03），但其余额仍保留在 `balances` 里供重放。

### 测试

- `Tests/YuzhangFinanceTests/FinancialSnapshotTests.swift`（4 条）：
  跨月结转 + 校准方向正确（100k+50k−12k+300=138.3k）/ 完整性传播为 degraded /
  多币种与归档账户不计入合计 / 合计溢出抛 `amountOverflow`
- `Tests/YuzhangFinanceTests/SafeToSpendCompletenessTests.swift`（5 条）：
  unknown 拒绝给数 / degraded 永不给 exact / complete + 六项齐全给 exact /
  构建器漏传快照 → unknown / 传快照后上月结转计入（修前会得到 100000）

## 阶段 C（第二步）：财务结论发布门（P0-4，2026-10-27 完成）

审计指出的缺口不是"某个公式错了"，而是**同一个不完整账本在不同入口得到互相矛盾的
"确定性"结论**：Safe-to-Spend 照算、决策引擎照样说"买得起"、Ask 照样回答。

### 新增契约

```text
FinancialConclusionGate（Sources/YuzhangFinance/FinancialConclusionGate.swift）
verdict(for: FinancialSnapshot.Completeness)
  complete → verified     可以给确定结论
  degraded → provisional  只能给暂定结论（必须标注）
  unknown  → blocked      禁止发布确定性结论

Verdict.allowsAssertiveNumbers / allowsAnyConclusion / disclosure
```

### 接线

| 入口 | 行为 |
| --- | --- |
| Safe-to-Spend | `compute` 改由门控决定：blocked → `insufficientData`；provisional → 最多 `.approximate`；verified 才可能 `.exact` |
| DecisionEngine | 新增 `availableCashMinor` + `dataCompleteness`：blocked 时只输出"为什么给不了"（仅 No-Action 选项，无 feasible）；provisional 时 headline 标「暂定」、`现在买` 不再是 `.feasible`、caveats 带解释 |
| ScenarioEngine | 新增 `availableCashMinor`：What-if 的起点现金也来自快照，不再用"期初 + 本月净流" |
| App（Ask 路由） | 决策与情景都传快照值；**版本不一致的快照视为不可信**（门控拦成 blocked） |

### 一并收掉 A-02 的其余两个引擎

`DecisionEngine` 与 `ScenarioEngine` 的可用现金此前都是"现金类账户期初余额 + 本月净流"
（与 Safe-to-Spend 同一个病）。现在三者都优先消费快照现金，旧口径仅作为调用方没传时的兼容回退。

### 关于 C-07（硬门必须控制 verdict）

已把 `hardGate.blocked` 纳入"现在买"的分支：即使 `buyable >= 0`，硬门失败也不会标 `.feasible`。
但**验证报告指出的可达性同样成立**：按当前公式，`buyable >= 0` 时硬门几乎不可能失败
（`buyable` 已经扣掉义务与节奏），可达窗口只有 ≤15 minor units 的取整差。
所以这条是**防御性修正 + 语义正确化**，没有为它编造一个不可达的测试。

### 测试

`Tests/YuzhangFinanceTests/ConclusionGateTests.swift`（7 条）：
门控映射 / 只有 verified 允许确定数字 / 硬门阻断任意等级 /
决策在 unknown 时只给解释且无 feasible / degraded 时标"暂定"且无 feasible /
complete 时正常给 feasible / 情景消费快照现金（与旧口径结果不同）。

> 未完成（下一轮）：Ask 的证据门控（C-12）与 Agent 侧结论发布；C-08 的
> "确实没有固定支出" vs "义务未知" 的区分。

## 阶段 D（第一步）：退款/报销冲抵可追溯（P0-6）+ 重放溢出（P0-5 收尾）

### P0-6：退款分配从"启发式猜"变成"可校验的事实"

**修前**：`linkReimbursement` 先读全量交易做启发式匹配，然后直接写关系链。问题有四个，
而且都不报错：

| 问题 | 后果 |
| --- | --- |
| 匹配在事务外、写入在事务内，中间没有复核 | 匹配后目标被作废/被别的退款冲走 → **连错一笔，两笔账都错** |
| 没有币种校验 | 人民币支出可以被美元退款"冲抵" |
| 没有超额校验 | 退款 ¥5000 可以冲抵 ¥1498 的支出 |
| 写入不推进账本版本（与 restore 同一类 bug） | 冲抵后内容变了但版本没变，缓存/Widget 继续用旧判定 |
| 重试会再匹配一次并**再写一条关系** | 同一笔支出被"冲抵两次" |

**修后**：
- `Sources/YuzhangDomain/RefundAllocation.swift`：`RefundAllocation`（原交易 / 退款交易 /
  金额 / 币种）+ `RefundAllocationPolicy.validate/allocate`（自连、非支出、已作废、
  币种不符、超额全部拒绝；拆分时未分配部分**如实返回**，不许悄悄吞掉）；
- `linkReimbursement`：幂等前置（已连过直接返回原目标）→ 事务内**重新读取并复核**目标 →
  走统一的分配校验 → 写关系链 → **推进账本版本** → COMMIT；任一步失败整笔回滚。

匹配规则（`ReimbursementMatcher`）保持不变：它的职责是"最可能是哪笔"，
分配规则的职责是"能不能冲、能冲多少"——两者混在一起时错误会以"连错一笔"的形式静默落库。

### P0-5 收尾：重放累加溢出

`FinancialStateEngine.apply` 的 `existing + delta` 改用 `addingReportingOverflow`，
溢出抛新增的 `FinancialStateError.amountOverflow(accountID:)`。
继续算下去会得到回绕后的"正常"余额，比直接失败危险得多。

### 测试

- `Tests/YuzhangDomainTests/RefundAllocationPolicyTests.swift`（8 条）：合法/部分冲抵通过，
  超额、跨币种、自连、非支出、已作废各被拒绝，拆分两笔 + 未分配余额上报；
- `Tests/YuzhangDataTests/ReimbursementTraceabilityTests.swift`（4 条）：
  冲抵写关系链 + 目标标已报销 + **版本 +1**；重试幂等（同一目标、关系链仍 1 条、版本不再推进）；
  超额拒绝且整笔回滚；跨币种拒绝；
- `Tests/YuzhangFinanceTests/FinancialStateOverflowTests.swift`（2 条）：
  溢出抛 `amountOverflow`；临界值（Int64.max）仍能正常重放。

## 阶段 D（第二步）：迁移可靠性与归属写入（P1-1 / A-25，2026-10-27 完成）

### P1-1 迁移框架：错误不得被误判为"已执行"

审计 B-10 的担忧成立，但**真实故障比它描述的更严重**——这次是测试跑出来的：

1. `applyAddColumn` 的 catch 是"**任何**错误 + 受保护列存在 → 补版本戳"。
   一条多语句迁移（015 = 建表 + 加列 + 建索引）如果在建表/建索引阶段失败，
   只要列恰好存在就会被标成"已迁移"，后面那些语句永远不再跑。
   **修**：错误必须是 SQLite 的 `duplicate column name` 才有资格走"补版本戳"
   （`Migrations.isDuplicateColumnFailure` 单独成函数，便于钉住判定口径）。
2. 更严重的是**已存在的漂移**：`MigrationIntegrityTests` 断言 015 的三条语句都生效时发现
   **`idx_transactions_beneficiary` 根本不存在**。原因：019 为去掉 `type` 的 CHECK
   而重建 `transactions` 表，重建脚本只补回了 011 的 4 个索引，**丢掉了 015 建的索引**；
   而已经升到 v19 的库不会重跑迁移——**版本号 19，schema 半残**。
   **修**：
   - 019 的建表脚本补回该索引（新装 / <19 升级路径）；
   - 新增 `Migrations.reconcileIndexes`：**每次打开**都对账一遍（`CREATE INDEX IF NOT EXISTS`），
     修好已经漂移的存量库；
   - 新增 `Migrations.verifySchema`：迁移后校验关键表与关键列，缺了就 **Fail Closed**，
     而不是等用户记账时报一个看不懂的错。

### A-25 归属写入失败不再静默

`FinancialAPI.confirm` 此前用 `try?` 包住归属写入、失败仍返回成功 ——
**用户在确认卡上明确选定的事实被静默丢弃**。现在：

```text
confirmDetailed(...) -> ConfirmOutcome { transaction, enrichment }
enrichment = notRequested | applied | failed(String)
```

`confirm(...)` 保留（委托给 `confirmDetailed().transaction`），App 的记账入口改用结构化结果，
`failed` 时提示「账已记下，但这笔的归属没保存，可以再点一次重试」。

顺带修掉两处同类问题：
- `setBeneficiary` 改归属**不推进账本版本**（与 restore/冲抵同类）→ 现在内容变化即推进，
  0 行受影响不推进（不制造假变化）；
- 测试暴露 `RecordPipeline` 的 `beneficiaries` 默认是 `NoBeneficiaryDirectory`（空实现，
  静默成功）——生产装配（App / Siri）都已传 `store`，但漏传会让"写归属"变成 no-op，
  已在测试里用注释固定这个前提。

### 测试

- `Tests/YuzhangDataTests/MigrationIntegrityTests.swift`（3 条）：duplicate-column 分类器只认
  duplicate-column；最新 schema 含 015/017/018 的全部对象（**这条抓出了丢失的索引**）；
  版本号与 schema 同时可用；
- `Tests/YuzhangProductTests/ConfirmEnrichmentTests.swift`（3 条）：归属写入失败（标签已不存在）
  → 账照记但回报 `.failed`；成功 → `.applied` 且库里归属正确；未请求 → `.notRequested`。

## 阶段 D（第三步）：导入可恢复与学习 Outbox（P1-2 / P1-3，2026-10-27 完成）

### P1-2 导入批次恢复

导入本来就是**逐行 + 确定性幂等键**（`row.id` 作交易 ID、`row.idempotencyKey` 作幂等键），
所以"中断后重跑"在设计上应当收敛。此前**没有被证明过**——而这正是用户不敢点第二次的原因。

新增 `Tests/YuzhangFinanceTests/ImportResumeTests.swift`（2 条）把性质钉住：
- 只导入前 2 行（模拟进程被杀）→ 再导入完整 5 行文件 → `imported=3, duplicatesSkipped=2`，
  账本恰好 5 笔，**账本版本恰好推进 5 次**（重复导入不推进）；
- 坏行（金额 0）不阻断好行：`imported=2`、坏行进 `failed`，账本 2 笔。

结论：P1-2 不需要新机制，需要的是**可验证的承诺**。现在这条承诺有测试背书。

### P1-3 AI 学习 Outbox

修前有两处**静默丢失**：
1. `recordLearningEvent` 用 `(try? encoder.encode(...)) ?? []` —— 编码失败会被写成
   "没有任何字段变化"的事件：看起来成功，实际什么都没学到；
2. 事后纠正的学习写入用 `try?` 包住 —— 失败无痕迹。

修后（迁移 **020** 新增 `learning_outbox` 表）：
```text
recordLearningEvent(event)
  ├─ 成功 → 写入 learning_events
  └─ 失败 → 事件落 learning_outbox（payload + attempts + last_error）→ 抛出原错误
App 启动 → pendingLearningOutboxCount() > 0 时 drainLearningOutbox() 补写
```

- `drainLearningOutbox`：解码成功 → 写学习表 + 删除 outbox 行；解码/写失败 →
  `attempts += 1`、`last_error` 留痕、**保留待下次重试**（解不开的事件不会被丢掉）；
- 同一 event id 重复入队只留一行（`INSERT OR REPLACE`），drain 只应用一次；
- 事后纠正的学习写入失败改为「记日志 + 交给 outbox」，不阻断记账（账本是事实、学习是派生）。

新增 `Tests/YuzhangDataTests/LearningOutboxTests.swift`（4 条）：正常写入零积压 /
入队后 drain 真的落库且积压清零 / 坏 payload 保留并累计 attempts+last_error /
同事件重复入队只留一行且只应用一次。

## 阶段 D（第四步）：Agent 运行持久化与跨引擎一致性（P1-4 / P1-5，2026-10-27 完成）

### P1-4 Agent Runtime 持久化

修前 `InMemoryCheckpointStore` 是唯一实现，注释写着"落盘实现留给 App 层"——从未实现。
**断点的全部意义就是"进程被杀之后还能接着跑"**，内存实现在进程死的那一刻把断点一起带走，
于是"恢复"永远从零开始：看起来很健壮，实际一条都没恢复过。

新增 `FileAgentCheckpointStore`（YuzhangAI）：
- 一个 key 一个 JSON 文件，文件名用 base64url（避免路径注入/非法字符）；
- 写入 `.atomic`（半写文件解不开 = 断点丢失）；
- 解不开（损坏/半写/格式变更）→ **当作没有断点并删除**，不抛错：恢复是尽力而为，
  不能让一条坏断点毁掉整次问答；
- TTL 过期 → 删除并当作没有（旧断点比没有断点更危险：它描述的是过时进度）；
- App 改用它（`Application Support/agent-checkpoints`），启动时 `purgeExpired()`。

已有部分保持：`ai_runs` 的孤儿 `running` 行在启动时由 `abandonStaleAIRuns` 诚实收尾（原本已接）。

新增 `Tests/YuzhangAITests/AgentCheckpointPersistenceTests.swift`（5 条）：
进程重启（新实例同目录）后断点还在 / clear / 损坏文件当作没有且被清理 /
TTL 过期不恢复且被清理 / 不同 key 互不污染。

### P1-5 跨引擎一致性

审计点名的病根是"余额表/净值历史/当前现金/现金流预测/情景引擎各算一套"。
P0-3/P0-4 已把它们统一到快照，**这一轮补上一致性证明**。

`Tests/YuzhangProductTests/CrossEngineConsistencyTests.swift`（5 条）用同一份账本
（期初 ¥1,000 + **上月**收入 ¥500 + 本月消费 ¥120）证明：

| 断言 | 意义 |
| --- | --- |
| 快照现金 = ¥1,380；旧口径（期初 + 本月净流）= ¥880 | 差异正是各引擎口径分叉的来源 |
| Safe-to-Spend 的可用现金 == 快照现金 | 首页吃快照 |
| 决策引擎"可用现金"行 == 快照现金，且标明「账本重放快照」 | 决策吃快照（不再冒充旧口径） |
| 情景结果与旧口径**正好相差 历史净额** | 情景吃的是同一个数，不是自己重算 |
| 现金变高时三个引擎的结论同向变化 | 三者对"可花多少"的判断一致 |

另加 `SourceHygieneTests.testDerivedEnginesConsumeFinancialSnapshot` 门禁：
App 里 `SafeToSpendInputBuilder.build` / `DecisionEngine.evaluate` / `ScenarioEngine.simulate`
的每个调用点都必须在附近显式传 `snapshot:` / `availableCashMinor:`——
**默认参数意味着漏传不会报错**，而口径分叉正是这样慢慢复发的。

## 最终复核（第一步）：P0-5 遗留的汇率快照（2026-10-27）

对照审计 P0-5 的原文要求（"整数 minor units / 溢出检查 / 禁止跨币种相加 / **汇率快照保留** /
缺失汇率不得当成 1"）逐项核对，发现前面几轮只做了一半：

| 要求 | 状态 |
| --- | --- |
| 整数最小单位、禁止 Double | ✅ 早已满足（`Money` 只用 `Int64`） |
| 加减溢出检查 | ✅ `MoneyCalculator.add/subtract/multiply` 全部 `reportingOverflow` |
| 禁止跨币种相加 | ✅ `MoneyError.currencyMismatch` |
| 缺失汇率 ≠ 1 | ✅ `resolveEffectAmount` 拿不到汇率抛 `fxRateUnavailable`（不猜） |
| **汇率快照保留** | ❌ **此前完全没存**：原币金额与账户币种金额分开存，但用的是什么汇率无人知道 |

**修复**：`LedgerRecordCommand.fxRate`（Domain）+ `RecordPipeline.resolveEffect`（折算并返回所用汇率）
+ `recordDetailed` 把汇率写进**审计链**（`audit_events.result`）：

```text
ok fx=7.15 USD→CNY effect=7150
```

同币种交易不带任何汇率噪声。导入路径同样带上汇率。

> 遗留（已记录，不影响当前正确性）：汇率目前落在审计链而非 `transactions` 的第一等列。
> 好处是零 schema 变更、零备份兼容风险；代价是查询要解析审计文本。
> 若后续要做"汇率回溯报表"，应走一次迁移把 `fx_rate` 变成列（届时需处理旧备份解码）。

测试：`Tests/YuzhangDataTests/FXSnapshotAuditTests.swift`（3 条）：
跨币种记录后审计链含汇率/方向/折算金额；同币种无汇率噪声；`resolveEffect` 返回所用汇率。

## 阶段 D（收尾）：复核遗留的三类静默错账（2026-10-27）

三个只读代理按当前代码复核了 102 条"仍存在"（[recheck-a/b/c](reviews/recheck-a.md)），
挑出三类**完全没人碰过**的静默错账，本轮修掉：

### C-47：未知交易类型不得静默当成 `.expense`

019 迁移为支持 `adjustment` 去掉了 `transactions.type` 的 CHECK（这是对的：不该每次加枚举都重建表），
但**读取侧**留了 `TransactionType(rawValue:) ?? .expense`：坏数据/未来类型会以"支出"身份
进入所有统计与重放（支出虚高、方向全反），而且不计入完整性报告。

→ 读取时隔离 + `IntegrityReport.unknownTransactionTypes` 分类上报。

### C-42：少一边的效应必须整条隔离

效应解析失败此前只跳过该行，事件带着"少一边"的效应仍参与重放——转账会让**两个账户余额同时错**，
而账本看起来完全正常。除了"解析失败"，**效应行被删/写坏**同样会产生这种形状。

→ `EconomicEventValidator.readRejectionReason` 增加形状规则（转账必须 2 条效应）；
读取时整条隔离并计入 `eventsWithPartialEffects`。

### A-17：恢复不能留下"幽灵账"

交易插进去了、事件却没恢复 → 这笔账永远无法参与余额重放（界面看得见、余额里没有）。
→ 恢复结束前清理：**没有可用事件（事件 + 效应）的交易整笔回滚删除**并如实报告；
恢复后自检从"用入参检查"改为**查库检查**。

### 同时收尾

- **A-25**：两处确认入口（逐笔 / 全部确认）改用 `confirmDetailed`，归属失败不再静默；
- **B-19**：第 4 个引擎（30 天现金流轨迹）接受快照现金，App 传入；
- **A-24**：新增 `readLedgerSnapshot()`（`BEGIN DEFERRED` 一致读），
  修掉"分五次读、版本最后读 → 内容旧而版本新"的偏差；
- **A-12/A-22**：结构/内容真变化处（改名 / 默认账户 / 删分类）推进版本；
  **分类 / 备注 / 报销状态按既有契约不推进**（`GapCloseTests.testR14` 守卫），
  已在代码与测试两侧写明理由——这是审计建议与既有设计契约的冲突点，取既有契约。

测试：`IntegrityQuarantineAndVersionTests`（4 条，含未知类型/部分效应/版本/幽灵账）+
`AtomicReadSnapshotTests`（1 条）+ `CashTimelineSnapshotTests`（1 条）。

## 阶段 E（第一批）：财务口径正确性（2026-10-27）

按复核报告（[recheck-a/b/c](reviews/recheck-a.md)）逐条判定**可落地性**后，
第一批处理"每个都不报错、只是把数字算偏"的 8 类问题：

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **B-15 / A-05** | 已逾期（`nextExpectedAt < now`）的周期义务被算进"未来 30 天" | 加 `days >= 0` 守卫；逾期另行提示，不混进预算扣减 |
| **B-16**（部分） | 决策与 Safe-to-Spend 两套"未来义务"模型（`lastOccurredAt+间隔×2` vs `nextExpectedAt`） | 决策改用同一套 `nextExpectedAt` 口径，两个入口算出同一个义务金额 |
| **B-18 / B-20 / A-03** | 旧口径回退把外币账户当人民币、把归档账户当可花现金（决策/情景/现金流轨迹三处） | 统一 `currency == 本币 && status == .active` 过滤 |
| **B-05 / B-28** | 余额校准拒绝 `0`（"支付宝里没钱了"是合法事实） | 允许 `0`，只拒绝负数；测试同步改写 |
| **B-06** | 汇率为 0/负被接受；折算四舍五入为 0 仍入账 | `rate > 0` 才接受；折算后为 0 抛 `fxRateUnavailable` |
| **B-24 / B-42** | `AccountBalance.ledgerVersion` 恒为 0（用余额版本判新鲜度永远错） | `replay` 结束时回填真实版本；增量路径语义改为"版本是状态的属性" |
| **B-25** | 负余额既计入负债、又被算进流动性资产（同一笔扣两次） | 流动性只累计正余额 |
| **B-04** | 报销匹配不按币种过滤（先选中异币种候选、再由校验抛错） | `ReimbursementMatcher.bestMatch` 增加 `currency` 过滤，调用方透传 |
| **B-08 / B-26** | 校准"读→算→写"跨多次 await，并发时各自基于旧余额写 adjustment | `LedgerRecordCommand.expectedLedgerVersion` 写事务内校验；校准带上重放时的版本，变了就抛 `concurrentModification` |

**测试**：`FinancialSemanticsBatchTests`（7 条）、`CalibrationConcurrencyTests`（2 条）、
`BalanceCalibrationTests` 更新为零余额合法。

**取舍**：`explain()` 里 `safe(v) = v ?? 0` 保留（它是解释文案，不是事实计算）；
收入缺失按 0 是**保守**方向，不构成高估——B-13 的"缺失即 0"只对**扣减项**有害，已由义务可见度 + 余额完整性门覆盖。

## 阶段 E（第二批）：报表完整性与读取失败（2026-10-27）

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **B-22** | 资产负债表/净值历史用 `+=` 累加，溢出会**静默回绕**成负数 | 饱和到边界 + `BalanceSheet.arithmeticOverflowed` 标记 + 健康度理由；净值历史饱和 + 日志 |
| **B-23** | 缺重放余额时回退到期初余额并当作事实发布 | 保留兜底但 `hasMissingBalances` 标记，健康度理由里写明"显示的是期初余额" |
| **B-39** | 旁路读取 `(try? …) ?? []` 失败即变"没有数据" | `cachedEvents` / 分类预算 / 待报销改为**失败保留上一次成功值**，事件表另加 `eventsLoadFailed` 标记 + 提示 |
| **B-36** | 导入循环用循环前的账户快照查名 → 同文件同名新账户被重复创建 | 新建账户立刻并入本地列表（`accounts` 改 var 并 append） |

**测试**：`ReportIntegrityAndImportTests`（2 条：缺余额标记/溢出饱和）、
`ImportAccountDedupTests`（1 条：同文件同名账户只建一次）、
App 宿主 `testEventsLoadFailureKeepsPreviousEventsAndFlagsIncomplete`（真实改名表注入读取失败）。

## 阶段 E（第三批）：恢复事务、导出一致性、账本世代（2026-10-27）

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **A-16 / B-11** | `restoreBackup` 在 `BEGIN IMMEDIATE` 与 `COMMIT` 之间有 6 处 `await`（标签/分类/商户/个人化数据）→ 写锁跨挂起点长期占用，同连接其它写调用可能落进未提交事务 | 全部前置：标签、分类、商户、个人化数据用到的分类 ID 都在**事务前**解析/创建；`restorePersonalizationLocked` 只做同步 SQL。代价：主事务失败时预建元数据会留下（无害、下次复用） |
| **A-18** | 导出重试 3 次仍撕裂却照常出文件；个人化数据 `try?` 失败被当"没有个人化数据" | 不一致就**拒绝产文件**并明确提示；个人化数据改为 `try`（读失败 → 导出失败，而不是给一个看起来完整的备份） |
| **C-05 / A-08** | `wipeAllData` 把版本归 0，清空后的新账本与"从未用过的账本"版本完全相同 | 迁移 **021** 增加 `ledger_metadata.ledger_generation`；擦除时**世代 +1**；`WipeReport` / `LedgerReadSnapshot` / `FinancialSnapshot` 都携带世代；App 的快照可信判定改为"版本 + 世代都对上" |

**测试**：`WipeGenerationTests`（2 条：擦除推进世代且版本归零、重复擦除继续递增；一致读带世代）、
`SnapshotGenerationTests`（1 条）；`BackupRestoreTests`/`BackupPersonalizationTests` 全部保持通过
（证明 A-16 重构没有破坏恢复语义）。

## 阶段 E（第四批）：导入批次与校准操作的持久化（2026-10-27）

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **B-35** | 导入的 `imported/failed/created` 只是局部变量：进程被杀后用户无从知道"上次导了多少、哪些失败" | 迁移 **022** `import_batches`；`beginImportBatch` 先落 `running` → `finishImportBatch` 写真实计数；App 导入时包一层；启动 `abandonStaleImportBatches` 把被杀进程留下的 running 诚实收尾为 failed |
| **B-30** | 校准只把目标余额拼进 note 文本，前值/差额/版本不可查 | 迁移 **022** `calibration_operations`；`RecordPipeline.calibrateBalance` 成功后写留痕（目标余额 / 校准前余额 / 差额 / 交易 ID / 基于的账本版本）；写失败**抛出**让重试收敛（记账幂等会命中同一笔） |

**测试**：`ImportBatchRecordTests`（2 条：批次生命周期持久化、孤儿 running 被收尾）、
`CalibrationOperationRecordTests`（2 条：留痕含前值与版本、被拒绝的校准不留痕）。
`SourceHygieneTests.testMigrationStepsAreInAscendingVersionOrder` 抓到我一开始把 022 插在 021 之前——已修正。

## 阶段 E（第五批）：发布门覆盖 Agent 工具与小组件（2026-10-27）

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **B-19 剩余** | `AgentTools.calculate_scenario` 仍用"期初 + 本月净流"当起点，且不看完整性 | `AgentSnapshot` 增加 `availableCashMinor` + `dataCompleteness`；工具走发布门（blocked → 不给推演），起点用快照现金 |
| **B-43（小组件）** | Widget 快照只有数字，没有完整性，小组件把不完整数据当现状展示 | `WidgetSnapshot` 增加 `dataCompleteness`（旧快照解码为 nil → 按 unknown）；提供 `isVerified` / `completenessNote`（"暂定"/"数据不完整"）；App 写入时带上快照完整性 |
| **B-40（部分）** | 发布门未覆盖 Agent 工具 | Agent 工具的数值推演已接入门控 |

**测试**：`AgentToolGateTests`（2 条：不完整拒绝推演 / 完整时用快照现金）、
`WidgetSnapshotCompletenessTests`（2 条：完整性映射、旧快照按 unknown 解码）。

> 旧的 Agent 测试构造（`AgentKernelTests`、`AgentToolContractTests`）需要显式声明
> `dataCompleteness: .complete` 才能推演——**这正是门控生效的证明**：默认值 `unknown` 不会静默放行。

## 阶段 E（第六批）：Ask 证据门、月份区间、退款口径（2026-10-27）

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **C-12** | `ClaimVerification.finalStatement` 全仓无消费方：证据链算完就丢，未被支持的主张照样原样展示 | `GroundedAnswer` 新增 `unsupportedClaims / requiresQualification / publishedStatement / qualification`；`publishedStatement` 用降级后的 `finalStatement` 拼发布文本；App 在回答下展示限定说明（如"有 1 项主张缺少账本证据支持，已降级为说明性表述"） |
| **B-14** | `SafeToSpendInputBuilder` 的"本月"区间少了 +1 秒，与首页口径差一笔"此刻记的账" | 改用唯一实现 `currentMonthToDateInterval` |
| **A-07 / B-21** | 退款只做 `expense -= refund` 再 `max(0,…)`：退款超额时净额信息被抹掉 | `CashflowSummary.refundMinor`（原始退款额）+ `refundExceedsRawExpense`；净支出 = `max(0, 原支出 − 退款)` |

**测试**：`AnswerQualificationTests`（3 条：未支持主张必须降级措辞并给限定、全支持无需限定、无主张回退 headline）、
`MonthIntervalConsistencyTests`（1 条：发生在 reference 时刻的账必须计入本月）、
`RefundAccountingTests`（2 条：超额退款可还原、正常退款扣减且上报）。

## 阶段 E（第七批）：分段丢句、确认幂等键（B-01 / B-02，2026-10-27）

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **B-01** | 分段解析里没读出金额的句子被**静默丢弃**（切分器 `filter` 掉、pipeline `continue` 掉），用户以为都记下了 | 切分器新增 `splitIntoEntrySegmentsReporting`（返回 `dropped`）；pipeline 新增 `draftEntriesReporting` → `EntryDraftingResult{drafts, skippedSegments}`；`drafts(from:)` 保持兼容；`FinancialAPI.draftsReporting`；App 提示"有 N 句没读出金额" |
| **B-02** | 确认幂等键 = 原话 + 120s 桶：用户把 35 改成 50 再确认，键不变 → 命中幂等返回**旧交易**，改动被吞 | 新增内容化键：原话 + 120s 桶 + 类型/金额/币种/账户/对方账户/**天粒度日期**/商户/分类/备注。手抖两秒内重复仍被挡住（天粒度），改了金额则是新键 |

**测试**：`EntryParsingSkipReportingTests`（2 条：没金额的句子被上报、全部可解析时无跳过）、
`ConfirmContentIdempotencyTests`（2 条：同内容重试幂等、改金额记成新的一笔）。

> 一个细节：键里的日期用**天粒度**而不是秒——按秒会把"手抖两秒内两次提交"当成不同内容，
> 反而放行了重复提交（这个回归被 `IdempotencySemanticsTests` 当场抓到）。

## 阶段 E（第八批）：小组件版本/精确度、覆盖率语义、情景口径（2026-10-27）

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **C-03** | Widget 快照不保存账本版本 → 无法判断是否落后于账本 | `WidgetSnapshot` 增加 `ledgerVersion`/`ledgerGeneration`（旧快照解码为 nil）；App 写入时带上 |
| **C-04** | Widget 把 `.exact` 与 `.approximate` 都按"约"格式化，确定值与估算值不可区分 | 增加 `safeToSpendIsApproximate`；`exact` 不再加"约" |
| **C-13** | 空主张集合覆盖率为 1.0（什么都没验证却算满覆盖） | 改为 0.0，并更新既有测试断言 + 注释说明理由 |
| **C-21** | 情景引擎的净节奏不计退款（与现金流口径不一致） | `.refund` 冲减支出，与 `CashflowEngine` 同口径 |
| **C-23** | 现金流轨迹/情景的 Double→Int64 与累加可能 trap/回绕 | 轨迹用 `reportingOverflow` 饱和 + 日志；情景用 `clamping` 转换 |

**测试**：`WidgetSnapshotVersionAndPrecisionTests`（2 条：字段透传、旧快照解码为 nil）、
`TrustPlaneTests.testCoverageReport`（空集合=0 的新断言）。

## 阶段 E（第九批）：账本终局一致性校验（C-40，2026-10-27）

审计点名"全仓没有 `LedgerIntegrityChecker`"：写入期不变量只能保证**新写入成套**，
而历史坏数据、被中断的操作、外部改库会留下**跨行不一致**。

新增 `LedgerStore.checkIntegrity()`（只读）+ `LedgerIntegrityReport`（Domain）：

| 检查 | 说明 |
| --- | --- |
| `ghostTransaction` | 交易没有任何"事件 + 效应"覆盖 → 界面看得见、余额里没有 |
| `eventWithoutTransaction` | 事件指向不存在的交易 |
| `effectWithoutAccount` | 效应指向不存在的账户 |
| `transferShapeInvalid` | 有效转账事件效应数 ≠ 2（两个账户余额会同时错） |
| `voidStateMismatch` | 有效交易的可用事件全被作废 / 已冲销交易仍挂着有效事件 |
| `danglingRelation` | 关系链指向不存在的交易 |
| `metadataInvalid` | 账本元数据行缺失或版本为负 |

App 启动时跑一次：有问题写日志并保留 `integrityIssueSummary`（诊断页可展示），
**不阻塞启动**——"看起来能用、其实账不齐"才是最该被看见的状态。

**测试**：`LedgerIntegrityCheckerTests`（7 条，用真实破坏数据构造每一类问题：
删效应、删转账一边、改状态、全作废事件、悬空关系、FK 关闭改账户）。

## 阶段 E（第十批）：情景最低点逐日推演、部分恢复如实表达（2026-10-27）

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **C-10 / C-20** | 情景引擎直接令 `minimum = 期末余额`（"匀速假设下最低点=终点"），有集中付款/收入到账时最低点算错 | 复用 `DecisionEngine.cashPath` 逐日推演基准与情景两条路径；击穿日也改由路径给出 |
| **C-06 / C-32** | `RestoreReport` 没有"部分恢复"状态，界面一律说"恢复完成" | `RestoreReport.isPartial`；App 文案改为"恢复了一部分：…" |

**测试**：`ScenarioMinimumCashTests`（2 条：净支出时最低点 ≤ 期末且低于起点、收入抵消时仍能识别中间最低点）。

## 阶段 E（第十一批）：导入的币种正确性（C-34 / C-35，2026-10-27）

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **C-35** | 导入金额对所有币种一律 `×100` → 日元/韩元账单**放大 100 倍**且不报错 | `CurrencyCode.minorUnitScale`（JPY/KRW 等 0 位、BHD/KWD 等 3 位、默认 2 位）；导入按币种换算 |
| **C-34** | 账户按**名字**匹配（忽略币种）→ 日元行复用人民币账户，随后被 `currencyMismatch` 拒绝，整行导入失败 | `ensureAccount` 与导出的 `resolveAccount` 都要求"名字 + 币种"同时匹配 |

**测试**：`ImportCurrencyTests`（3 条：日元 1000 → 1000 minor；人民币 12.34 → 1234 分；
同名不同币种建成两个账户且交易落在日元账户）。

## 阶段 F（第一批）：分析版本与自检持久化（A-12/A-22/C-44，2026-10-27）

### A-12 / A-22：用 `analysis_version` 同时满足两个契约

审说说"元数据变化要让分析失效"，既有契约（`GapCloseTests.testR14`）说"Ledger 版本只表示金融事实"。
两者其实不冲突——只是缺一个**专属于分析/缓存**的版本。迁移 **023** 增加
`ledger_metadata.analysis_version`：

| 写入 | `current_version` | `analysis_version` |
| --- | --- | --- |
| 记账 / 冲销 / 恢复 / 冲抵 | +1 | 不变（金融版本的消费者已会刷新） |
| 改名 / 默认账户 / 删分类 | +1 | +1 |
| 分类·备注 / 报销状态 / 归属 | **不变** | +1 |

`readLedgerSnapshot` 一次读出两个版本；App 的缓存键（`ComputeKey`、内容过渡键）
从 `ledgerVersion` 改为 `ledgerVersion + analysisVersion`。这样"改个备注后报表一直是旧的"消失，
而"改备注推进金融版本"的坏味道也没有回来。

### C-44：自检结果持久化

`LedgerIntegrityReport` 改为 `Codable`，新增 `saveIntegrityReport` / `lastIntegrityReport`
（存 `app_settings` 的 `integrity.lastReport`）。启动自检后落一条：重启后仍能回答
"上次自检是什么时候、发现了什么"。写失败走显式 catch + 日志（不用 `try?`）。

**测试**：`AnalysisVersionTests`（3 条：元数据只推进分析版本、记账只推进金融版本、一致读带两个版本）、
`IntegrityReportPersistenceTests`（1 条：新实例读回同一份落库报告）。

## 阶段 F（第二批）：估算项分级、提醒过门、疑似重复提示（A-04 / B-40 / B-43 / A-13，2026-10-27）

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **A-04** | 「六项非 nil → exact」把估算（预期收入中位数、义务中位额、风险日均外推）当确定值 | `SafeToSpendInput.hasEstimatedInputs`；builder 在这三项任一非零/非 nil 时置位；`compute` 仅在"齐全且无估算"时给 `.exact`，否则 `.approximate` |
| **B-40 / B-43（剩余）** | 主动提醒（每日简报通知）直接发布 primary headline，未过发布门 | 提醒前取快照按 `FinancialConclusionGate` 判定：不允许结论 → 不发；只允许暂定 → 标题加「（数据不完整）」 |
| **A-13** | 同一句话在 24h 内重复时既不拦截也不提示 | 新增 `DuplicateDetector`（纯函数）：原话归一化 + 同窗 + 时间最近 → 返回疑似记录；逐笔/批量确认后提示"可能是重复，可在明细里删掉一笔"（**不替用户删**） |

**测试**：`SafeToSpendEstimateGradingTests`（1 条：六项齐全 ≠ 确定，标记估算即降级）、
`DuplicateDetectorTests`（5 条：同话命中 / 不同话不命中 / 出窗口不命中 / 空白大小写归一 / 空原话不参与）。

## 阶段 F（第三批）：恢复后终局自检、冲抵金额可查（C-06 / C-39，2026-10-27）

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **C-06** | 恢复只做引用完整性自检，没有终局一致性契约 | 恢复结束前跑 `checkIntegrity()`：不一致并入 `inconsistencies`（进而 `isPartial = true`），界面不会再说"恢复完成" |
| **C-39** | `RefundAllocationPolicy.allocate` 只在测试里被用；冲抵关系不记金额，无法还原"还差多少" | `linkReimbursement` 把**本次冲抵金额**写进关系链 `reason`（并修正绑定用 `relation.reason`，不是入参） |

**一个被既有测试纠正的产品语义**：我最初让"部分退款保持 `.pending`"，但既有测试
（`ReimbursementTests.testKeywordMatchWorksWhenAmountDiffers`）说明 `.pending` 的语义是
**"还没报下来"**——只要到账（哪怕只报一部分）就不再 pending，差额是自付部分。
所以状态逻辑回退，只保留"金额可查"这一半。

**测试**：`PartialRefundTraceabilityTests`（2 条：部分冲抵记录金额、全额冲抵标已报销）。

## 阶段 F（第四批）：草稿阶段不写正式实体（B-03，2026-10-27）

修前 `draft(fromResolved:)` 在草稿阶段就 `upsertMerchant` / `ensureCategory`：
用户只是打了一句话、最后没确认，商户表/分类表里就多了一行再也不会用到的数据
（注释还写着"确认时创建"，实际在草稿期执行）。

修后：
- `TransactionDraft` 增加 `pendingMerchantName` / `pendingCategoryName`；
- `draft()` 不再写库，只挂名字（并给用户一句"确认后会新建分类「X」"）；
- `confirm()` 先把 pending 实体落地，再用**落地后的 ID** 构造命令与学习闭环。

**保留**：转账的占位账户仍在草稿期创建——确认卡要显示"转给谁"，命令也需要 `AccountID`；
彻底延迟需重做草稿模型（携带 pending 账户名），记为部分修复的剩余项。

**测试**：`DraftSideEffectTests`（4 条：起草不建商户、丢弃草稿零残留、确认时建且写进交易、pending 名称在确认时落地）。

## 阶段 G：节奏模型统一与证据强度（B-16 / C-14 / C-18 / C-22，2026-10-27）

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **B-16** | 首页与购买决策各有一套"日常支出节奏"：决策用近 30 天均值，首页用"本月至今/已过天数"（月初极不稳定） | 新增 `SpendingPace`（**唯一实现**，固定 30 天窗口）：`dailyExpense` / `restOfMonthRisk`（首页）/ `nextNDaysRoutine`（决策）；删掉决策里的私有实现 |
| **C-22** | 日均值掩盖集中付款 | `SpendingPace.dailyExpenseVolatility`（与均值同窗口）接入决策置信度；集中付款会在"预测稳定度"维度体现 |
| **C-14** | 数值主张只要有一条 `authority ≥ observed` 就放行——"观察信号"足以支撑金额断言 | 数值/比较主张必须含**可复算派生证据**（`calculation` 或 `derivedFact` 且 authority 达标），否则降级并改写措辞 |
| **C-18** | 未设最低现金缓冲（nil）被当成 0 | 决策 caveats 明确说明"你还没有设置最低现金缓冲，这次判断没有包含缓冲保护" |

**测试**：`SpendingPaceUnificationTests`（4 条：首页风险=统一日均×剩余天数、决策节奏=统一日均×30、
无支出不假精确、退款冲减节奏）、`DecisionCaveatAndVolatilityTests`（2 条）、
`NumericClaimEvidenceTests`（2 条：观察信号不足以支撑金额、计算证据可支撑）。

**对账更新**：[recheck-final.md](reviews/recheck-final.md) → 已修 **96** / 部分 5 / 设计取舍 0 / 误报 1 / 遗留 0。

## 阶段 H：草稿零副作用、对账拒绝残缺账本（B-03 / B-09 / C-41，2026-10-27）

| 编号 | 问题 | 修法 |
| --- | --- | --- |
| **B-03（剩余）** | 转账的占位对方账户仍在草稿阶段创建 | `TransactionDraft.pendingDestinationAccountName`：草稿只挂名字（并提示"确认后会创建「外部·X」账户"），`confirm()` 时再 `ensureAccount` 并把 ID 写进命令/幂等键；"自己转自己"的兜底也随之移到确认阶段 |
| **B-09 / C-41** | 坏事件被隔离后，`replay` 仍基于残缺事件集算余额；余额校准会据此写出错的 adjustment | 新增 `LedgerIntegrityReporting` 能力；`RecordPipeline.calibrateBalance` 先查完整性，**不干净就抛 `ledgerIncomplete`**（附 `RecordErrorMessage`/`RecordErrorCopy` 文案："账本里还有没修好的数据，先别对账"） |

**测试**：`PendingDestinationAccountTests`（3 条：起草不建占位账户、确认时创建并写入交易、丢弃草稿零残留）、
`CalibrationIntegrityGateTests`（1 条：人为把事件类型改坏 → 校准抛 `ledgerIncomplete`）。

**对账更新**：[recheck-final.md](reviews/recheck-final.md) → 已修 **99** / 部分 2 / 误报 1 / 遗留 0。

## 最终收口（2026-10-27）

recheck-final 的 102 条全部有明确去向：

| 状态 | 条数 | 说明 |
| --- | --- | --- |
| ✅ 已修 | **100** | 代码已改 + 边界/破坏注入测试；分阶段见上（A–H） |
| ⚪ 设计取舍 | 1 | C-45：`replay` 保持纯函数，完整性在调用方（快照/门禁/校准拒绝/终局自检）传播 |
| — 误报 | 1 | C-36（`int64Value` 舍入后溢出前提不成立） |
| ⬜ 遗留 | 0 | — |

最后一批之外的两次收口说明：
- **B-13**：有害方向（扣减项未知按 0 → 高估）已被义务可见度、余额完整性、C-18 的"未设底线"说明覆盖；
  收入缺失按 0 是保守方向，不构成高估。
- **C-45**：见上表。

## C-45 的技术裁决：纯核心 + 已验证入口（2026-10-28）

问题：`replay` 要不要接收完整性信息？

三个选项的工程对比：

| 维度 | replay 收 integrity 并抛错 | 纯 replay + 调用方自觉检查 | **纯核心 + `replayVerified`（采用）** |
| --- | --- | --- | --- |
| "重放 ≡ 增量"性质测试 | 每个测试都要造完整性参数（噪声） | 干净 | 干净（测试仍用纯核心） |
| 新调用点忘记检查 | 自动 fail-closed | **会漏**（校准与余额表回退都漏过） | 自动 fail-closed（默认抛错） |
| 诊断/修复需要残缺余额 | 无法算 | 可以 | 可以（显式调纯核心） |
| 签名诚实度 | 函数带着不参与计算的信息 | 诚实但无保护 | 诚实 + 有专门的"已验证"语义 |

判决依据：**完整性不是重放的计算输入，而是输入集合的属性**（坏行已在 `fetchEvents` 隔离）。
把它塞进计算函数，会污染最有价值的"同输入必同输出"性质；只靠调用方检查又确实漏过。
所以分层：

```text
FinancialStateEngine.replay(...)          纯函数：性质测试 / 诊断 / 构造 degraded 快照
FinancialStateEngine.replayVerified(...)  生产发布路径：integrity 不干净 → degradedLedger
```

接线：余额校准、账户余额、余额分布、资产负债表回退全部改用 `replayVerified`；
`balanceYuan` 改为返回可选，算不出来显示「—」而不是拿期初余额冒充当前余额（B-23/C-45）。

**测试**：`VerifiedReplayTests`（3 条：干净账本通过、degraded 抛 `degradedLedger`、纯 replay 仍可诊断）、
`CalibrationIntegrityGateTests`（校准拒绝残缺账本）。

## 阶段 I：类型级已验证事件（`VerifiedEvents`，2026-10-28）

C-45 裁决的严格版落地：**不再靠函数命名约定，而是让类型本身当证明**。

```text
VerifiedEvents(events:ledgerVersion:integrity:) -> VerifiedEvents?   // init?：不干净即 nil
FinancialStateEngine.replayVerified(_ verified: VerifiedEvents, accounts:) // 只接受该类型
```

- 发布路径（余额校准、账户余额、余额分布、资产负债表回退）**拿不到 `VerifiedEvents` 就算不出数**——
  "把裸 events 传进发布路径"在编译期不成立；
- 纯 `replay` 仍在：性质测试、诊断/修复、构造 degraded 快照（如实标 completeness）用它；
- App 在 refresh 时构造并缓存 `verifiedEvents`（仅完整性干净时非 nil），同步路径直接消费。

**测试**：`VerifiedReplayTests`（3 条：degraded 时 `init?` 返回 nil = 类型级门禁、干净账本重放、
纯 replay 仍可诊断）+ `CalibrationIntegrityGateTests` 保持通过。

## 阶段 J：Agent 运行与工具结果留痕（P1-4 收尾，2026-10-28）

审计 P1-4 要求"检查点、**工具结果**、重试和恢复具备持久化语义"。
检查点已落盘（阶段 D），本轮补上"查了什么、拿到什么"：

- `AgentTurn` 增加 `toolResults: [ToolResult]`（此前只暴露调用轨迹，输出在防火墙用完后就被丢掉）；
- 迁移 **024**：`agent_runs`（问题哈希 / 耗时 / 规划重试 / 是否从检查点恢复 / 降级原因 / 是否用 AI / 工具名）
  + `agent_tool_results`（run_id / 工具 / 参数 JSON / 输出 JSON）；
- `AgentRunDirectory` 协议 + `LedgerStore` 实现；App 在每次 Agentic 问答后落库
  （写失败不阻断回答，但显式 `catch` + 日志，不用 `try?`）；
- 隐私：**只存问题哈希**，不存原文（Ask 可能含敏感表述）；工具参数/输出原样存本地库（与账本同边界）。

**测试**：`AgentRunRecordTests`（2 条：运行+工具结果往返、无工具的纯问答可读）、
`AgentTurnToolResultExposureTests`（1 条：turn 真的带出了工具输出）。

## 阶段 K：C-45 分层约定的防复发门禁（2026-10-28）

`SourceHygieneTests.testPublishPathsDoNotCallPureReplay`：扫描 `Sources/` 与 `App/`，
**发布路径直接调纯 `FinancialStateEngine.replay(` 一律失败**；确需调用的位置必须登记在允许清单
并写明理由（当前只有快照构建器：它负责判定完整性，需要构造 degraded 快照）。

这样"有人图省事绕过 `replayVerified`"会在 CI/门禁里立刻暴露，而不是等下一次审计。

## 阶段 L：已验证账本视图、检查点续跑工具结果、节奏性能（2026-10-28）

### ① `VerifiedLedgerView`：账户/交易/**事件**同源

修前 `refresh()` 先用一致读拿账户/交易/版本，再**另读一次**事件表——两次之间若有写入，
重放用的事件就不属于那批交易。现在：

- `LedgerReadSnapshot` 增加 `events`（在同一个 `BEGIN DEFERRED` 内用同步 `fetchEventsLocked()` 读取，
  不在读事务里 `await` 另一个 actor 方法，避免重入窗口）；
- 新增 `VerifiedLedgerView`（Domain）：账户 + 交易 + 事件 + 分类 + 标签 + 三个版本 + 完整性，
  `init?` 只在完整性干净时成功；
- `LedgerStore.verifiedLedgerView()` 一次性提供；App refresh 优先用它，
  `VerifiedEvents` 直接由视图派生（不再二次读取）。

### ② 检查点携带工具结果

`AgentCheckpoint` 增加 `toolResults`（`ToolResult` 改为 Codable + Hashable，旧检查点解码为 `[]`）。
运行时在每个断点写入已拿到的真实输出；**续跑时优先复用它**——
工具可能非纯（读库/依赖当前时间），重跑得到的未必是上次那一份。运行结束的 turn 也带上真实输出。

### ③ 节奏计算的性能

`SpendingPace.dailyExpenseVolatility` 从"30 个日窗口 × n 笔"改为**单遍分桶**（O(n)），
并新增 `SpendingPacePerformanceTests`：2 万笔 × 5 轮 × 3 个函数 < 500ms（量级守卫，
若退化成嵌套扫描会先失败）。

**测试**：`VerifiedReplayTests`（+3）、`AgentCheckpointResultsTests`（3：
往返/旧检查点兼容/运行时写入真实输出）、`SpendingPacePerformanceTests`（1）。

## 阶段 M：引擎吃视图、恢复跨重启、运行与模型调用打通（2026-10-28）

### ① 发布引擎的 `view:` 入口

四个引擎新增 `VerifiedLedgerView` 入口（账户/交易/事件同源 + 完整性干净）：

| 引擎 | 处理 |
| --- | --- |
| `SafeToSpendInputBuilder` / `DecisionEngine` | 提供 `view:` 入口；生产仍走带 `completeness` 的入口——**它们正是"把 degraded 标成暂定"的那一层**，不能强制干净 |
| `ScenarioEngine` / `CashFlowTimelineEngine` | 生产路径**改走** `view:`（App 与 Agent 工具）；没有视图就不给数字 |

`SourceHygieneTests.testPublishEnginesUseVerifiedView`：Sources/App 里这两个引擎的调用点
必须在调用后 400 字符内出现 `view:`，否则门禁失败。

### ② 检查点续跑跨重启

`AgentResumeAfterRestartTests`：先用 `FileAgentCheckpointStore` 落一个 `.toolExecution` 检查点
（含真实工具输出 "OLD-OUTPUT"），再**新建 store 实例**（模拟进程重启）继续跑——
断言续跑复用旧输出而不是重跑工具。顺带修掉续跑时结果被重复追加（预填 + 循环追加）的 bug。

### ③ `ai_runs ↔ agent_runs`

- 迁移 **025**：`ai_runs.agent_run_id`（不用外键：`ai_runs` 早于 `agent_runs` 建表，SQLite 的 ALTER 加不了外键；
  归属由写入方保证）；
- `RecordingLLMGateway` 接受 `agentRunIDProvider` 闭包（gateway 启动时创建、被多次运行复用，
  "这次调用属于哪次运行"只有调度方知道）；App 用 `OSAllocatedUnfairLock` 持有当前运行 ID；
- `fetchAIRuns(agentRunID:)`：追溯"某次回答用了哪些模型调用（什么模型、什么状态、错误是什么）"。

**测试**：`AgentRunAttributionTests`（2：带归属/无上下文不瞎指）、`AIRunAgentLinkTests`（1：按运行查调用）、
`AgentResumeAfterRestartTests`（1）、`testPublishEnginesUseVerifiedView`（1）。

## 阶段 N：Agent 快照瘦身、证据面板、Siri 接视图（2026-10-28）

### ① `AgentSnapshot` 不再持有裸账本数据

修前 `AgentSnapshot` 同时有 `transactions/accounts/categories` 和 `verifiedView`——
"工具作者随手用裸数据"就绕过了 C-45。现在裸字段删除，三个属性都**派生自视图**：

```swift
public var transactions: [Transaction] { verifiedView?.transactions ?? [] }
public var categories:  [CategoryRecord] { verifiedView?.categories ?? [] }
public var accounts:    [Account]       { verifiedView?.accounts ?? [] }
```

视图为 nil 时，需要账本数据的工具（financial_state / cashflow / spending / forecast / scenario）
**显式回答 `available:false`**，而不是拿空数组算出 0。

### ② Ask 证据面板：能看到"拿到了什么"

- `AgentToolDetail`（Product）：工具名 + 参数 + 输出；`resultPreview()` 折行合并 + 截断；
- 每轮 `AskExchange` 记录 `agentRunID` / `agentToolDetails` / `agentModels`（模型名来自 `ai_runs` 按运行 ID 关联）；
- Ask 的"这次 AI 做了什么"折叠区现在逐条列出参数与输出预览、以及用到的模型。

### ③ Siri 路径也接视图

`QuickRecordIntent` 优先用 `store.verifiedLedgerView()` 走 `SafeToSpendInputBuilder.build(view:)`；
没有视图时退回带 completeness 的入口（引擎自己给"约"或拒绝）。

**测试**：`AgentToolDetailTests`（3：折行截断、短串不截、空参数判定）+ AI 侧工具夹具改为传视图。

## 阶段 O：小组件降级、证据回读、Siri 分支收敛（2026-10-28）

### ① 小组件不再发布不干净账本的金额

`WidgetSnapshot.degraded(ledgerVersion:ledgerGeneration:updatedAt:)`：只写"—"与
"账本数据不完整，打开 App 查看"，`dataCompleteness = degraded`，不写任何金额。
`writeWidgetSnapshot()` 在 `verifiedLedgerView == nil` 时直接写这份降级快照。

> 为什么不保留上一次的数字：小组件上的数会被当成"现在有多少钱"，
> 而账本不干净时那个数已经不可信（与 B-23/B-43 同一原则）。

### ② Ask 证据可回读（重启后仍能看）

- `AgentRunEvidence`（Product）：从 `agent_runs` + `agent_tool_results` + `ai_runs` 生成
  一行总览（时间 · 工具数 · 模型 · 是否断点续跑）+ 每条工具的参数/输出预览 + 降级说明；
- AppModel `loadLastRunEvidence()`：Ask 页 `.task` 时回读最近一次运行；
- 空态页展示"上次回答的证据（…）"折叠区——**不再只活到本次会话**。

### ③ Siri 分支收敛

`QuickRecordIntent` 删掉"没有视图就退回裸入口"的分支：读不到 `verifiedLedgerView` 时
直接回"账本里有没修好的数据，先打开 App 修一下"。少一个分支，就少一条"看起来能答、其实用了脏数据"的路。

**测试**：`AgentRunEvidenceTests`（3：总览、行预览/空参数、降级说明）、
`AgentToolDetailTests`（3，复用）、`AgentToolGateTests` 工具拒绝路径保持。

## 阶段 P：证据缓存与版本戳、小组件 7 天趋势（2026-10-28）

### ① 证据回读不再每次查库

- `LedgerStore.latestAgentRunID()`：便宜查询（只读一行 id）；
- AppModel 缓存 `loadedEvidenceRunID`：进 Ask 页时先比 ID，**同一运行不重复读明细/模型调用**。

### ② 证据带"当时是哪一版账本"

- 迁移 **026**：`agent_runs.ledger_version`；
- 留痕时写入当次 `ledgerVersion`，证据总览显示「账本 v41」——
  否则事后看到的是"今天的界面 + 昨天的证据"，两版数据混在一起无法判断。

### ③ 小组件 7 天「可放心花」趋势（schema v2）

- `WidgetSnapshot.safeToSpendTrend: [TrendPoint]?`（当日零点 + 文本 + 是否近似）；
- 纯函数 `appendingTrendPoint` / `replacingTrend`：**同日覆盖、只留 7 天、升序**；
- App 写入时沿用旧趋势 + 追加当天点（读旧快照不设保鲜期——趋势本身就是跨天历史）；
- 降级快照**不带趋势**（避免把旧趋势当现状）；schemaVersion 升到 2，旧快照无该字段 → 解码为 nil。

**测试**：`WidgetSnapshotTrendTests`（6：同日覆盖、7 天窗口升序、降级无趋势、
换数组保字段、旧快照可解码、JSON 往返）、`AgentRunVersioningTests`（1：版本戳 + 最近 ID）。

## 阶段 Q：清空数据补齐新表 + 防遗漏门禁（2026-10-28）

发现一个真实隐私缺口：`wipeAllData` 的表清单没跟上新增表——
Agent 留痕（**工具输出里是金额**）、导入批次（来源/计数）、学习观察、
收款人标签（人名）、分类拆分、校准记录全都没被清掉。
"已清空全部本地数据"于是留了半句假话。

修法：
- `wipeAllData` 清单补全 8 张表（按外键叶→根顺序：先 `agent_tool_results` 再 `agent_runs`）；
- **防遗漏门禁** `SourceHygieneTests.testWipeCoversEveryUserDataTable`：
  从 `Migrations.swift` 解析出 schema 里的全部表，与 `wipeAllData` 清单比对，
  缺一张就失败（只允许保留 `ledger_metadata` 与迁移期 `*_new` 临时表）。

**测试**：`WipeCoverageTests`（1 条：写入 Agent 留痕/导入批次/学习事件/收款人标签 → 清空 →
逐表断言为 0，且 `ledger_metadata` 保留）。

## 阶段 R：恢复时作废旧留痕、证据版本断言（2026-10-28）

恢复备份的语义是"回到备份那一刻"——指向**恢复前那版账本**的留痕必须作废，否则证据面板会展示
"已经不存在的钱"。恢复事务内清理：

| 表 | 是否清 | 理由 |
| --- | --- | --- |
| `agent_tool_results` / `agent_runs` | **清** | 工具输出里是金额，且属于旧账本版本 |
| `import_batches` | **清** | 进行中的导入上下文在恢复后必然失效 |
| `ai_runs` | **保留** | 只有哈希与模型标识（不含金额），属于审计链，恢复不该删审计 |

**测试**：`RestoreClearsStaleTracesTests`（1 条：先造留痕 → 恢复 → 断言 agent 留痕/导入批次为 0、
`ai_runs` 保留）；`AgentRunEvidenceTests.testHeadlineIncludesLedgerVersion`（证据标出「账本 v41」）。

## 阶段 S：清空数据时连问答断点一起清（2026-10-28）

P1-4 之后检查点里带上了**工具输出（金额）**，但 AppModel 的 `wipeAllData` 只清账本 +
`LocalDataPurger` 的三个渠道（小票/Spotlight/小组件快照），**没清 `agent-checkpoints` 目录**——
"已清空全部本地数据"又一次留了半句假话。

- `FileAgentCheckpointStore.clearAll()`：删除全部断点文件并返回个数；
- AppModel 清空流程调用它，并把「问答断点 N 个」写进如实汇报的一句话；
- 边界说明：它不走 `LocalDataPurger`——那条管道管"账本之外的副本文件"，断点是 AI 层临时状态，
  由它自己的 store 负责清（写进注释，避免下次又漏）。

**测试**：`AgentCheckpointClearAllTests`（1 条：清 3 个断点 → 全部读不到、重复清空返回 0）。

## 阶段 T：恢复报告如实写"作废了多少旧留痕"（2026-10-28）

`RestoreReport.staleTracesCleared`：恢复时统计被作废的 Agent 运行/工具结果/导入批次条数，
App 的恢复结果文案里明说「恢复语义是回到备份那一刻，已作废 N 条旧问答留痕」。
理由：用户可能刚看过"上次回答的证据"，恢复后它消失——不解释原因就会被当成丢数据。

同时做了一次**发布配置门禁**（`YZ_RELEASE=1`）与 E2E 的联合验证，均通过。

**测试**：`RestoreClearsStaleTracesTests` 断言 `staleTracesCleared == 3`。

## 阶段 U：WidgetKit 扩展目标、完整性门禁、历史证据、10 万笔基准（2026-10-28）

### ① 小组件扩展目标（`yuzhangWidget`）

之前只有数据层（`WidgetSnapshot` + 7 天趋势 + store），**没有扩展 target**。本轮补齐：

- `App/YuzhangWidget/YuzhangWidget.swift`：`TimelineProvider` 只读 App Group 快照；
  分组展示"本月可放心花 + 完整性标注 + 已花/进度 + 7 天趋势条 + 预算提醒"；
  读不到快照 → 显示「打开 App 同步数据」，不编造数字；
- `App/project.yml` 新增 `yuzhangWidget`（app-extension）+ App 侧 `embed: true`；
  扩展 `Info.plist` **由 XcodeGen 生成**（手工写会缺 `CFBundlePackageType` 等键，
  模拟器安装时判为无效扩展——本轮踩过一次）；
- 门禁 `testWidgetNeverOpensLedgerDatabase`：小组件代码不得出现 `YuzhangData/SQLite/LedgerStore`
  （只能读快照，账本不出沙盒）。
- **App Groups 仍是关闭状态**（需账号持有者在开发者后台启用 profile 能力，项目注释有实测记录）：
  授权到位前小组件显示"打开 App 同步数据"，授权后无需改代码。
- 设置页「隐私事实」里新增**小组件状态**一行（`WidgetSnapshotStore.availabilitySummary`）：
  不可用时写明"签名里没有 App Groups，需在开发者后台为 group.app.yuzhang.shared 启用"——
  否则用户只会看到小组件永远在提示同步，以为它坏了。

### ② 完整性传递门禁

`testPublishingEnginesReceiveCompleteness`：`SafeToSpendInputBuilder.build(` 调用点必须带 `snapshot:`，
`DecisionEngine.evaluate(` 必须带 `dataCompleteness:` 或走 `view:` 入口——
否则降级信息在调用点就被丢掉，引擎只能"假装一切都是确定的"。

### ③ Ask 历史运行可浏览

AppModel `loadRecentRunEvidence(limit:)` + `recentRunEvidence`（按最新运行 ID 缓存）：
Ask 空态除"上次回答的证据"外，还能展开「更早的运行（N 次）」逐个看工具输出预览与降级原因。

### ④ 10 万笔刷新基准

`LargeLedgerRefreshBenchmarkTests`：10 万笔交易 + 事件，快照构建（重放）+ 两次节奏计算 < 5s（量级守卫）。

**工具链**：`brew install xcodegen`（2.46.0）后 `cd App && xcodegen generate` 可重建工程。

补充（同批次）：
- **小组件 VoiceOver**：趋势条是纯视觉元素，加一句话描述（`WidgetSnapshot.trendSummary`：
  "最近 N 天可放心花在上升/在下降/基本持平"，2% 容差避免抖动被读成趋势）；
  方向判断放在 Product 便于测试，视图只负责展示；
- **App 层证据回读测试** `EvidenceReadBackTests`（App 宿主）：真实 AppModel + 真实账本，
  写入运行留痕/工具结果/模型调用 → 回读断言总览含模型名与「账本 vN」→ 再读结果一致（缓存命中）
  → 清空账本后证据必须消失（缓存失效），不能继续展示旧数据。


## 阶段 V：小组件视觉层可测化、事件重复读取消除（2026-10-28）

### ① 小组件视觉层抽到 Product 并做**渲染级**验证

- `WidgetSummaryView`（Product）：普通 SwiftUI 视图，小组件扩展只是包一层
  `containerBackground`；抽出的理由——扩展 UI 在单测里跑不起来（需 WidgetKit 上下文），
  而"数据不完整时是否还在显示金额"恰恰最不能出错；
- `WidgetViewRenderTests`（App 宿主）：`ImageRenderer` 真渲染成图，断言
  有数据 / 降级（"—"+说明）/ 无快照（引导文案）三种状态都能画出内容（非纯色）。

### ①b 发布清单同步

`docs/29-app-store-submission.md`：A 段补小组件扩展一行（含门禁与渲染级测试），
B 段补「为 App ID 启用 App Groups」步骤（说明命令行做不到、未启用时的表现）。

### ② 事件表不再读两次

阶段 L 之后一致读已带回事件，但 App 仍在账本页再全量读一次。现在 refresh 直接
`cachedEvents = fallbackEvents`（CoW 共享内存，不重复拷贝），`loadEventsIfNeeded()` 正常路径为 no-op。

修这条时踩到自己的坑：一开始把守卫改成"缓存为空才补读"，导致
`RefreshFailureTests`（B-39：读取失败必须被标记）失败——**失败要能被标记，就必须真的去读**。
已回退守卫语义；并用 `RefreshEventsConsistencyTests` 覆盖"刷新后事件已就绪 + 兜底补读仍可用"。


## 阶段 W：新合入代码的复审（2026-10-29）

远程那 5 个提交是在可靠性框架**建立之后**合进来的，因此用同一套框架复审。

### ① 意图路由劫持陈述句（实测复现 → 已修）

`Knowledge.detectGoalIntent` 用**子串匹配**，关键词含单字「攒」与带空格的「存 」。
于是「买菜攒了不少」「上个月存了 5000 块」这类**陈述句**会被劫持成"建目标"——
用户说的是已发生的账，却被路由去建一个他没说要建的东西（`GoalIntentHijackTests` 复现）。

修法不删关键词（保留作者实测的意图词），而是加一层**完成时态排除**：
含「了/过/已经」或过去时间词（上个月/昨天/上周/前天/去年/之前/刚）→ 陈述，不劫持。
判据不是猜语气，是可枚举的时态标记。

**测试**：`GoalIntentHijackTests`（4 条：意图词仍触发 / 陈述不劫持 /
只差一个「了」结果必须不同 / 时态标记在关键词之后也要排除）。

### ② 周报绕过完整性门槛（已修）

`weeklyReview()` 直接吃裸 `transactions`，而周报里有真金额（本周收支/环比/下周预告）
——这是我一直修的"发布数字时数据可能不完整"，新代码绕过了它。

- `WeeklyReviewEngine.weekly(view:)`：已验证视图入口（与情景/时间线同规格）；
- App 的 `weeklyReview()` 改为返回可选，`verifiedLedgerView` 为 nil 时不给周报；
- `WeeklyReviewSheet` 显示"账本数据不完整"而不是残缺账本算出的错周报；
- 门禁 `testPublishEnginesUseVerifiedView` 把周报加进发布引擎白名单（连同情景/时间线）。

**测试**：`WeeklyReviewVerifiedViewTests`（2 条：视图入口与裸入口等价、干净数据算出真实支出）。

### ③ `setInitialBalance` 不允许负期初（判断为**正确**，不改）

onboarding 收的是"手头现金"（`decimalPad`，只能输正数），语义上"我手头有 -500 现金"
说不通；信用卡欠款余额走**校准**路径，那条允许负值。两个入口语义不同，不是缺陷。


## 阶段 X：完整性信号对用户可见（2026-10-29）

复审时发现一处**静默失败**：`integrityIssueSummary` 在启动自检后被算出来存着，
**从未显示给用户**。自检发现不一致时，预算/预测/画像/统计照旧显示从**残缺账本**算出的
偏低数字，看起来像真值。这正是整个审计一直在追的那类问题，只是这次藏在了"已经修过的地方"。

修法两层（都不改引擎，只补"如实告知"）：

| 层 | 改动 |
| --- | --- |
| **常驻提示条** | `AppModel.ledgerDataIsIncomplete`（`refreshState == .ready && verifiedLedgerView == nil`）；根视图 overlay 加一条**不自动消失**的琥珀色提示「部分账目暂时读不出来，下面的统计可能偏低」。判据用 `verifiedLedgerView`（每次刷新重建）而不是启动时的一次性自检，更"新"；`refreshState == .ready` 是前提，否则冷启动瞬间会误报 |
| **设置页自检行** | 「隐私事实」加「账本自检」一行：显示上次自检结论（干净=「未发现问题」，有问题=摘要+橙色），并解释它检查什么 |

### 顺带修掉第二个死状态

`AppModel.integritySummary`（每次刷新都写、**从未被读**）与 `integrityIssueSummary` 同类。
这次不删——它有真实价值（告诉用户"有几条被隔离"）。加 `integrityStatusText` /
`integrityHasIssues` 两个计算属性消费它：优先用每次刷新重建的隔离计数，
其次才用启动自检的跨行检查结论（幽灵账那些不一定会隔离行）。
于是自检行从笼统一句"有问题"变成**具体几条**（"1 条交易类型无法识别（已隔离，未计入统计）"）。

**测试**：`DegradedLedgerSignalTests`（3 条，故障注入）：
干净账本不显示提示 / 冷启动未刷新前不误报 / **插入一笔 `type` 非法的坏行**后
刷新仍成功但提示必须出现，且自检行给出**具体条数**。注入用的是真坏行
（迁移 019 去掉了 `type` 的 CHECK，坏行能进库、靠读取时隔离并计入 `unknownTransactionTypes`）。


## 阶段 Z：10 万笔的峰值内存实测（2026-10-29）

阶段 L 让 `readLedgerSnapshot` 在同一个读事务里同时持有**交易 + 事件**两份数组，
再加上快照构建时的重放状态——老设备上这是真实的内存风险。
之前只量了**耗时**，没量内存；本轮把它量出来：

| 项 | 值 |
| --- | --- |
| 规模 | 10 万笔交易 + 10 万条事件，**同时在内存** |
| 峰值常驻增量 | **≈ 42.5 MB**（M 系列 Mac 上的测试进程） |
| 守卫上界 | 600 MB（量级守卫，防嵌套拷贝/重复分配） |

结论：远低于此前担心的量级，iPhone SE 也放得下，**不需要为此改数据层**。
`LargeLedgerMemoryTests` 保留，是为了守住这个数量级。


## 阶段 AA：建目标的幂等是假的（2026-10-29）

顺着"新代码的错误路径"查下去，发现远程那批新代码里有一个幂等形同虚设的地方。

`createGoal(from:)` 曾这样构造动作：

```swift
CreateGoalAction(idempotencyKey: IdempotencyKey("goal-\(UUID().uuidString)"), ...)
```

两处都错：
- `idempotencyKey` 是**每次新的随机串**——且 `ActionKernel.perform` **根本没用它**；
- `perform` 的去重靠 `GoalID(action.actionID)`，而 `actionID` 走默认值（也是新 UUID）。

结果：双击「存 3 万旅行基金」会**建出两个目标**。
已有的 `testR8_GoalActionIdempotentOnDuplicate` 用的是**同一个 action 实例**，
所以测不到这条路径——幂等必须在"调用方每次新建 action"时也成立。

修法：`CreateGoalAction.contentDerived(name:targetMinor:currency:deadline:reference:)`
把 actionID 绑到**内容**（名字 + 金额 + 120 秒桶，与账本幂等键同口径）：
两分钟内重复提交 = 同一个目标；两分钟后再说一次 = 用户真想再建一个。

**测试**（分两层，都必要）：
- `GoalIntentDedupTests`（Finance 层，3 条）：同一内容重复提交 = 1 个目标 / 不同名字各建一个 /
  **对照测试**：按旧写法（默认 actionID）确实会建两个——记录缺陷本身，
  证明前两条拦的是真问题而非纸面风险；
- `GoalDedupE2ETests`（App 宿主层，2 条）：走**真实** `createGoal(from:)` 两次。
  工厂函数的测试保护不了"App 有没有用它"，这条才是真正的防线。


## 阶段 AB：目标名会变成垃圾（2026-10-29）

`Knowledge.goalName(from:)` 做正则剥离，探测出两个真实缺陷（目标名是**界面上给用户看的标签**）：

| 输入 | 修前 | 修后 |
| --- | --- | --- |
| 「帮我建个目标」 | 「帮我建个」 | nil → 默认名「储蓄目标」 |
| 「存一笔钱」 | 「笔钱」 | nil → 默认名「储蓄目标」 |

根因：剥离只处理「存/攒」等引导字，没处理**请求语气词**（帮我/请/麻烦）与
**量词残留**（「一」被数字规则先剥掉，剩「笔钱」）。

修法：`goalNameLeadingFillers` 按**长度优先**反复剥前缀，剥完不足 2 个字母 → nil。
宁可叫「储蓄目标」，也不给用户一个垃圾标签。

**测试**：`GoalNameQualityTests`（3 条：垃圾名退回默认 / 正常名保持不变 /
名字不残留触发词）。作者原有的 `GoalIntentTests` 三条仍全绿。


## 阶段 AC：确认入口没有防双击（2026-10-29）

沿阶段 AA 的线索（幂等/双击）继续查，发现三个确认入口**都没有"进行中"防护**：
逐笔 `confirmPendingDraft` / 全部 `confirmAll` / 会话 `confirmDraft`。

账本写入有内容幂等键挡着双击，但**旁路动作没有**：
`establishRecurringPlanIfNeeded` 建的 `RecurringPlanID` 是每次新 UUID、按 id upsert
——双击就建出两个重复计划；拆分落库同理。

修法：一把 `isConfirming` 锁，三个入口共用（`guard` + `defer` 恢复）。

**测试**：`ConfirmDoubleTapTests`（App 宿主，1 条）：注入一条「每个月15号还房租 3000」
（触发显式重复），`withTaskGroup` 并发打两次确认 → 断言 1 笔交易、**1 个重复计划**。

**做了破坏性验证**：临时摘掉逐笔入口的防护，测试当场失败（实际建了 2 个计划），
恢复后通过——证明这条测试拦的是真问题。

**门禁抓到了我自己**：`testButtonActionsNeverSilentlyReturnOnReadiness` 判定
`guard !isConfirming else { return }` 是"用户动作静默返回"。它判得对——我确实写了静默返回。
按它的要求加豁免并写明理由：重复点被刻意丢弃，因为**第一次点击正在执行**（用户动作有反应），
而弹"还在处理中"只是双击时的噪声；真正要防的是旁路动作执行两次。
这正是门禁存在的意义：新写的防护也要过一遍既有门禁。


## 阶段 AE：UI 逐屏走查（2026-10-29）

搭了一条可重复的 UI 走查流水线（`yuzhangUITests` scheme）：逐 Tab 导航 + 截图，
落在 `/tmp/yz-ui-screenshots/`，改完 UI 随时重跑。**刻意不进 `gate.sh`**——
它要一台已启动的模拟器、比单测慢一个量级。

### 逐屏核对结果

| 屏 | 结果 |
| --- | --- |
| 首页 | 正常：Safe-to-Spend 卡（新账户显示"暂无法可靠估算"）、语音/打字输入条、快捷词、Pro 引导 |
| 账本 | 正常：概览/分析/明细三段、收支结余 ¥0（新账户正确）、预算空态有「看看建议」、页脚写明"预算只是上限" |
| 问语账 | 正常：提示气泡、五个建议问题、底部输入条 |
| 我的 | 正常：账户/重复记账/安全底线/财务画像各段，未设置项显示"未设置"而非假数值 |

### 一个真实发现：TipKit 气泡会挡住**全部** Tab

走查中 `13-我的.png` 截到的其实是问语账。逐步 dump 后定位（**有坐标证据**）：

```
[首页]   hittable=false  frame=(396, 444, 44, 58)
[账本]   hittable=false  frame=(396, 494, 44, 58)
[问语账] hittable=false  frame=(396, 544, 44, 58)
[我的]   hittable=false  frame=(396, 594, 44, 58)
[关闭]   hittable=true   ← 气泡可点
[关气泡后 问语账] hittable=true
[关气泡后点问语账] Ask 标记=true
```

即：**气泡可见时四个 Tab 全部不可点**，必须先关掉。首启用户看到"说话也能记账"
提示后想换 Tab，第一次点击只会关气泡——表现为"点了没反应"。
这是**产品决策**（TipKit 是系统 API，缓解方式可以是缩短展示时长或换文案位），
未擅自改行为，交由决策。

### 覆盖范围（全部经内容标记校验，命中方才存图）

| 屏 | 校验标记 |
| --- | --- |
| 首页 / 账本 / 问语账 / 我的 | 「上一屏标记必须消失」判定切屏 |
| 关于、隐私与条款 | 「用户协议」（列表行不含此词） |
| 云端 AI | 「开启云端 AI」 |
| 自主授权 | 「语账能自己做什么」 |
| 订阅页（付费墙） | 「Pro 包含」 |
| 我的 滚动 3 段 | 覆盖首屏之外的分组 |

### 走查中调试掉的五个坑（都写进测试注释）

1. **不能用 `app.tabBars`**：iOS 27 上该 TabView 可访问性类型不是 `TabBar`（`tabBars.count == 0`）；
2. **`setUp` 删截图目录**：后一个测试会把前一个的截图抹掉（四张 Tab 图全丢）；
3. **列表行懒渲染**：没滚到的行不在可访问性树里，`waitForExistence` 等多久都没用 → 必须滚动查找；
4. **标记有歧义**：`staticTexts["关于、隐私与条款"]` 在**列表行与详情屏都存在**，
   用它判定"是否进了详情屏"恒为真 → 改用详情屏独有的「用户协议」；
5. **切回 Tab 的方向**：iOS 每个 Tab 独立保持导航栈——**切走再切回会回到子页**，
   必须**在当前 Tab 上点自己**才会 pop 到根（我一度把方向搞反，导致第 4 跳停在上一屏）。

### 一个差点被误报成 App 缺陷的现象

「我的 → 语账 Pro」点击多次不打开付费墙，而首页「了解 Pro」一次就开——
看起来像"付费墙打不开"。三种点法（元素点击/长按/偏移坐标）+ 隔离实验之后，
**偏移 12pt 那次成功了**：这是**点击时序抖动**（元素中心点有时落在列表刚滚动完的瞬间），
不是 App 缺陷。付费墙截图改用 App 自带的 QA 开关 `yuzhang.debugPaywall` 确定性打开
（走 `DebugFlags` 的启动参数），并在测试里写明"为什么这条不走点击"。

### 顺带修掉门禁的一个反复偶发（不是掩盖，是限定范围）

跑全量门禁时 App 宿主测试挂了：`testRefundRevokesEntitlement` 等 20 秒权益仍是 Pro。
这是**第三次**遇到（前两次复跑即过）。排查结论：

- `observeUpdates` 在 bootstrap 启动（监听退款撤销）✓
- `currentEntitlement()` 每次向 `Transaction.currentEntitlements` 重查、无缓存 ✓
- 所以不是 App 逻辑问题，是 **StoreKit 撤销事件偶发传播超时**

门禁改为：**只有当全部失败都属于这条已知偶发**时才重试一次；
出现任何其它用例失败、或重试后仍失败，照常 fail。判据用真实日志验证过
（失败 2 行都属已知 → 重试；若混入别的失败 → 直接失败）。

这比"提高超时"诚实：没有放松断言、没有掩盖失败、只给 StoreKit 一次传播机会。

### 我自己写错的一次验证（记下来）

一开始用 `staticTexts["我的"].exists` 判定切屏成功——**恒为真**：Tab 栏自己的
`Label { Text("我的") }` 就是一个同名静态文本。改用「上一屏标记必须消失」判定，
与目标内容是否需要滚动无关（"危险区"在 Me 页底部，滚动才渲染，会误报）。


## 阶段 AG：核心循环的端到端验证（2026-10-30）

此前的 UI 走查只验证了"界面渲染得出来"——**从没验证过用户真能把一笔账记进去并看到后果**。
这条测试补上：`CoreLoopUITests` 走完整用户旅程：

```
打开 → 关引导 → 输入"咖啡 35" → 确认记账 → 账本明细里有「咖啡」
     → 首页不自相矛盾 → Ask 问"这个月花了多少" → 有回答且带证据链
```

### 立刻抓到一个真实的界面矛盾

核心循环测试第一次跑就撞上：

> 首页同时显示 **「暂无法可靠估算」** 和 **「已优先留出：本月剩余日常支出 ¥2.30」**

根因是两个口径不一致：
- `SafeToSpendEngine.compute()` 在**义务未知**时返回 `.insufficientData`（拒绝发布数字，
  这是审计 C-08 的成果，正确）；
- 但 `SafeToSpendEngine.explain()` **不检查这一条**，照样算出扣减明细；
- `SafeToSpendCard` 把两者一起显示 → 一边拒绝给数、一边摆出算好的数，
  而那个 ¥2.30 恰恰是**被拒绝发布**的估算。

修法：把"该不该摆扣减明细"抽成 `HomeState.deductionFootnote`（纯属性），
视图只渲染它——规则因此可被单测锁住（`SafeToSpendFootnoteTests`，4 条）：
拒绝给数字时不摆明细、改给可行动的引导；截断到 0 时仍必须说明是什么吃掉了额度。

### 三个测试方法上的教训

1. **`keyboards.buttons["return"]` 在这台模拟器上不存在**（identifier 因 iOS 版本而异），
   改用 `typeText("\n")` 触发 onSubmit——与版本无关；
2. **UI 测试共享 App 容器**：多次运行数据会累积（实测 ¥35 变 ¥70），
   断言必须容忍累积态，不能假设空账本；
3. 账本**概览页只显示金额**，商户名在「明细」页——第一版断言查错页，是断言的错，不是 App 的错。


## 阶段 AH：新合入功能的端到端验证（2026-10-30）

并行会话合入的 V1–V6 **只改了 App UI 层、没有配套测试**（`git show --stat` 可见：
MeScreen +32 / YuzhangApp +8 / Screens +11，零测试文件）。单测覆盖不到
"这个入口点得开、这块内容渲染得出来、推荐逻辑出现在界面上"。补 `NewFeatureUITests`：

| 功能 | 结果 |
| --- | --- |
| **V4 方案式建议** | ✅ 问「怎么省钱」→ 出现「约省 ¥X/月」选项 + 「推荐…影响最小」 |
| **V1 画像页可预测性** | ✅ 页面能打开渲染；「可预测性」区块**按设计只在数据充足时出现**（需收入稳定度 + 支出波动两个值），新用户几笔支出时隐藏是正确的 |

### 两次"测试写错"而不是"App 有 bug"

这轮两次失败都是**我的断言错了**，如实记录：

1. **V1**：我断言「可预测性」必须出现，但它被 `if let stability, let volatility` 守着
   ——测试账户只有 3 笔支出、无收入记录，按设计隐藏。改成验证"页面渲染完整 +
   出现时必须带解释文案"。
2. 我还写了个**无条件的 print**（"可预测性已找到"），断言失败时它照样打印，
   造成日志自相矛盾、把我自己误导了一轮。改成只在真的找到时才打印。

这说明：**测试里的结论也要能被证伪**——一个永远打印成功的 print 比没有 print 更糟。


## 阶段 AI：V6 证据链补测 + 记错账补救流程（2026-10-30）

### V6 的证据链此前零测试

`ProactiveNudgeEngineTests` 有 11 条测试，但**没有一条提到 `evidence`**——
V6 新增的证据链（+35 行）完全没被覆盖。补两条：

- `testCategorySpikeCarriesEvidenceOfSourceTransactions`：环比提醒必须带上本月该分类的
  **逐笔摘要**（日期+金额+备注），且**不能混入上月的交易**（否则证据指向错的来源）；
- `testEvidenceIsCapped`：证据条数 ≤ 5（否则提醒卡被整月流水撑爆）。

### 记错账的补救流程（App 层接线）

Data 层已有 `CorrectionSideEffectTests`，缺的是 **App 接线**那一段。`CorrectFlowTests` 补上：
`AppModel.correct(...)` 删除后交易从界面统计消失、但库里保留并标记 `deleted`（不静默抹掉）；
冲销则标记 `reversed`，与删除区分。

**一个取舍**：我先写了 UI 测试去点「删除（这笔没发生）」，卡在定位流水行上
（「明细」页是分类/账户汇总，流水在「全部交易」下，且行不是按钮）。反复试了几轮后
**删掉那个 UI 测试**、改用 App 层测试——留一个红着的测试比没有测试更糟，
而 App 层同样覆盖了"写库 + 界面状态回带"这条真实链路。导航路径本身靠人工走查确认过。


## 阶段 AJ：证据链下钻 + 提交前清单重写（2026-10-30）

### V6 的 UI 下钻（明细页点分类看证据）

`CategoryEvidenceTests` 补 App 接线：`loadEvidence(categoryName:)` 要真的只装该分类的交易，
换分类后证据跟着换（不能残留上一次）。此前这条 UI 链路零覆盖。

### V2 没写 UI 测试（判断记录）

V2 的改动是 `prefix(4)` + 「还有 N 条待处理」标签；触发它需要 **>4 条队列项**（要大量数据），
而队列来自 ControlTower plans。强行构造会得到很脆的测试。判断：
**引擎层已有 11 条测试覆盖队列逻辑，UI 改动按人工走查确认**——不为覆盖率写脆测试。

### 提交前清单重写（docs/29）

原清单是 5 条笼统的手测项。改成**「自动化已覆盖 X，你只需人工过 8 项」**的结构：
先一条命令跑完所有自动化（含核心循环/删除/证据链），人工只判断自动化覆盖不到的体验
（气泡是否挡路、首页是否自相矛盾、付费墙是否可重试、小组件提示是否可接受）。


## 收尾状态与剩余可选方向

**审计结论已收敛**：[recheck-final.md](reviews/recheck-final.md) 102 条 → 已修 101 / 误报 1 / 遗留 0。
本文件记录了 A–T 各阶段的契约、实现与测试证明；每阶段都有对应的失败注入或边界测试。

此后继续推进的**可选方向**（都不是缺陷，属"再往前一步"的工程投入）：

1. **WidgetKit 扩展目标**：目前 `WidgetSnapshot`（含 7 天趋势）与 `WidgetSnapshotStore` 已就绪，
   但仓库里没有 widget extension target；接入时直接读快照即可，无需改数据层。
2. **引擎入参全面视图化**：情景/时间线已强制 `VerifiedLedgerView`；Safe-to-Spend/决策仍接受
   带 `completeness` 的裸数据（它们正是把 degraded 标成暂定的那一层，语义上需要）。
   若要更严，可把"降级输入"也做成类型（例如 `DegradedLedgerView`），让"脏数据可计算但不可发布"在类型上分开。
3. **留痕可视化增强**：证据面板已能展开工具参数/输出与模型名；可加"按时间浏览历史运行"
   与"从工具输出的交易 ID 跳到明细"。
4. **性能**：`SpendingPace` 已单遍分桶；`readLedgerSnapshot` 现在同事务读取事件表，
   10 万笔量级下刷新耗时值得加一条基准测试（目前只有 2 万笔的量级守卫）。

