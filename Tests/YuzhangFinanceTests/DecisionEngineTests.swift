import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// DecisionEngine v0：「能不能买」——冻结规则测试。
/// 余额够 ≠ 买得起；强制 No-Action；看最低现金路径；数据不足诚实说。
final class DecisionEngineTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
    }

    private func tx(_ type: TransactionType, _ yuan: Int64, month: Int, day: Int) -> Transaction {
        Transaction(
            accountID: AccountID(),
            type: type,
            amount: Money(unchecked: yuan * 100, currency: cny),
            occurredAt: calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!,
            source: .manual
        )
    }

    private func accounts(cashYuan: Int64) -> [Account] {
        [Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: cashYuan * 100)]
    }

    private func fixtureHistory(dailyYuan: Int64) -> [Transaction] {
        var txs: [Transaction] = []
        for month in 7...9 {
            for day in 1...30 { txs.append(tx(.expense, dailyYuan, month: month, day: day)) }
            txs.append(tx(.income, dailyYuan * 35, month: month, day: 10))
        }
        for day in 1...19 { txs.append(tx(.expense, dailyYuan, month: 10, day: day)) }
        txs.append(tx(.income, dailyYuan * 35, month: 10, day: 10))
        return txs
    }

    func testCanAffordFeasiblePath() {
        // 现金 100,000，缓冲 20,000，日常日均 1,000 → 30 天节奏 30,000
        // 买 3,000：100,000 − 20,000 − 30,000 − 3,000 = 47,000 ≥ 0 → feasible
        let answer = DecisionEngine.evaluate(
            question: "能不能买 ¥3,000 的电脑",
            transactions: fixtureHistory(dailyYuan: 1_000),
            accounts: accounts(cashYuan: 100_000),
            recurring: [],
            constitutionBufferMinor: 20_000_00,
            reference: reference,
            currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertEqual(answer.amountMinor, 300_000)
        XCTAssertTrue(answer.headline.contains("买得起"))
        XCTAssertTrue(answer.options.contains { $0.isNoAction }, "INV-13：No-Action 必须存在")
        XCTAssertEqual(answer.options.first?.verdict, .feasible)
        XCTAssertFalse(answer.whatWouldChange.isEmpty)
        XCTAssertTrue(answer.caveats.contains { $0.contains("决定权在你") })
    }

    func testCannotAffordInfeasibleAndNoActionRecommended() {
        // 可用 = 现金 20,000 + 本月净流 +16,000 = 36,000；缓冲 20,000 + 日常 30 天 30,000 + 买 3,000 → 缺口 17,000
        let answer = DecisionEngine.evaluate(
            question: "能不能买 ¥3,000 的电脑",
            transactions: fixtureHistory(dailyYuan: 1_000),
            accounts: accounts(cashYuan: 20_000),
            recurring: [],
            constitutionBufferMinor: 20_000_00,
            reference: reference,
            currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertTrue(answer.headline.contains("不建议买"), "headline: \(answer.headline)")
        let buyNow = answer.options.first { !$0.isNoAction && $0.verdict == .infeasible }
        XCTAssertNotNil(buyNow, "现在买 = infeasible（硬约束，不是扣分）")
        let noAction = answer.options.first { $0.isNoAction }
        XCTAssertEqual(noAction?.verdict, .recommended, "不可行时 No-Action 是推荐项")
        XCTAssertTrue(answer.whatWouldChange.contains { $0.contains("结论会改变") }, "What Would Change This 是 P0")
    }

    func testRecurringObligationsReduceHeadroom() {
        // 同样现金 100,000，但有每月 5,000 房租义务 → 买 3,000 的余量被压缩
        let rent = MerchantID()
        var txs = fixtureHistory(dailyYuan: 1_000)
        for (month, day) in [(7, 6), (8, 6), (9, 6), (10, 6)] {
            txs.append(tx(.expense, 5_000, month: month, day: day))
        }
        let recurring = [RecurringSeries(
            merchantID: rent, kind: .recurringBill,
            medianAmountMinor: 500_000, currency: cny,
            intervalDays: 30, occurrences: 4,
            lastOccurredAt: calendar.date(from: DateComponents(year: 2026, month: 10, day: 6, hour: 12))!,
            nextExpectedAt: calendar.date(from: DateComponents(year: 2026, month: 11, day: 5, hour: 12))!
        )]
        let withRent = DecisionEngine.evaluate(
            question: "能不能买 ¥3,000 的电脑",
            transactions: txs,
            accounts: accounts(cashYuan: 100_000),
            recurring: recurring,
            constitutionBufferMinor: 20_000_00,
            reference: reference,
            currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        // 有房租时买后剩余比无房租少 ≥5,000（到期义务翻倍计）
        let withoutRent = DecisionEngine.evaluate(
            question: "能不能买 ¥3,000 的电脑",
            transactions: fixtureHistory(dailyYuan: 1_000),
            accounts: accounts(cashYuan: 100_000),
            recurring: [],
            constitutionBufferMinor: 20_000_00,
            reference: reference,
            currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        guard case let .feasible = withRent.options.first?.verdict,
              case let .feasible = withoutRent.options.first?.verdict else {
            return XCTFail("两组都应可行以对比余量")
        }
        let withRentLeft = withRent.options.first!.minimumCashAfterMinor!
        let withoutRentLeft = withoutRent.options.first!.minimumCashAfterMinor!
        XCTAssertLessThanOrEqual(withRentLeft, withoutRentLeft - 500_00, "周期义务必须压缩可买余量")
    }

    func testMissingAmountAsksForClarification() {
        let answer = DecisionEngine.evaluate(
            question: "能不能买台电脑",
            transactions: fixtureHistory(dailyYuan: 1_000),
            accounts: accounts(cashYuan: 100_000),
            recurring: [],
            constitutionBufferMinor: nil,
            reference: reference,
            currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertEqual(answer.sufficiency, .d0None)
        XCTAssertTrue(answer.headline.contains("没有识别到金额"))
        XCTAssertTrue(answer.options.contains { $0.isNoAction })
    }

    func testRouting() {
        XCTAssertTrue(DecisionEngine.isDecisionQuestion("能不能买 ¥3,000 的电脑"))
        XCTAssertTrue(DecisionEngine.isDecisionQuestion("该不该换个新手机"))
        XCTAssertFalse(DecisionEngine.isDecisionQuestion("这个月为什么花这么多"))
    }
}
