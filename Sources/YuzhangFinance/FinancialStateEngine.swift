import Foundation
import YuzhangDomain

// FinancialState（L2）：永远是 Ledger 的派生数据（INV-05），禁止手工修改。
// 核心 Property：FinancialState(replay(Ledger)) == IncrementalState。

public struct AccountBalance: Hashable, Codable, Sendable {
    public let accountID: AccountID
    public let balance: SignedAmount
    public let ledgerVersion: Int64

    public init(accountID: AccountID, balance: SignedAmount, ledgerVersion: Int64) {
        self.accountID = accountID
        self.balance = balance
        self.ledgerVersion = ledgerVersion
    }
}

public struct FinancialState: Hashable, Codable, Sendable {
    public let ledgerVersion: Int64
    public let balances: [AccountBalance]

    public init(ledgerVersion: Int64, balances: [AccountBalance]) {
        self.ledgerVersion = ledgerVersion
        self.balances = balances
    }

    public func balance(of accountID: AccountID) -> SignedAmount? {
        balances.first { $0.accountID == accountID }?.balance
    }
}

public enum FinancialStateError: Error, Equatable, Sendable {
    case unknownAccount(AccountID)
    case currencyMismatch(account: CurrencyCode, effect: CurrencyCode)
    /// 余额累加溢出。**必须失败**：截断/回绕会得到一个"看起来正常"的余额。
    case amountOverflow(accountID: AccountID)
    /// 账本数据不完整（有被隔离的坏行），而调用方要求"已验证"的重放。
    /// 它回答的是：**这份余额能不能被当作事实发布**。
    case degradedLedger(reason: String)
}

public enum FinancialStateEngine {
    /// 初始状态：各账户期初余额。
    public static func initialState(
        accounts: [Account],
        ledgerVersion: Int64
    ) -> FinancialState {
        FinancialState(
            ledgerVersion: ledgerVersion,
            balances: accounts.map {
                AccountBalance(
                    accountID: $0.id,
                    balance: SignedAmount(minorUnits: $0.initialBalanceMinor, currency: $0.currency),
                    ledgerVersion: ledgerVersion
                )
            }
        )
    }

    /// 增量应用一个经济事件。
    public static func apply(
        _ state: FinancialState,
        event: EconomicEvent,
        accountsByID: [AccountID: Account]
    ) throws -> FinancialState {
        var balances = Dictionary(uniqueKeysWithValues: state.balances.map { ($0.accountID, $0) })

        for effect in event.effects {
            guard let account = accountsByID[effect.accountID] else {
                throw FinancialStateError.unknownAccount(effect.accountID)
            }
            guard effect.amount.currency == account.currency else {
                throw FinancialStateError.currencyMismatch(
                    account: account.currency,
                    effect: effect.amount.currency
                )
            }
            let existing = balances[effect.accountID]?.balance
                ?? SignedAmount(minorUnits: account.initialBalanceMinor, currency: account.currency)
            let delta = effect.direction == .increase ? effect.amount.minorUnits : -effect.amount.minorUnits
            let (next, overflow) = existing.minorUnits.addingReportingOverflow(delta)
            guard !overflow else {
                // 重放中溢出 = 账本数据本身有问题（或金额量级异常）。
                // 继续算下去会得到一个回绕后的"正常"余额，比直接失败危险得多。
                throw FinancialStateError.amountOverflow(accountID: effect.accountID)
            }
            balances[effect.accountID] = AccountBalance(
                accountID: effect.accountID,
                balance: SignedAmount(minorUnits: next, currency: existing.currency),
                ledgerVersion: state.ledgerVersion
            )
        }

        return FinancialState(ledgerVersion: state.ledgerVersion, balances: Array(balances.values))
    }

    /// **已验证重放**：所有"要把余额当事实发布"的入口都应该用这个。
    ///
    /// 设计取舍（审计 C-45）：
    ///   · `replay` 保持**纯函数**——完整性不是重放的计算输入，而是"输入集合的属性"
    ///     （坏行已在 `fetchEvents` 被隔离）。纯函数才能支撑"重放 ≡ 增量"的性质测试，
    ///     也可以被诊断/修复流程用来算"残缺余额"。
    ///   · 但**只靠调用方自觉检查会漏**（本轮审计里校准就漏过）。所以另设此入口：
    ///     生产路径默认 fail-closed，任何未显式处理的调用点都会抛错而不是发布残缺数字。
    ///   · 需要 degraded 结果的入口（快照构建，目的是如实标 completeness）
    ///     显式调用纯 `replay`，这是有意的"我知道自己在做什么"。
    public static func replayVerified(
        accounts: [Account],
        events: [EconomicEvent],
        ledgerVersion: Int64,
        integrity: LedgerIntegritySummary
    ) throws -> FinancialState {
        guard integrity.isClean else {
            throw FinancialStateError.degradedLedger(
                reason: integrity.degradationDescription ?? "账本存在被隔离的数据"
            )
        }
        return try replay(accounts: accounts, events: events, ledgerVersion: ledgerVersion)
    }

    /// 全量重放：从期初余额开始按事件顺序重算全部状态。
    public static func replay(
        accounts: [Account],
        events: [EconomicEvent],
        ledgerVersion: Int64
    ) throws -> FinancialState {
        let accountsByID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        var state = initialState(accounts: accounts, ledgerVersion: 0)
        for event in events.sorted(by: { $0.occurredAt < $1.occurredAt }) {
            // 作废事件（被删除/冲销的记录）不参与派生状态：这是"更正"能生效的关键，
            // 同时事件行本身仍在库里（历史不被重写）
            guard !event.isVoided else { continue }
            state = try apply(state, event: event, accountsByID: accountsByID)
        }
        // **余额上的 ledgerVersion 必须回填真实版本**（B-24/B-42）：
        // 此前 `initialState` 固定 0、`apply` 照抄传入值，于是每条余额的版本恒为 0——
        // 调用方若用"余额.ledgerVersion"判断新鲜度，永远看到"最旧"，或误以为账本从没变过。
        let balances = state.balances.map {
            AccountBalance(accountID: $0.accountID, balance: $0.balance, ledgerVersion: ledgerVersion)
        }
        return FinancialState(ledgerVersion: ledgerVersion, balances: balances)
    }
}
