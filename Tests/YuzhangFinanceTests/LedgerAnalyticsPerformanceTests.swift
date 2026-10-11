import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 墙钟预算断言**仅在显式开启性能模式时判定**（`YZ_PERF=1 swift test`）。
///
/// 为什么：本机长期有另一个项目在跑 UI 测试，load 常在 80–340，
/// 单次甚至"3 轮最好成绩"都会被负载带偏（实测解析 0.2s → 1.0s、画像 1s → 6.9s）。
/// 这类红会掩盖真正的失败。功能与相对断言（命中多少、结果对不对）保持常开。
private var perfModeEnabled: Bool { ProcessInfo.processInfo.environment["YZ_PERF"] == "1" }

/// 分析层性能回归：这些函数在账本页每次渲染时都会跑，必须是近线性。
/// 目的不是追求绝对快，而是**防止 O(n²) 或逐条数据库往返**悄悄回来
/// （曾出现：证据下钻对每笔交易各发一次查询、CSV 导出逐笔查商户）。
final class LedgerAnalyticsPerformanceTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))! }

    /// 2 万笔、跨 12 个月、200 个商户的账本。
    private func makeLedger(count: Int) -> (txs: [YuzhangDomain.Transaction], categories: [CategoryRecord], merchants: [MerchantID: String]) {
        var txs: [YuzhangDomain.Transaction] = []
        txs.reserveCapacity(count)
        var categories: [CategoryRecord] = []
        var merchants: [MerchantID: String] = [:]
        for index in 0..<20 {
            categories.append(CategoryRecord(name: "类\(index)"))
        }
        for index in 0..<200 {
            merchants[MerchantID()] = "商户\(index)"
        }
        let merchantIDs = Array(merchants.keys)
        let categoryIDs = categories.map(\.id)
        for i in 0..<count {
            let daysAgo = Double(i % 360)
            txs.append(Transaction(
                accountID: AccountID(),
                type: i % 10 == 0 ? .income : .expense,
                amount: Money(unchecked: Int64(100 + i % 5_000), currency: cny),
                occurredAt: reference.addingTimeInterval(-daysAgo * 86_400),
                merchantID: merchantIDs[i % merchantIDs.count],
                categoryID: categoryIDs[i % categoryIDs.count],
                source: .manual
            ))
        }
        return (txs, categories, merchants)
    }

    /// 一次性给足够宽的上限：真实 O(n²) 会超出一个数量级，而正常波动不会。

    func testAnalyticsStayNearLinearOn20kTransactions() throws {
        try XCTSkipUnless(perfModeEnabled, "墙钟预算仅在 YZ_PERF=1 时判定（本机负载会让它假红）")
        let (txs, categories, merchants) = makeLedger(count: 20_000)
        let period = DateInterval(start: reference.addingTimeInterval(-365 * 86_400), end: reference)
        let tz = TimeZone(identifier: "Asia/Shanghai")!

        // 取 **3 轮最好成绩**：分析是纯计算、可重复；单次墙钟在并行/后台负载下会翻倍
        //（本轮实测多次假红），而"最好的一轮"最接近真实成本。
        var elapsed = Double.greatestFiniteMagnitude
        for _ in 0..<3 {
        let start = Date()
        _ = LedgerAnalytics.monthlySeries(transactions: txs, months: 12, reference: reference, currency: cny, calendar: calendar)
        _ = LedgerAnalytics.categoryTrends(
            transactions: txs, categories: categories,
            current: period, previous: DateInterval(start: period.start.addingTimeInterval(-period.duration), end: period.start),
            currency: cny
        )
        _ = LedgerAnalytics.topMerchants(transactions: txs, merchantNames: merchants, period: period, currency: cny)
        _ = LedgerAnalytics.weekdayProfile(transactions: txs, period: period, currency: cny, timeZone: tz)
        _ = LedgerAnalytics.anomalousDays(transactions: txs, period: period, currency: cny, timeZone: tz)
        _ = LedgerAnalytics.savingsCurve(transactions: txs, period: period, currency: cny, timeZone: tz)
        elapsed = min(elapsed, Date().timeIntervalSince(start))
        }

        XCTAssertLessThan(elapsed, 3.0, "2 万笔账本的六项分析最好成绩应远快于 3s（实测 \(String(format: "%.3f", elapsed))s，3 轮）")
    }

    /// 单笔账本规模翻 4 倍，耗时不应翻 16 倍（粗粒度 Anti-O(n²) 哨兵）。
    func testAnalyticsScalingIsSubQuadratic() {
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        func measure(_ count: Int) -> TimeInterval {
            let (txs, categories, merchants) = makeLedger(count: count)
            let period = DateInterval(start: reference.addingTimeInterval(-365 * 86_400), end: reference)
            let start = Date()
            _ = LedgerAnalytics.categoryTrends(
                transactions: txs, categories: categories,
                current: period, previous: DateInterval(start: period.start.addingTimeInterval(-period.duration), end: period.start),
                currency: cny
            )
            _ = LedgerAnalytics.topMerchants(transactions: txs, merchantNames: merchants, period: period, currency: cny)
            _ = LedgerAnalytics.weekdayProfile(transactions: txs, period: period, currency: cny, timeZone: tz)
            return Date().timeIntervalSince(start)
        }
        // 两侧各取 3 轮最好成绩再比（单次测量会被负载带偏；这里判的是"是否超线性"）
        let small = (0..<3).map { _ in measure(5_000) }.min() ?? 0
        let large = (0..<3).map { _ in measure(20_000) }.min() ?? 0
        // 数据量 4 倍；允许 10 倍时间（线性应约 4 倍，O(n²) 会是 16 倍）
        XCTAssertLessThan(large, max(small * 10, 0.5),
                          "5k=\(String(format: "%.3f", small))s → 20k=\(String(format: "%.3f", large))s，疑似超线性")
    }
}
