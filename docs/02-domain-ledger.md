# 02 · Domain 与 Ledger 规则

来源：Sprint 74（153795–155658）、Sprint 75（156093–157899）、Sprint 76（157990–160288）。

## 1. YuzhangDomain 铁律

- 纯领域语言：**禁 SwiftUI / SQLite / Network / LLM**；仅可用 Foundation 基础类型
- 全部 `Sendable` value type（struct/enum + 纯函数）；从第一阶段就开 **Swift 6 Strict Concurrency**
- 所有 ID 强类型化，禁止 `typealias ID = String`：

```swift
struct TransactionID: Hashable, Codable, Sendable { let rawValue: UUID }
// AccountID / GoalID / MemoryID / ActionID / EconomicEventID ... 同构
```

## 2. Money 与方向语义（Sprint 75 §5–7）

```swift
struct Money: Codable, Hashable, Sendable {
    let minorUnits: Int64      // 恒 >= 0
    let currency: CurrencyCode // ISO 4217
}
```

- **绝对禁止 Double/Float 参与金融真值**；跨币种必须显式 FX
- **交易金额恒正，方向由 TransactionType 决定**（Expense 和 Income 的 amount 都是 +100）——防 double negative
- 方向由 **EconomicEffect** 承载：`{accountID, effect: increase|decrease, amount: Money}`
- **多币种语义（实现定稿）**：`Transaction.amount` 保留原币种（真值，PRD §8.3）；`LedgerRecordCommand.effectAmount` 携带**账户币种**的效应金额，由 FX Provider 在**写入时快照汇率**折算——效应入库后余额重放永远确定（INV-17）。金额按 `CurrencyCode.minorUnitScale` 缩放（C-35：JPY/KRW 等零小数币种 1 位、KWD 等三小数币种 4 位、默认 3 位；NL 解析与 CSV 导入同口径）
- 金额计算经 `MoneyCalculator`（add/subtract/multiply），币种不匹配抛错
- 账户余额 `AccountBalance` 必须带 `ledgerVersion`，否则无法判断是否过期

## 3. 三层记账边界（INV-02/03 的类型系统保障）

```
Raw Input → TransactionExtraction → TransactionDraft → Transaction
（AI 语义假设）     （解析候选）        （已解析可确认）   （Financial Truth）
```

- `TransactionExtraction`：AI/LLM 输出，字段均可空 + `FieldConfidence`；**不是 Transaction**
- `TransactionDraft`：Resolver 已解析（resolvedAmount/Date/Merchant/Category/Account）
- 只有 `TransactionService.confirm(draft)` 产出 Transaction；LLM 只能调 `CreateTransactionDraft` Tool，永远没有 CreateTransaction 权限（176600）

## 4. Transaction 模型与双状态机（156496–156528）

```swift
struct Transaction: Codable, Sendable {
    let id: TransactionID
    let accountID: AccountID
    let type: TransactionType        // income | expense | transfer | refund
    let amount: Money                // 恒正
    let occurredAt: Date
    let merchantID: MerchantID?
    let categoryID: CategoryID?
    let note: String?
    let source: TransactionSource    // voice | text | manual | siri | import
    let status: TransactionStatus
    let createdAt: Date
    let updatedAt: Date
    // 注意：不存 AI confidence —— confidence 属于 inference，不属于 fact
}
```

双状态机，两个维度独立：

- **Financial Status**：`Active / Deleted / Reversed`
- **Workflow Status**：`Draft / PendingConfirmation / Confirmed / Rejected`

`Confirmed + Reversed` 完全合法。**Delete ≠ Reverse**（记错了用软删；真退款走 REVERSAL_OF 关系，Refund 不是 Income，Sprint 76 §158489–158646）。信用卡消费 = Expense + Liability（不是 Cash↓）；还款 = Cash↓ + Liability↓（不是 Expense）。

## 5. 转账语义（INV 与 Property Test 依据）

- Transfer 双边：`source ≠ destination`、两边金额相等、**不进 Income/Expense 报表**
- P0 用 `transfer_links` 表表达双边（Sprint 76 §158419）；`Transfer Neutrality` 是核心 Property：转账后 Income/Expense/Net Cashflow 不变
- 单默认账户时转账仅作流水；多账户需指定转出/转入

## 6. Ledger 写入契约（唯一写入口，156531–156612）

```swift
struct TransactionCommand: Sendable {
    let id: TransactionID
    let idempotencyKey: IdempotencyKey   // 重复请求返回第一次结果
    let principal: PrincipalID
    let source: TransactionSource
    let requestedAt: Date
}
```

`TransactionService` 是唯一的 Ledger Write Gateway。事务内 12 步（BEGIN IMMEDIATE）：

```
1 idempotency check → 2 authorization → 3 validate command → 4 validate account
→ 5 validate amount → 6 validate currency → 7 create Transaction → 8 create EconomicEvent
→ 9 create EconomicEffects → 10 increment LedgerVersion → 11 write AuditEvent → 12 COMMIT
```

任何一步失败 ROLLBACK。Idempotency 靠 `transaction_operations.idempotency_key UNIQUE` 在事务内兜底（158284–158321）。

`LedgerVersion`：单行表 `ledger_metadata(id=1)`，`UPDATE ... SET current_version = current_version + 1` 原子递增；所有 State/Snapshot 标记版本。

## 7. Repository vs Service（154400–154508）

- Repository = 数据访问（`TransactionRepository: get/list/insert/update/delete`）；Domain/Finance 不知道 SQLite
- Service = 业务规则（Validation/Policy/幂等/审计/事件/State 重建）
- 访问链固定：`Agent → Tool → Service → Repository → SQLite`；`LLM → Repository.insert()` 是最严重违例

## 8. FinancialState（派生数据，154317–154396）

```swift
struct FinancialState: Sendable {
    let ledgerVersion: Int64
    let balances: [AccountBalance]
    // P0 后续扩展：cashflow / spending / savings / recurring / risk / confidence / asOf
}
```

**State 永远是 Ledger 的派生结果**，禁止手工修改。核心 Property：
`FinancialState(replay(Ledger)) == IncrementalState`。

## 9. 并发边界（154738–154813）

```
@MainActor      UI
actor           LedgerStore（金融计算/写入串行化）
actor           AgentRuntime / LearningStore / DatabaseActor
struct/enum     Domain（Sendable、纯函数）
```

不要每个 Service 一个 Actor（防 actor hopping）；金融核心禁 `@unchecked Sendable`；SQLite PRAGMA：`WAL + synchronous=FULL + foreign_keys=ON + busy_timeout=5000`（158129）。

## 10. 金额解析优先级链（冻结，Sprint 87）

- 币种：Explicit user > Account currency > 货币符号 > 商户线索 > 地点 > Locale > 默认币种
- 分类：Explicit instruction > Validated merchant rule > Validated memory > 历史行为 > 通用模型
- 日期：LLM 只输出 `dateExpression`（如「昨天晚上」），由确定性 DateResolver 解析——时间必须可 Replay（INV-17）
