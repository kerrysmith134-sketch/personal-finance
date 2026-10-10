import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// Ledger 分析层：月度趋势 / 分类环比 / 商户排行 / 消费节奏 / 异常日 / 累计结余。
/// 原则：样本不足就留空（不编造），退款冲减支出、转账中性。
final class LedgerAnalyticsTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))! }
    private func tx(_ type: TransactionType, _ yuan: Int64, daysAgo: Double,
                    category: CategoryID? = nil, merchant: MerchantID? = nil) -> Transaction {
        Transaction(accountID: AccountID(), type: type,
                    amount: Money(unchecked: yuan * 100, currency: cny),
                    occurredAt: reference.addingTimeInterval(-daysAgo * 86_400),
                    merchantID: merchant, categoryID: category, source: .manual)
    }

    // MARK: 月度趋势

    func testMonthlySeriesCoversLastMonthsInOrder() {
        let txs = [tx(.income, 10_000, daysAgo: 10), tx(.expense, 3_000, daysAgo: 10),
                   tx(.expense, 2_000, daysAgo: 40)]   // 上月
        let series = LedgerAnalytics.monthlySeries(
            transactions: txs, months: 3, reference: reference, currency: cny, calendar: calendar
        )
        XCTAssertEqual(series.count, 3)
        XCTAssertEqual(series.last?.incomeMinor, 1_000_000, "本月收入")
        XCTAssertEqual(series.last?.expenseMinor, 300_000)
        XCTAssertEqual(series.last?.netMinor, 700_000)
        XCTAssertEqual(series[1].expenseMinor, 200_000, "上月支出")
    }

    /// 本月只统计到当前时刻：不能因为「未来还没花」而把本月算成低支出。
    func testCurrentMonthCountsOnlyUpToNow() {
        // 本月 10 号花了 500，参考日 20 号
        let series = LedgerAnalytics.monthlySeries(
            transactions: [tx(.expense, 500, daysAgo: 10)], months: 1,
            reference: reference, currency: cny, calendar: calendar
        )
        XCTAssertEqual(series.first?.expenseMinor, 50_000)
    }

    /// 退款冲减支出，转账不计入任何一侧。
    func testRefundOffsetsExpenseAndTransferIsNeutral() {
        let txs = [tx(.expense, 1_000, daysAgo: 3), tx(.refund, 300, daysAgo: 2), tx(.transfer, 9_999, daysAgo: 1)]
        let sums = LedgerAnalytics.sums(txs, in: DateInterval(start: reference.addingTimeInterval(-30 * 86_400), end: reference), currency: cny)
        XCTAssertEqual(sums.expense, 70_000, "支出 1000 − 退款 300")
        XCTAssertEqual(sums.income, 0, "转账不是收入")
    }

    // MARK: 分类环比

    func testCategoryTrendsComputeShareAndChange() {
        let food = CategoryID(); let transit = CategoryID()
        let categories = [CategoryRecord(id: food, name: "餐饮"), CategoryRecord(id: transit, name: "交通")]
        let txs = [tx(.expense, 600, daysAgo: 5, category: food),
                   tx(.expense, 200, daysAgo: 6, category: transit),
                   tx(.expense, 400, daysAgo: 35, category: food)]   // 上月餐饮
        let current = DateInterval(start: calendar.date(byAdding: .day, value: -20, to: reference)!, end: reference)
        let previous = DateInterval(start: calendar.date(byAdding: .day, value: -50, to: reference)!,
                                    end: calendar.date(byAdding: .day, value: -20, to: reference)!)
        let trends = LedgerAnalytics.categoryTrends(
            transactions: txs, categories: categories, current: current, previous: previous, currency: cny
        )
        let foodTrend = trends.first { $0.name == "餐饮" }
        XCTAssertEqual(foodTrend?.currentMinor, 60_000)
        XCTAssertEqual(foodTrend?.previousMinor, 40_000)
        XCTAssertEqual(foodTrend?.changePercent ?? 0, 50, accuracy: 0.01, "600 vs 400 = +50%")
        XCTAssertEqual(foodTrend?.sharePercent ?? 0, 75, accuracy: 0.01, "600/800")
        // 上月为 0 的分类不编造增长率
        XCTAssertNil(trends.first { $0.name == "交通" }?.changePercent)
    }

    // MARK: 商户排行

    func testTopMerchantsRanksByAmount() {
        let a = MerchantID(); let b = MerchantID()
        let txs = [tx(.expense, 100, daysAgo: 1, merchant: a), tx(.expense, 100, daysAgo: 2, merchant: a),
                   tx(.expense, 300, daysAgo: 3, merchant: b)]
        let ranks = LedgerAnalytics.topMerchants(
            transactions: txs, merchantNames: [a: "A", b: "B"],
            period: DateInterval(start: reference.addingTimeInterval(-7 * 86_400), end: reference),
            currency: cny
        )
        XCTAssertEqual(ranks.first?.name, "B")
        XCTAssertEqual(ranks.first?.amountMinor, 30_000)
        XCTAssertEqual(ranks.last?.count, 2, "A 两笔")
    }

    // MARK: 消费节奏

    func testWeekdayProfile() {
        var txs: [Transaction] = []
        for day in 1...28 {
            let date = reference.addingTimeInterval(-Double(day) * 86_400)
            let weekday = calendar.component(.weekday, from: date)
            let amount: Int64 = (weekday == 1 || weekday == 7) ? 600 : 200
            txs.append(tx(.expense, amount, daysAgo: Double(day)))
        }
        let profile = LedgerAnalytics.weekdayProfile(
            transactions: txs, period: DateInterval(start: reference.addingTimeInterval(-28 * 86_400), end: reference),
            currency: cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertEqual(profile.ratio ?? 0, 3.0, accuracy: 0.25, "600 vs 200 ≈ 3 倍")
    }

    func testWeekdayProfileNilRatioWhenSampleTooSmall() {
        let profile = LedgerAnalytics.weekdayProfile(
            transactions: [tx(.expense, 100, daysAgo: 1)],
            period: DateInterval(start: reference.addingTimeInterval(-7 * 86_400), end: reference),
            currency: cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertNil(profile.ratio, "样本不足时不给倍数，而不是给个假数字")
    }

    // MARK: 异常日

    func testAnomalousDaysRequiresColdStartGuard() {
        // 只有 3 天有支出 → 冷启动，不出强异常
        let few = (1...3).map { tx(.expense, 100, daysAgo: Double($0)) }
        let period = DateInterval(start: reference.addingTimeInterval(-30 * 86_400), end: reference)
        XCTAssertTrue(LedgerAnalytics.anomalousDays(
            transactions: few, period: period, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        ).isEmpty, "冷启动不出强异常")
    }

    func testAnomalousDaysDetectsSpikeOverMedian() {
        // 10 天（第 1–10 天前）每天 100，另在「今天」出现 900（9 倍中位数）
        // 注意必须落在不同的自然日：daysAgo 1.5 会与 daysAgo 1/2 同日，聚合后失真
        var txs = (1...10).map { tx(.expense, 100, daysAgo: Double($0)) }
        txs.append(tx(.expense, 900, daysAgo: 0.25))
        let anomalies = LedgerAnalytics.anomalousDays(
            transactions: txs,
            period: DateInterval(start: reference.addingTimeInterval(-30 * 86_400), end: reference),
            currency: cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertEqual(anomalies.count, 1)
        XCTAssertEqual(anomalies.first?.amountMinor, 90_000)
        XCTAssertGreaterThan(anomalies.first?.multiple ?? 0, 5)
    }

    // MARK: 累计结余

    func testSavingsCurveAccumulates() {
        let curve = LedgerAnalytics.savingsCurve(
            transactions: [tx(.income, 1_000, daysAgo: 3), tx(.expense, 200, daysAgo: 2), tx(.expense, 300, daysAgo: 1)],
            period: DateInterval(start: reference.addingTimeInterval(-10 * 86_400), end: reference),
            currency: cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertEqual(curve.count, 3)
        XCTAssertEqual(curve.last?.cumulativeMinor, 50_000, "1000 − 200 − 300 = 500")
    }
}

// MARK: 支出趋势（随周期变化；修掉"选了今年却看 7 天图"的矛盾）

extension LedgerAnalyticsTests {
    func testTrendBucketsDailyForShortPeriod() {
        let txs = [tx(.expense, 100, daysAgo: 1), tx(.expense, 200, daysAgo: 5), tx(.expense, 50, daysAgo: 40)]
        let period = DateInterval(start: reference.addingTimeInterval(-10 * 86_400), end: reference)
        let points = LedgerAnalytics.spendingTrend(
            transactions: txs, period: period, granularity: .day,
            currency: cny, reference: reference, calendar: calendar
        )
        XCTAssertEqual(points.count, 11, "含首尾 11 天（空桶也返回，保证时间轴连续）")
        // 最后一点是"今天"（今天还没消费 → 0），昨天是倒数第二点
        XCTAssertEqual(points.last?.amountMinor, 0, "今天尚无支出")
        XCTAssertEqual(points[points.count - 2].amountMinor, 10_000, "昨天 ¥100")
        XCTAssertEqual(points.first?.amountMinor, 0, "最早一天无支出 → 0 而不是缺行")
        // 40 天前那笔不在窗口内
        XCTAssertEqual(points.reduce(Int64(0)) { $0 + $1.amountMinor }, 30_000, "窗口内合计 ¥300")
    }

    func testTrendBucketsMonthlyForYear() {
        let txs = [tx(.expense, 100, daysAgo: 5), tx(.expense, 200, daysAgo: 40), tx(.expense, 300, daysAgo: 200)]
        let period = DateInterval(start: reference.addingTimeInterval(-365 * 86_400), end: reference)
        let points = LedgerAnalytics.spendingTrend(
            transactions: txs, period: period, granularity: .month,
            currency: cny, reference: reference, calendar: calendar
        )
        XCTAssertGreaterThanOrEqual(points.count, 12, "按年应聚合到月，而不是 365 根柱子")
        XCTAssertEqual(points.reduce(Int64(0)) { $0 + $1.amountMinor }, 60_000, "一年内合计 ¥600")
        XCTAssertTrue(points.allSatisfy { calendar.component(.day, from: $0.date) == 1 }, "月桶以月首为键")
    }

    func testTrendIsTransferNeutralAndRefundAware() {
        let txs = [tx(.expense, 500, daysAgo: 1), tx(.transfer, 9_999, daysAgo: 1)]
        let period = DateInterval(start: reference.addingTimeInterval(-7 * 86_400), end: reference)
        let points = LedgerAnalytics.spendingTrend(
            transactions: txs, period: period, granularity: .day,
            currency: cny, reference: reference, calendar: calendar
        )
        XCTAssertEqual(points.reduce(Int64(0)) { $0 + $1.amountMinor }, 50_000, "转账不计入支出趋势")
    }
}
