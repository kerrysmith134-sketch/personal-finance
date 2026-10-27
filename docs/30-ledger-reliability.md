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

## 下一步（阶段 B/C/D 的入口）

按收敛方案与三份核实报告的交叉结论，优先级如下（**每条都要有失败注入或等价证明**）：

1. **B-1 经济事件校验器**（P0-2）：未知类型不得静默降级、缺失效应不得当零、转账/退款语义统一。
2. **C-1 `refresh()` 失败伪装成空账本**（C-02/A-09）：读取失败必须变成"降级/未知"，
   而不是 `(try?) ?? []` + 版本 `?? 0` 后照常出首页与 Widget。
3. **C-2 Safe-to-Spend 未知义务按 0**（C-08/A-02）：最该保守的用户反而拿到偏高的"可放心花"；
   同时"期初余额 + 本月净流"的当前余额口径要换成账本重放快照（三引擎同病）。
4. **B-2 财务状态快照 + 完整性传播**（P0-3）：`FinancialStateSnapshot`（version / completeness / findings）+ 统一门控。
5. **D 导入/备份/校准**：`restoreBackup` 不推版本（A-15）、校准对多账户必抛错（A-14）、
   `try?` 吞归属写入（A-25）、SQLite 查询错误与"没有数据"不可区分（A-06）。

（每条的具体行号与最小修复建议见 [audit-verify-a.md](audit-verify-a.md) 等三份报告。）
