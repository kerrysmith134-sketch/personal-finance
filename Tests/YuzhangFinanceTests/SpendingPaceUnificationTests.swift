import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

/// B-16：首页与购买决策必须用**同一份支出节奏**（此前两套：30 天均值 vs 本月至今/已过天数）。
final class SpendingPaceUnificationTests: XCTestCase {
    private let tz = TimeZone(identifier: "Asia/Shanghai")!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func expense(_ minor: Int64, daysAgo: Double) -> Transaction {
        Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: ref.addingTimeInterval(-daysAgo * 86_400), source: .manual
        )
    }

    /// 首页的"本月剩余风险"必须等于 统一日均 × 剩余天数。
    func testSafeToSpendRiskUsesSharedPace() {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000)
        // 近 30 天花了 3,000 元（30,000 minor × 10 笔，间隔 3 天）
        let txs = (1...10).map { expense(30_000, daysAgo: Double($0) * 2.9) }
        let calendar = Calendar(identifier: .gregorian)
        var cal = calendar
        cal.timeZone = tz

        let snapshot = try? FinancialSnapshotBuilder.build(
            accounts: [account], events: [], ledgerVersion: 1, now: ref
        )
        let input = SafeToSpendInputBuilder.build(
            transactions: txs, accounts: [account], categories: [],
            recurring: [], incomeModel: nil, goals: [],
            bufferMinor: nil, reference: ref, currency: .cny, calendar: cal, snapshot: snapshot
        )

        let pace = SpendingPace.dailyExpense(transactions: txs, reference: ref, currency: .cny)
        let daysLeft = max(1, (cal.range(of: .day, in: .month, for: ref)?.count ?? 30)
            - cal.component(.day, from: ref) + 1)
        let expected = Int64((pace * Double(daysLeft)).rounded())
        XCTAssertEqual(input.riskAdjustmentMinor, expected, "首页风险必须来自统一节奏")
    }

    /// 决策的"日常节奏"必须等于 统一日均 × 30。
    func testDecisionRoutineUsesSharedPace() {
        let txs = (1...10).map { expense(30_000, daysAgo: Double($0) * 2.9) }
        let pace = SpendingPace.dailyExpense(transactions: txs, reference: ref, currency: .cny)
        let routine = SpendingPace.nextNDaysRoutine(transactions: txs, reference: ref, currency: .cny, days: 30)
        XCTAssertEqual(routine, Int64((pace * 30).rounded()))

        // 决策答案的"日常节奏"一行应等于同一数字（金额出现在 calculations 文本里）
        let answer = DecisionEngine.evaluate(
            question: "能不能买 300 的耳机", transactions: txs, accounts: [],
            recurring: [], constitutionBufferMinor: nil, reference: ref, currency: .cny,
            timeZone: tz, availableCashMinor: 1_000_000, dataCompleteness: .complete
        )
        XCTAssertTrue(answer.calculations.contains { $0.contains(MoneyText.format(minor: routine)) },
                      "决策的日常节奏必须来自统一节奏：\(answer.calculations)")
    }

    /// 没有支出记录 → 首页不做风险调整（不假精确），决策节奏为 0。
    func testNoExpenseMeansNoRisk() {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let snapshot = try? FinancialSnapshotBuilder.build(
            accounts: [account], events: [], ledgerVersion: 1, now: ref
        )
        let input = SafeToSpendInputBuilder.build(
            transactions: [], accounts: [account], categories: [],
            recurring: [], incomeModel: nil, goals: [],
            bufferMinor: nil, reference: ref, currency: .cny, calendar: cal, snapshot: snapshot
        )
        XCTAssertNil(input.riskAdjustmentMinor)
        XCTAssertEqual(
            SpendingPace.nextNDaysRoutine(transactions: [], reference: ref, currency: .cny), 0
        )
    }

    /// 退款冲减节奏（与现金流口径一致）。
    func testRefundReducesPace() {
        let spent = expense(60_000, daysAgo: 5)
        let refund = Transaction(
            accountID: AccountID(), type: .refund,
            amount: Money(unchecked: 30_000, currency: .cny),
            occurredAt: ref.addingTimeInterval(-4 * 86_400), source: .manual
        )
        let pace = SpendingPace.dailyExpense(transactions: [spent, refund], reference: ref, currency: .cny)
        XCTAssertEqual(pace, 30_000.0 / 30.0, accuracy: 0.001, "退款应冲减日均支出")
    }
}

/// C-18 / C-22：未设现金底线要明说；波动率与均值同窗口。
final class DecisionCaveatAndVolatilityTests: XCTestCase {
    private let tz = TimeZone(identifier: "Asia/Shanghai")!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    func testMissingConstitutionBufferIsExplained() {
        let answer = DecisionEngine.evaluate(
            question: "能不能买 300 的耳机", transactions: [], accounts: [],
            recurring: [], constitutionBufferMinor: nil, reference: ref, currency: .cny,
            timeZone: tz, availableCashMinor: 1_000_000, dataCompleteness: .complete
        )
        XCTAssertTrue(answer.caveats.contains { $0.contains("没有设置最低现金缓冲") },
                      "未设底线必须明说，不能假装是 0：\(answer.caveats)")
    }

    func testVolatilityUsesSameWindowAsPace() {
        // 一天一笔 100 元、连续 10 天 → 均值 33.33/天，σ 应大于 0
        let txs = (1...10).map { day in
            Transaction(
                accountID: AccountID(), type: .expense,
                amount: Money(unchecked: 10_000, currency: .cny),
                occurredAt: ref.addingTimeInterval(-Double(day) * 2.9 * 86_400), source: .manual
            )
        }
        let volatility = SpendingPace.dailyExpenseVolatility(
            transactions: txs, reference: ref, currency: .cny
        )
        XCTAssertGreaterThan(volatility, 0, "集中付款必须产生可见波动")
        // 均匀分布时 σ ≈ 0
        let flat = (0..<30).map { day in
            Transaction(
                accountID: AccountID(), type: .expense,
                amount: Money(unchecked: 1_000, currency: .cny),
                occurredAt: ref.addingTimeInterval(-Double(day) * 86_400 - 100), source: .manual
            )
        }
        let flatVolatility = SpendingPace.dailyExpenseVolatility(
            transactions: flat, reference: ref, currency: .cny
        )
        XCTAssertLessThan(flatVolatility, 1_000, "均匀小额支出应当波动很小")
    }
}
