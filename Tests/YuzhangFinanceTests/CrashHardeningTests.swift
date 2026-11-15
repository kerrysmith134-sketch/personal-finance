import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

/// 2026-11-15 崩溃专项：**同一类算术 trap 的回归网**。
///
/// 起因：用户反馈"App 经常崩溃"。本机能找到的真实崩溃报告（测试宿主）全部是
/// `EXC_BREAKPOINT` + `Swift runtime failure: arithmetic overflow`——已修但仍有
/// 30+ 处同族残留（`reduce(0,+)`、`Int64(Double)`、`abs(sum-total)`、
/// Double→Int64 假护栏、DateInterval 非法区间、`Dictionary(uniqueKeysWithValues:)` 重复键）。
/// 本文件用"极端但合法"的输入穿过每一个曾经崩过的 API：**断言不 trap**。
final class CrashHardeningTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var ref: Date {
        calendar.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 12))!
    }

    // MARK: - 安全转换原语

    func testConvertingRejectsNonFiniteAndOutOfRangeWithoutTrapping() {
        XCTAssertNil(SafeInt64.converting(.nan))
        XCTAssertNil(SafeInt64.converting(.infinity))
        XCTAssertNil(SafeInt64.converting(-.infinity))
        XCTAssertNil(SafeInt64.converting(9_223_372_036_854_775_808.0), "2^63 必须拒绝（Double(Int64.max) 就是它）")
        XCTAssertNil(SafeInt64.converting(-1e30), "远低于 -2^63 必须拒绝")
        XCTAssertEqual(SafeInt64.converting(42.9), 42, "非整值截断（与 Int64(Double) 语义一致）")
        XCTAssertEqual(SafeInt64.converting(-42.9), -42)
        XCTAssertEqual(SafeInt64.converting(9_223_372_036_854_774_784.0), 9_223_372_036_854_774_784)
    }

    func testConvertingSaturatingClampsInsteadOfTrapping() {
        XCTAssertEqual(SafeInt64.convertingSaturating(.nan), 0)
        XCTAssertEqual(SafeInt64.convertingSaturating(.infinity), .max)
        XCTAssertEqual(SafeInt64.convertingSaturating(-.infinity), .min)
        XCTAssertEqual(SafeInt64.convertingSaturating(1e30), .max)
        XCTAssertEqual(SafeInt64.convertingSaturating(-1e30), .min)
        XCTAssertEqual(SafeInt64.convertingSaturating(12.0), 12)
    }

    func testDifferenceMagnitudeIsSafeAtExtremes() {
        XCTAssertEqual(SafeInt64.differenceMagnitude(Int64.max, Int64.min), UInt64(Int64.max) + 1)
        XCTAssertEqual(SafeInt64.differenceMagnitude(Int64.min, Int64.max), UInt64(Int64.max) + 1)
        XCTAssertEqual(SafeInt64.differenceMagnitude(5, 8), 3)
        XCTAssertEqual(SafeInt64.differenceMagnitude(Int64.min, Int64.min), 0)
    }

    // MARK: - 分类拆分（abs(sum - total) 双 trap 点）

    func testSplitConsistencySurvivesOverflowingSum() {
        let a = CategorySplit(categoryID: CategoryID(), amountMinor: Int64.max / 2 + 10)
        let b = CategorySplit(categoryID: CategoryID(), amountMinor: Int64.max / 2 + 10)
        // 旧实现：sum 先溢出 trap；即便不溢出，abs(sum - total) 与 abs(Int64.min) 也会 trap
        XCTAssertFalse(CategorySplitRule.isConsistent(splits: [a, b], transactionTotalMinor: 10_000))
        let balanced = CategorySplitRule.balancingResidual(
            splits: [a, b], transactionTotalMinor: Int64.max
        )
        XCTAssertEqual(balanced.count, 2, "平衡函数在溢出输入下不得崩，返回原样即可")
    }

    // MARK: - 受益归因（attributedMinor 的 reduce）

    func testBeneficiarySummarySurvivesHugeTaggedSpending() {
        let tag = BeneficiaryTag(name: "测试")
        let huge = Int64.max / 2 + 10
        let txs = [
            Transaction(
                accountID: AccountID(), type: .expense,
                amount: Money(unchecked: huge, currency: .cny),
                occurredAt: ref.addingTimeInterval(-86_400), source: .manual,
                beneficiaryTagID: tag.id
            ),
            Transaction(
                accountID: AccountID(), type: .expense,
                amount: Money(unchecked: huge, currency: .cny),
                occurredAt: ref.addingTimeInterval(-86_400), source: .manual,
                beneficiaryTagID: tag.id
            ),
        ]
        let summary = BeneficiaryEngine.summary(transactions: txs, tags: [tag], currency: .cny)
        XCTAssertEqual(summary.attributedMinor, Int64.max, "饱和到上界，不崩、不回绕成负数")
        XCTAssertEqual(summary.unattributedMinor, 0)
    }

    // MARK: - 决策/现金流路径（Int64(Double) 转换点）

    func testCashPathSurvivesHugeDailyPace() {
        let path = DecisionEngine.cashPath(
            starting: Int64.max / 2, dailyPace: 1e300, buffer: 0,
            reference: ref, calendar: calendar
        )
        // 只要不 trap 即通过；末端余额必须饱和到 Int64.min（方向诚实：钱在变少）
        XCTAssertEqual(path.minimum, Int64.min, "极端支出下最低点必须饱和到边界（方向诚实：钱在变少）")
    }

    // MARK: - 债务/情景/预测

    func testDebtEngineSurvivesExtremePrincipalAndRate() {
        // 极端本金 + 高利率：payment 会是天文数字；旧实现 Int64(payment.rounded()) 直接 trap
        let plan = DebtEngine.amortize(principalMinor: Int64.max, annualRatePercent: 100, months: 360)
        if let plan {
            XCTAssertNotEqual(plan.monthlyPaymentMinor, 0)
        }
        let prepay = DebtEngine.prepayment(
            principalMinor: Int64.max, annualRatePercent: 100, months: 360,
            prepayMinor: Int64.max, atMonth: 1
        )
        _ = prepay   // 不崩即通过
    }

    func testScenarioSimulateSurvivesExtremeDeltas() throws {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000)
        let view = try XCTUnwrap(VerifiedLedgerView(
            accounts: [account], transactions: [], events: [], categories: [],
            beneficiaryTags: [], ledgerVersion: 1, ledgerGeneration: 0, analysisVersion: 0,
            integrity: .clean
        ))
        let result = ScenarioEngine.simulate(
            question: ScenarioQuestion(monthlyExpenseDeltaMinor: Int64.max, horizonDays: 30),
            view: view, goals: [], bufferMinor: 0, reference: ref,
            currency: .cny, availableCashMinor: Int64.max
        )
        _ = result   // 旧 toMinor 假护栏会放过 2^63 → trap；现在必须不崩
    }

    func testForecastSurvivesHugeExpenses() {
        let huge = Int64.max / 3
        let txs = (1...6).map { index in
            Transaction(
                accountID: AccountID(), type: .expense,
                amount: Money(unchecked: huge, currency: .cny),
                occurredAt: ref.addingTimeInterval(-Double(index) * 86_400), source: .manual
            )
        }
        let forecast = ForecastEngine.expenseForecast(
            transactions: txs, reference: ref, currency: .cny, seed: 7, simulations: 100
        )
        // 不崩是硬要求；给不给数由引擎的"数据充分性"决定（nil = 诚实拒绝，不是失败）
        if let forecast {
            XCTAssertLessThanOrEqual(forecast.p10Minor, forecast.p50Minor)
            XCTAssertLessThanOrEqual(forecast.p50Minor, forecast.p90Minor)
        }
    }

    // MARK: - 主动洞察：时钟回拨时不得构造非法 DateInterval

    func testProactiveNudgesSurviveClockRollback() {
        // 参考时间在"本月开始"之前（时钟回拨/注入时钟）→ 旧实现 DateInterval(start:end:) 直接 trap
        var pastCalendar = calendar
        let earlier = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 12))!
        pastCalendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let txs = [Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 10_000, currency: .cny),
            occurredAt: ref, source: .manual
        )]
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: txs, categories: [], budgetStatuses: [],
            now: earlier, calendar: pastCalendar, currency: .cny
        )
        XCTAssertTrue(nudges.isEmpty, "时钟回拨时宁可不给洞察，也不能崩")
    }

    // MARK: - 洞察事实包（Int64(Double) 点）

    func testInsightFactsSurviveHugeSubscriptions() {
        let hugeSeries = RecurringSeries(
            merchantID: MerchantID(), kind: .subscription,
            medianAmountMinor: Int64.max / 2, currency: .cny,
            intervalDays: 1, occurrences: 12,
            lastOccurredAt: ref.addingTimeInterval(-86_400),
            nextExpectedAt: ref.addingTimeInterval(86_400)
        )
        let facts = InsightFactBuilder.build(
            transactions: [], categories: [], goals: [], recurring: [hugeSeries],
            forecast: nil,
            current: DateInterval(start: ref.addingTimeInterval(-30 * 86_400), end: ref.addingTimeInterval(1)),
            baseline: DateInterval(start: ref.addingTimeInterval(-60 * 86_400), end: ref.addingTimeInterval(-30 * 86_400)),
            currency: .cny, reference: ref, timeZone: calendar.timeZone, periodLabel: "本月", calendar: calendar
        )
        XCTAssertFalse(facts.facts.isEmpty)
    }
}
