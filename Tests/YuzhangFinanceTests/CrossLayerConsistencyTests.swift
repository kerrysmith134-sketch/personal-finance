import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 跨层口径一致性：同一个事实（本月支出、退款、冲销、转账）在不同入口必须给出**同一个数**。
///
/// 为什么单独做这一组：本项目已经因为"同一件事两处各算一遍"栽过两次
/// （首页显示交易类型而账本页显示分类；分类口径改动没同步）。
/// 这类问题不会让程序崩，但会让用户觉得"这个 App 说话前后不一致"，最难发现也最伤信任。
/// 这里把几个统计入口拉到一起两两对账。
final class CrossLayerConsistencyTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        return calendar
    }()
    private let cny = CurrencyCode.cny
    private let reference: Date = {
        var components = DateComponents()
        components.year = 2026; components.month = 10; components.day = 20; components.hour = 20
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        return calendar.date(from: components)!
    }()

    private func day(_ day: Int, _ hour: Int = 10) -> Date {
        var components = calendar.dateComponents([.year, .month], from: reference)
        components.day = day
        components.hour = hour
        return calendar.date(from: components)!
    }

    private let diningID = CategoryID()
    private let transportID = CategoryID()

    private var categories: [CategoryRecord] {
        [
            CategoryRecord(id: diningID, name: "餐饮", isDefault: false, kind: .expense),
            CategoryRecord(id: transportID, name: "交通", isDefault: false, kind: .expense),
        ]
    }

    private func tx(
        _ type: TransactionType,
        _ minor: Int64,
        _ date: Date,
        category: CategoryID? = nil,
        status: FinancialStatus = .active,
        workflow: WorkflowStatus = .confirmed
    ) -> Transaction {
        Transaction(
            accountID: AccountID(),
            type: type,
            amount: Money(unchecked: minor, currency: cny),
            occurredAt: date,
            categoryID: category,
            source: .manual,
            financialStatus: status,
            workflowStatus: workflow
        )
    }

    private var monthInterval: DateInterval {
        let start = calendar.date(from: calendar.dateComponents([.year, .month], from: reference))!
        return DateInterval(start: start, end: reference)
    }

    // MARK: - 同一事实，两处必须一致

    /// 首页卡片的「本月已支出/收入」（CashflowEngine）与账本页的趋势（LedgerAnalytics）
    /// 是对同一份数据的两种算法，必须给出同一个数。
    func testHomeAndLedgerAgreeOnThisMonth() {
        let transactions = [
            tx(.expense, 2_500, day(3), category: diningID),
            tx(.expense, 3_500, day(5), category: diningID),
            tx(.income, 1_500_000, day(10)),
            tx(.refund, 1_000, day(12), category: diningID),
            tx(.transfer, 500_000, day(15)),
            // 冲销/删除的不能计入任何一边
            tx(.expense, 99_900, day(16), category: diningID, status: .reversed),
            tx(.expense, 88_800, day(17), category: diningID, status: .deleted),
            // 未确认的草稿也不能计入
            tx(.expense, 77_700, day(18), category: diningID, workflow: .pendingConfirmation),
        ]
        let flow = CashflowEngine.cashflow(transactions: transactions, period: monthInterval, currency: cny)
        let series = LedgerAnalytics.monthlySeries(
            transactions: transactions, months: 6, reference: reference, currency: cny, calendar: calendar
        )
        let thisMonth = series.last
        XCTAssertNotNil(thisMonth)
        XCTAssertEqual(flow.expenseMinor, thisMonth?.expenseMinor, "首页与账本的「本月支出」必须一致")
        XCTAssertEqual(flow.incomeMinor, thisMonth?.incomeMinor, "首页与账本的「本月收入」必须一致")
        // 期望值独立算一遍：2500 + 3500 − 1000（退款冲减）= 5000
        XCTAssertEqual(flow.expenseMinor, 5_000)
        XCTAssertEqual(flow.incomeMinor, 1_500_000)
    }

    /// 分类构成之和必须等于总支出（同一份数据，两个入口不能对不上）。
    func testCategorySlicesSumToTotalExpense() {
        let transactions = [
            tx(.expense, 2_500, day(3), category: diningID),
            tx(.expense, 1_200, day(4), category: transportID),
            tx(.expense, 800, day(5), category: diningID),
            tx(.income, 500_000, day(6)),
            tx(.transfer, 100_000, day(7)),
        ]
        let slices = SpendingEngine.byCategory(
            transactions: transactions, categories: categories,
            period: monthInterval, currency: cny
        )
        let sliceTotal = slices.reduce(Int64(0)) { $0 + $1.totalMinor }
        let flow = CashflowEngine.cashflow(transactions: transactions, period: monthInterval, currency: cny)
        XCTAssertEqual(sliceTotal, flow.expenseMinor, "分类构成之和应等于总支出")
        XCTAssertEqual(sliceTotal, 4_500)
    }

    /// 转账是三处都不计入的（Transfer Neutrality）。
    func testTransferIsNeutralEverywhere() {
        let onlyTransfer = [tx(.transfer, 999_900, day(8))]
        let flow = CashflowEngine.cashflow(transactions: onlyTransfer, period: monthInterval, currency: cny)
        XCTAssertEqual(flow.expenseMinor, 0)
        XCTAssertEqual(flow.incomeMinor, 0)
        let slices = SpendingEngine.byCategory(
            transactions: onlyTransfer, categories: categories, period: monthInterval, currency: cny
        )
        XCTAssertTrue(slices.isEmpty, "转账不该出现在支出构成里")
    }

    /// 冲销/删除的账在所有入口都不能计入（这是"改错账不影响统计"的底线）。
    func testInactiveTransactionsAreExcludedEverywhere() {
        let transactions = [
            tx(.expense, 2_500, day(3), category: diningID),
            tx(.expense, 5_000, day(4), category: transportID, status: .reversed),
            tx(.expense, 6_000, day(5), category: transportID, status: .deleted),
        ]
        let flow = CashflowEngine.cashflow(transactions: transactions, period: monthInterval, currency: cny)
        XCTAssertEqual(flow.expenseMinor, 2_500, "被冲销/删除的账不能计入")

        let slices = SpendingEngine.byCategory(
            transactions: transactions, categories: categories, period: monthInterval, currency: cny
        )
        XCTAssertEqual(slices.reduce(Int64(0)) { $0 + $1.totalMinor }, 2_500)

        let series = LedgerAnalytics.monthlySeries(
            transactions: transactions, months: 2, reference: reference, currency: cny, calendar: calendar
        )
        XCTAssertEqual(series.last?.expenseMinor, 2_500)
    }

    /// 退款只冲减支出，绝不进收入（否则同一笔钱会被算两次）。
    func testRefundReducesExpenseAndNeverCountsAsIncome() {
        let transactions = [
            tx(.expense, 10_000, day(3), category: diningID),
            tx(.refund, 3_000, day(4), category: diningID),
        ]
        let flow = CashflowEngine.cashflow(transactions: transactions, period: monthInterval, currency: cny)
        XCTAssertEqual(flow.expenseMinor, 7_000, "退款冲减支出")
        XCTAssertEqual(flow.incomeMinor, 0, "退款不是收入")
    }

    /// 退款退多了也不能出现负支出（会把「花了多少」显示成负数）。
    func testRefundCannotMakeExpenseNegative() {
        let transactions = [
            tx(.expense, 1_000, day(3), category: diningID),
            tx(.refund, 9_900, day(4), category: diningID),
        ]
        let flow = CashflowEngine.cashflow(transactions: transactions, period: monthInterval, currency: cny)
        XCTAssertGreaterThanOrEqual(flow.expenseMinor, 0, "支出不能为负")
        let series = LedgerAnalytics.monthlySeries(
            transactions: transactions, months: 2, reference: reference, currency: cny, calendar: calendar
        )
        XCTAssertGreaterThanOrEqual(series.last?.expenseMinor ?? 0, 0)
    }

    /// 预算口径与总支出口径一致：所有预算的"已花"之和不能超过总支出。
    func testBudgetSpendingNeverExceedsTotalExpense() {
        let transactions = [
            tx(.expense, 2_500, day(3), category: diningID),
            tx(.expense, 1_200, day(4), category: transportID),
            tx(.refund, 500, day(5), category: diningID),
        ]
        let budgets = [
            CategoryBudget(categoryID: diningID, monthlyMinor: 100_000),
            CategoryBudget(categoryID: transportID, monthlyMinor: 50_000),
        ]
        let statuses = BudgetEngine.statuses(
            transactions: transactions, categories: categories, budgets: budgets,
            reference: reference, currency: cny, calendar: calendar
        )
        let spent = statuses.reduce(Int64(0)) { $0 + $1.spentMinor }
        let flow = CashflowEngine.cashflow(transactions: transactions, period: monthInterval, currency: cny)
        XCTAssertLessThanOrEqual(spent, flow.expenseMinor, "预算里的已花不能超过总支出（口径不能各算各的）")
    }
}
