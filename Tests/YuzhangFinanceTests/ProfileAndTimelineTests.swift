import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 现金流时间轴 + 个人财务画像（确定性、可解释）。
final class ProfileAndTimelineTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
    }
    private func tx(_ type: TransactionType, _ yuan: Int64, daysAgo: Double, merchant: MerchantID? = nil) -> Transaction {
        Transaction(accountID: AccountID(), type: type,
                    amount: Money(unchecked: yuan * 100, currency: cny),
                    occurredAt: reference.addingTimeInterval(-daysAgo * 86_400),
                    merchantID: merchant, source: .manual)
    }

    // MARK: 时间轴

    /// 起始余额 = 现金类账户 + 本月净流（与 Safe-to-Spend 同口径）。
    func testTimelineStartsFromMonthNetFlow() {
        var txs: [Transaction] = [tx(.income, 20_000, daysAgo: 10)]
        for day in 1...19 { txs.append(tx(.expense, 300, daysAgo: Double(day))) } // 19 天 × ¥300 = ¥5,700

        let timeline = CashFlowTimelineEngine.project(
            accounts: [Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 0)],
            transactions: txs, recurring: [],
            expectedIncomeMinor: nil, incomeDueDate: nil,
            bufferMinor: nil, days: 30, reference: reference, currency: cny, calendar: calendar
        )
        XCTAssertEqual(timeline.points.count, 31, "起点 + 30 天")
        XCTAssertEqual(timeline.points[0].balanceMinor, 2_000_000 - 570_000)
        XCTAssertEqual(timeline.points[0].date, reference)
    }

    /// 用「有/无该事件」两次推演的差值断言，避免依赖内部日均节奏实现。
    func testObligationAndIncomeShiftTimelineExactly() {
        var txs: [Transaction] = [tx(.income, 20_000, daysAgo: 10)]
        for day in 1...19 { txs.append(tx(.expense, 300, daysAgo: Double(day))) }
        let accounts = [Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 0)]

        let rent = RecurringSeries(
            merchantID: MerchantID(), kind: .recurringBill, medianAmountMinor: 500_000, currency: cny,
            intervalDays: 30, occurrences: 3,
            lastOccurredAt: reference.addingTimeInterval(-25 * 86_400),
            nextExpectedAt: reference.addingTimeInterval(5 * 86_400)
        )
        func run(recurring: [RecurringSeries], income: Int64?, due: Date?) -> CashFlowTimeline {
            CashFlowTimelineEngine.project(
                accounts: accounts, transactions: txs, recurring: recurring,
                expectedIncomeMinor: income, incomeDueDate: due,
                bufferMinor: 100_000, days: 30, reference: reference, currency: cny, calendar: calendar
            )
        }
        let bare = run(recurring: [], income: nil, due: nil)
        let withRent = run(recurring: [rent], income: nil, due: nil)

        XCTAssertEqual(withRent.knownObligationsMinor, 500_000, "30 天内命中一次房租")
        XCTAssertEqual(bare.knownObligationsMinor, 0)
        for offset in 0...4 {
            XCTAssertEqual(withRent.points[offset].balanceMinor, bare.points[offset].balanceMinor,
                           "房租到期前曲线重合（第 \(offset) 天）")
        }
        for offset in 5...30 {
            XCTAssertEqual(withRent.points[offset].balanceMinor, bare.points[offset].balanceMinor - 500_000,
                           "到期后每日余额正好少 5,000 元（第 \(offset) 天）")
        }

        // 预期收入在到账日一次性抬升曲线
        let withIncome = run(recurring: [], income: 2_000_000, due: reference.addingTimeInterval(10 * 86_400))
        for offset in 0...9 {
            XCTAssertEqual(withIncome.points[offset].balanceMinor, bare.points[offset].balanceMinor)
        }
        for offset in 10...30 {
            XCTAssertEqual(withIncome.points[offset].balanceMinor, bare.points[offset].balanceMinor + 2_000_000)
        }
    }

    func testTimelineBreachDetection() {
        let txs: [Transaction] = (1...20).map { tx(.expense, 1_000, daysAgo: Double($0)) }
        let timeline = CashFlowTimelineEngine.project(
            accounts: [Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 200_000)],
            transactions: txs, recurring: [],
            expectedIncomeMinor: nil, incomeDueDate: nil,
            bufferMinor: 100_000, days: 30, reference: reference, currency: cny, calendar: calendar
        )
        // 起始 2,000 元，日均 −1,000 → 2 天后击穿 1,000 元缓冲
        XCTAssertNotNil(timeline.breachDate)
        XCTAssertLessThan(timeline.minimum.balanceMinor, timeline.endBalanceMinor + 1)
    }

    // MARK: 画像

    func testProfileMetrics() {
        let market = MerchantID()
        var txs: [Transaction] = []
        // 发薪 30,000（每 30 天 3 次 → 收入建模）
        for offset in [5.0, 35.0, 65.0] { txs.append(tx(.income, 30_000, daysAgo: offset)) }
        // 90+ 天支出：工作日 200，周末 600
        for day in 1...95 {
            let date = reference.addingTimeInterval(-Double(day) * 86_400)
            let weekday = calendar.component(.weekday, from: date)
            let amount: Int64 = (weekday == 1 || weekday == 7) ? 600 : 200
            txs.append(tx(.expense, amount, daysAgo: Double(day), merchant: market))
        }
        let income = IncomeModelEngine.model(transactions: txs, currency: cny, reference: reference)
        let recurring = RecurringEngine.detect(transactions: txs, categories: [], currency: cny, reference: reference)
        let profile = PersonalProfileEngine.build(
            transactions: txs, merchantNames: [market: "楼下超市"], recurring: recurring,
            incomeModel: income, lookbackDays: 90, reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertEqual(profile.sufficiency, "D4")
        XCTAssertEqual(profile.monthlyIncomeMinor, 3_000_000)
        XCTAssertNotNil(profile.savingsRatePercent)
        XCTAssertNotNil(profile.weekendIntensity)
        XCTAssertGreaterThan(profile.weekendIntensity ?? 0, 2.0, "周末 600 vs 工作日 200 ≈ 3 倍")
        XCTAssertEqual(profile.topMerchants.first?.name, "楼下超市")
        XCTAssertTrue(profile.insights.contains { $0.contains("周末") })
        XCTAssertTrue(profile.insights.contains { $0.contains("储蓄率") })
    }

    // MARK: 财务画像：日均消费的下限

    /// 首笔账就在几分钟前时，日均消费**不能**被放大成天文数字。
    ///
    /// 真实缺陷：新装当天记完 8 笔（合计 ¥169.10，全部发生在几分钟内），
    /// 「我的」页上写的是「日均消费 ¥25,987.20」——分母是"距今 0.0065 天"。
    /// 观察窗口不足一天时按一天算，日均就是当天实际花掉的数。
    func testDailyPaceIsNotInflatedWhenHistoryIsMinutesOld() {
        let minutesAgo = reference.addingTimeInterval(-9 * 60)      // 首笔账 9 分钟前
        let txs = (0..<8).map { index in
            Transaction(accountID: AccountID(), type: .expense,
                        amount: Money(unchecked: 2_000 + Int64(index) * 100, currency: cny),
                        occurredAt: minutesAgo, source: .manual)
        }
        let total = txs.reduce(Int64(0)) { $0 + $1.amount.minorUnits }   // ¥169.10

        let profile = PersonalProfileEngine.build(
            transactions: txs, merchantNames: [:], recurring: [], incomeModel: nil,
            reference: reference, currency: cny, timeZone: calendar.timeZone
        )

        XCTAssertEqual(profile.dailyPaceMinor, total,
                       "不足一天的观察窗口应按一天算：日均 = 当天实际支出（此前会放大到 ¥259,8720 级别）")
    }

    /// 不变量：日均消费永远不超过窗口内总支出（分母至少是 1 天）。
    func testDailyPaceNeverExceedsTotalExpense() {
        for daysAgo in [0.0, 0.001, 0.5, 1.0, 3.0, 30.0] {
            let txs = (0..<5).map { index in
                Transaction(accountID: AccountID(), type: .expense,
                            amount: Money(unchecked: 1_000 * Int64(index + 1), currency: cny),
                            occurredAt: reference.addingTimeInterval(-daysAgo * 86_400), source: .manual)
            }
            let total = txs.reduce(Int64(0)) { $0 + $1.amount.minorUnits }
            let profile = PersonalProfileEngine.build(
                transactions: txs, merchantNames: [:], recurring: [], incomeModel: nil,
                reference: reference, currency: cny, timeZone: calendar.timeZone
            )
            XCTAssertLessThanOrEqual(profile.dailyPaceMinor, total,
                                     "daysAgo=\(daysAgo)：日均不该超过总支出 \(total)")
        }
    }

    /// 有足够历史时，日均仍按真实窗口算（不要因为下限而被"抬"成总支出）。
    func testDailyPaceStillAveragesOverTheRealWindow() {
        // 10 天前花 ¥1,000，最近 9 天没花 → 观察窗口 10 天，日均 ¥100
        let tx = Transaction(accountID: AccountID(), type: .expense,
                             amount: Money(unchecked: 100_000, currency: cny),
                             occurredAt: reference.addingTimeInterval(-10 * 86_400), source: .manual)
        let profile = PersonalProfileEngine.build(
            transactions: [tx], merchantNames: [:], recurring: [], incomeModel: nil,
            reference: reference, currency: cny, timeZone: calendar.timeZone
        )
        XCTAssertEqual(profile.dailyPaceMinor, 10_000)
    }
}
