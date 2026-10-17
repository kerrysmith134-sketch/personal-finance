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
    ///
    /// ## 这个测试曾经**不稳定**（实测同一命令 1/0/0 三次），所以测量方法重写过
    ///
    /// 原写法：先把 5k 跑 3 轮取最好，再把 20k 跑 3 轮取最好，然后比比值。
    /// 两个问题：
    ///   1. **两侧处在不同的机器负载下**——5k 那三轮可能都跑在空闲窗口，
    ///      而 20k 那三轮在 `swift test` 并行跑别的 target 时运行；
    ///   2. 5k 只跑 ~0.056s，**噪声主导**，"最好成绩"很容易被一次侥幸拉低，
    ///      于是比值虚高（实测 16.8 倍），看起来像算法退化，其实不是。
    ///
    /// 修法：**预热 + 交替测量**。交替让两侧面对同一负载（比值才有意义），
    /// 预热消掉首次运行的 JIT/缓存效应。判据仍是"4 倍数据不该带来 10 倍以上耗时"。
    func testAnalyticsScalingIsSubQuadratic() {
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let period = DateInterval(start: reference.addingTimeInterval(-365 * 86_400), end: reference)
        let previous = DateInterval(start: period.start.addingTimeInterval(-period.duration), end: period.start)

        func measureOnce(_ count: Int) -> TimeInterval {
            let (txs, categories, merchants) = makeLedger(count: count)
            let start = Date()
            _ = LedgerAnalytics.categoryTrends(
                transactions: txs, categories: categories,
                current: period, previous: previous, currency: cny
            )
            _ = LedgerAnalytics.topMerchants(transactions: txs, merchantNames: merchants, period: period, currency: cny)
            _ = LedgerAnalytics.weekdayProfile(transactions: txs, period: period, currency: cny, timeZone: tz)
            return Date().timeIntervalSince(start)
        }

        // 预热：两侧各跑一次，把 JIT / 缓存 / 首次分配的影响吃掉，结果丢弃
        _ = measureOnce(5_000)
        _ = measureOnce(20_000)

        // **交替**测量：同一轮里先小后大，两侧面对同一段负载
        var small: [TimeInterval] = []
        var large: [TimeInterval] = []
        for _ in 0..<5 {
            small.append(measureOnce(5_000))
            large.append(measureOnce(20_000))
        }
        let smallBest = small.min() ?? 0
        let largeBest = large.min() ?? 0

        // 判据：数据量 4 倍 → 允许 10 倍耗时（线性约 4 倍，O(n²) 会是 16 倍）。
        // 小样本侧加一个地板值：它本身只有几十毫秒，比值在那种量级上不可靠。
        XCTAssertLessThan(largeBest, max(smallBest * 10, 0.5),
                          "5k=\(String(format: "%.3f", smallBest))s → 20k=\(String(format: "%.3f", largeBest))s，疑似超线性"
                            + "（交替测量 5 轮取最好；小样本 5 轮：\(small.map { String(format: "%.3f", $0) })）")
        // 绝对值也要守住：20k 的分析不该要用户等
        XCTAssertLessThan(largeBest, 3.0,
                          "2 万笔的分析最好成绩应远快于 3s（实测 \(String(format: "%.3f", largeBest))s）")
    }
}
