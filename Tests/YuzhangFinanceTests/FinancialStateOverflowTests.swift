import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// P0-5：重放累加溢出必须显式失败（不能得到一个回绕后"看起来正常"的余额）。
final class FinancialStateOverflowTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    func testReplayOverflowThrowsInsteadOfWrapping() {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: Int64.max - 10)
        let event = EconomicEvent(
            transactionID: TransactionID(), type: .income,
            effects: [EconomicEffect(
                accountID: account.id, direction: .increase,
                amount: Money(unchecked: 1_000, currency: .cny)
            )],
            occurredAt: now
        )
        XCTAssertThrowsError(
            try FinancialStateEngine.replay(accounts: [account], events: [event], ledgerVersion: 1)
        ) { error in
            XCTAssertEqual(error as? FinancialStateError, .amountOverflow(accountID: account.id))
        }
    }

    func testReplayNearLimitStillWorks() throws {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: Int64.max - 1_000)
        let event = EconomicEvent(
            transactionID: TransactionID(), type: .income,
            effects: [EconomicEffect(
                accountID: account.id, direction: .increase,
                amount: Money(unchecked: 1_000, currency: .cny)
            )],
            occurredAt: now
        )
        let state = try FinancialStateEngine.replay(accounts: [account], events: [event], ledgerVersion: 1)
        XCTAssertEqual(state.balance(of: account.id)?.minorUnits, Int64.max)
    }
}
