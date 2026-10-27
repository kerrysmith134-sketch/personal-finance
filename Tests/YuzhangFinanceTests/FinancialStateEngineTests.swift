import XCTest
@testable import YuzhangDomain
@testable import YuzhangFinance

// 核心 Property（docs/06 §3）：Replay 一致性、Transfer Neutrality、金额恒正。
// 随机操作序列使用固定种子 —— 金融测试必须可复现。

final class FinancialStateEngineTests: XCTestCase {
    private let cny = CurrencyCode.cny

    private func makeAccounts() -> [Account] {
        [
            Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 10_000),
            Account(name: "招行卡", type: .bank, currency: cny, initialBalanceMinor: 50_000),
        ]
    }

    private func command(
        type: TransactionType,
        amount: Int64,
        account: AccountID,
        destination: AccountID? = nil,
        at: Date,
        key: String
    ) -> LedgerRecordCommand {
        LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(key),
            type: type,
            amount: Money(unchecked: amount, currency: cny),
            accountID: account,
            destinationAccountID: destination,
            occurredAt: at,
            source: .manual
        )
    }

    private func event(for command: LedgerRecordCommand, accounts: [Account]) throws -> EconomicEvent {
        let byID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let destination = command.destinationAccountID.flatMap { byID[$0] }
        return try EconomicEventFactory.makeEvent(for: command, account: byID[command.accountID]!, destination: destination)
    }

    /// Property：FinancialState(replay(Ledger)) == IncrementalState
    func testReplayEqualsIncremental() throws {
        let accounts = makeAccounts()
        let accountsByID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        var state = FinancialStateEngine.initialState(accounts: accounts, ledgerVersion: 0)
        var events: [EconomicEvent] = []
        var rng = SeededRandom(seed: 42)

        for i in 0..<100 {
            let from = accounts[Int(rng.next() % 2)]
            let type: TransactionType = [.expense, .income, .transfer, .refund][Int(rng.next() % 4)]
            let to = accounts.first { $0.id != from.id }
            let command = command(
                type: type,
                amount: Int64(1 + rng.next() % 5_000),
                account: from.id,
                destination: type == .transfer ? to?.id : nil,
                at: Date(timeIntervalSince1970: Double(i)),
                key: "key-\(i)"
            )
            let event = try event(for: command, accounts: accounts)
            events.append(event)
            state = try FinancialStateEngine.apply(state, event: event, accountsByID: accountsByID)
        }

        let replayed = try FinancialStateEngine.replay(
            accounts: accounts,
            events: events,
            ledgerVersion: Int64(events.count)
        )

        // **比较余额本身，不比较版本字段**：版本描述的是"这份状态对应哪次提交"，
        // 增量路径在最终版本已知之前就已算出余额（P0 之后 replay 会把余额版本回填为真实值），
        // 两者在版本字段上本来就会差一个"何时知道"。语义上要保证的是余额一致。
        func balanceMap(_ balances: [AccountBalance]) -> [AccountID: Int64] {
            Dictionary(uniqueKeysWithValues: balances.map { ($0.accountID, $0.balance.minorUnits) })
        }
        XCTAssertEqual(balanceMap(replayed.balances), balanceMap(state.balances))
        XCTAssertEqual(replayed.ledgerVersion, 100)
        // 回填后的版本必须一致（B-24/B-42）
        XCTAssertTrue(replayed.balances.allSatisfy { $0.ledgerVersion == 100 })
    }

    /// Property：Transfer Neutrality —— 转账后 Income/Expense/净现金流不变，只有账户间位移。
    func testTransferNeutrality() throws {
        let accounts = makeAccounts()
        let accountsByID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let cash = accounts[0], bank = accounts[1]

        let transfer = command(
            type: .transfer, amount: 3_000,
            account: cash.id, destination: bank.id,
            at: Date(timeIntervalSince1970: 0), key: "t1"
        )
        let event = try event(for: transfer, accounts: accounts)

        let before = try FinancialStateEngine.replay(accounts: accounts, events: [], ledgerVersion: 0)
        let after = try FinancialStateEngine.apply(before, event: event, accountsByID: accountsByID)

        // 净现金流不变：两账户合计余额在转账前后相等
        let totalBefore = before.balances.reduce(0) { $0 + $1.balance.minorUnits }
        let totalAfter = after.balances.reduce(0) { $0 + $1.balance.minorUnits }
        XCTAssertEqual(totalAfter, totalBefore)

        // 双边金额相等、方向相反（断言的是变动量，不是余额）
        let delta: (AccountID) -> Int64 = { id in
            (after.balance(of: id)?.minorUnits ?? 0) - (before.balance(of: id)?.minorUnits ?? 0)
        }
        XCTAssertEqual(delta(cash.id), -3_000)
        XCTAssertEqual(delta(bank.id), 3_000)
        XCTAssertEqual(event.effects.count, 2)
    }

    private func balance(_ state: FinancialState, _ id: AccountID) -> Int64? {
        state.balances.first { $0.accountID == id }?.balance.minorUnits
    }

    /// 转账语义（docs/02 §5）：源=目标、缺目标、币种不符都要被拒绝。
    func testTransferValidation() throws {
        let accounts = makeAccounts()
        let cash = accounts[0]

        XCTAssertThrowsError(
            try event(for: command(type: .transfer, amount: 100, account: cash.id, at: Date(), key: "x"), accounts: accounts)
        ) { error in
            XCTAssertEqual(error as? LedgerError, .transferRequiresDestination)
        }

        let usd = Account(name: "USD", type: .bank, currency: .usd)
        XCTAssertThrowsError(
            try event(
                for: command(type: .transfer, amount: 100, account: cash.id, destination: usd.id, at: Date(), key: "y"),
                accounts: accounts + [usd]
            )
        ) { error in
            // expected=目标账户币种 USD，actual=命令金额币种 CNY
            XCTAssertEqual(error as? LedgerError, .currencyMismatchWithAccount(expected: .usd, actual: .cny))
        }
    }

    /// 金额恒正语义：expese/income 的 effect 金额都为正，方向相反。
    func testAmountsAlwaysPositiveDirectionInEffects() throws {
        let accounts = makeAccounts()
        let cash = accounts[0]

        let expense = command(type: .expense, amount: 3_500, account: cash.id, at: Date(), key: "e1")
        let income = command(type: .income, amount: 15_000, account: cash.id, at: Date(), key: "i1")

        let expenseEvent = try event(for: expense, accounts: accounts)
        let incomeEvent = try event(for: income, accounts: accounts)

        XCTAssertEqual(expenseEvent.effects[0].direction, .decrease)
        XCTAssertEqual(expenseEvent.effects[0].amount.minorUnits, 3_500)
        XCTAssertEqual(incomeEvent.effects[0].direction, .increase)
        XCTAssertEqual(incomeEvent.effects[0].amount.minorUnits, 15_000)
    }
}

/// 固定种子伪随机（可复现，符合 docs/06「金融测试必须可复现」）。
struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}
