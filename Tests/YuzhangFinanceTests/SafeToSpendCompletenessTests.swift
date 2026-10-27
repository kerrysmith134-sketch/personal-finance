import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// P0-3 / C-08：不完整的输入不能被发布成"确定"的数字。
final class SafeToSpendCompletenessTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private func account(initial: Int64 = 1_000_000) -> Account {
        Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: initial)
    }

    private func fullInput() -> SafeToSpendInput {
        SafeToSpendInput(
            availableCashMinor: 1_000_000,
            reliableExpectedIncomeMinor: 100_000,
            expectedObligationsMinor: 50_000,
            requiredGoalContributionMinor: 20_000,
            minimumCashBufferMinor: 200_000,
            riskAdjustmentMinor: 30_000
        )
    }

    func testUnknownCompletenessRefusesToGiveNumber() {
        var input = fullInput()
        input.balanceCompleteness = .unknown
        XCTAssertEqual(SafeToSpendEngine.compute(input), .insufficientData,
                       "没有可信快照时不许给数字（宁可不答，也不给错数）")
    }

    func testDegradedNeverGivesExactEvenWithAllFields() {
        var input = fullInput()
        input.balanceCompleteness = .degraded
        guard case .approximate = SafeToSpendEngine.compute(input) else {
            return XCTFail("有坏行被隔离时最多给「约」，不能给确定值")
        }
    }

    func testCompleteWithAllFieldsGivesExact() {
        XCTAssertEqual(SafeToSpendEngine.compute(fullInput()), .exact(800_000))
    }

    /// 构建器不传快照 → 完整性 unknown（App/Siri 已都传快照；这条守住"忘了传"的默认行为）。
    func testBuilderWithoutSnapshotIsUnknown() {
        let input = SafeToSpendInputBuilder.build(
            transactions: [], accounts: [account()], categories: [],
            recurring: [], incomeModel: nil, goals: [],
            bufferMinor: nil, reference: now, currency: .cny
        )
        XCTAssertEqual(input.balanceCompleteness, .unknown)
        XCTAssertNil(input.availableCashMinor)
        XCTAssertEqual(SafeToSpendEngine.compute(input), .insufficientData)
    }

    /// 传了快照 → 可用现金来自重放（含上月结转），且完整性随快照传播。
    func testBuilderUsesSnapshotCashAndCompleteness() throws {
        let cash = account(initial: 100_000)
        let lastMonth = now.addingTimeInterval(-40 * 86_400)
        let events = [
            EconomicEvent(
                transactionID: TransactionID(), type: .income,
                effects: [EconomicEffect(accountID: cash.id, direction: .increase,
                                         amount: Money(unchecked: 50_000, currency: .cny))],
                occurredAt: lastMonth
            )
        ]
        let snapshot = try FinancialSnapshotBuilder.build(
            accounts: [cash], events: events, ledgerVersion: 3, now: now
        )
        let input = SafeToSpendInputBuilder.build(
            transactions: [], accounts: [cash], categories: [],
            recurring: [], incomeModel: nil, goals: [],
            bufferMinor: nil, reference: now, currency: .cny,
            snapshot: snapshot
        )
        XCTAssertEqual(input.availableCashMinor, 150_000,
                       "上月结转必须计入（修前的『期初 + 本月净流』会得到 100000）")
        XCTAssertEqual(input.balanceCompleteness, .complete)
    }
}
