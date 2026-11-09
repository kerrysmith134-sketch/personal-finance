import XCTest
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

/// 轮 15：**聚合求和不得因巨款崩溃**（饱和而非 trap / 回绕）。
///
/// 金额来自用户输入、CSV 导入、OCR 文本——都不可信。两笔 `Int64.max/2` 的"收入"
/// 相加若用裸 `+=` 就是运行时 trap：整个 App 崩掉（实测探针：`CashflowEngine.cashflow`
/// 直接崩溃，不是抛错）。项目已有教训"防火墙不能因为要拦的数字太大而自己炸掉"。
final class OverflowSafetyTests: XCTestCase {
    private let huge = Int64.max / 2 + 10
    private var period: DateInterval {
        DateInterval(start: Date().addingTimeInterval(-86_400), duration: 2 * 86_400)
    }

    private func tx(_ type: TransactionType, _ minor: Int64, category: CategoryID? = nil) -> Transaction {
        Transaction(
            accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: Date(), categoryID: category, source: .manual
        )
    }

    // MARK: - 饱和度语义本身

    func testSafeInt64SaturatesInsteadOfTrapping() {
        XCTAssertEqual(SafeInt64.adding(Int64.max, 1), Int64.max)
        XCTAssertEqual(SafeInt64.adding(Int64.min, -1), Int64.min)
        XCTAssertEqual(SafeInt64.adding(3, 4), 7)
        XCTAssertEqual(SafeInt64.subtracting(Int64.min, 1), Int64.min)
        XCTAssertEqual(SafeInt64.subtracting(Int64.max, -1), Int64.max)
        XCTAssertEqual(SafeInt64.subtracting(10, 4), 6)
        XCTAssertEqual(SafeInt64.multiplying(Int64.max, 2), Int64.max)
        XCTAssertEqual(SafeInt64.multiplying(-Int64.max, 2), Int64.min)
        XCTAssertEqual(SafeInt64.multiplying(6, 7), 42)
    }

    // MARK: - 引擎聚合（以前这里直接崩）

    func testCashflowSurvivesOverflowAndSaturates() {
        let flow = CashflowEngine.cashflow(
            transactions: [tx(.income, huge), tx(.income, huge)],
            period: period, currency: .cny
        )
        XCTAssertEqual(flow.incomeMinor, Int64.max, "饱和到上界，而不是崩或回绕成负数")
    }

    func testSpendingByCategorySurvivesOverflow() {
        let category = CategoryID()
        let slices = SpendingEngine.byCategory(
            transactions: [tx(.expense, huge, category: category), tx(.expense, huge, category: category)],
            categories: [CategoryRecord(id: category, name: "餐饮")],
            period: period, currency: .cny
        )
        XCTAssertEqual(slices.first?.totalMinor, Int64.max)
        XCTAssertEqual(slices.first?.count, 2)
    }

    func testAnalyticsSurvivesOverflow() {
        let category = CategoryID()
        let txs = [tx(.expense, huge, category: category), tx(.expense, huge, category: category)]
        let categories = [CategoryRecord(id: category, name: "餐饮")]
        // 趋势/排行/日桶三条最常被首页与分析页调用的聚合路径
        let trends = LedgerAnalytics.categoryTrends(
            transactions: txs, categories: categories,
            current: period, previous: period, currency: .cny
        )
        XCTAssertEqual(trends.first?.currentMinor, Int64.max)
        let merchants = LedgerAnalytics.topMerchants(
            transactions: txs, merchantNames: [:], period: period, currency: .cny
        )
        XCTAssertNotNil(merchants)
        let weekday = LedgerAnalytics.weekdayProfile(
            transactions: txs, period: period, currency: .cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertNotNil(weekday)
        let curve = LedgerAnalytics.savingsCurve(
            transactions: txs, period: period, currency: .cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertFalse(curve.isEmpty, "日桶聚合不得因巨款崩溃")
    }

    /// 正常金额完全不受影响（饱和只在越界时发生）。
    func testNormalAmountsUnchanged() {
        let flow = CashflowEngine.cashflow(
            transactions: [tx(.income, 150_000), tx(.expense, 30_000), tx(.refund, 5_000)],
            period: period, currency: .cny
        )
        XCTAssertEqual(flow.incomeMinor, 150_000)
        XCTAssertEqual(flow.expenseMinor, 25_000, "支出净额 = 支出 − 退款")
        XCTAssertEqual(flow.refundMinor, 5_000, "退款原始额单独保留")
    }
}
