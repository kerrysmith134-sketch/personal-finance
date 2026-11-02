import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 提议检测器的边界：**误报的代价是用户按了按钮、账被改错**。
/// 所以每条判定都要把"不该提"的边界钉住。
final class ActionProposalBoundaryTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private let account = AccountID()
    private let otherAccount = AccountID()
    private let base = Date(timeIntervalSince1970: 1_780_000_000)

    private func tx(
        _ minor: Int64,
        createdOffset: TimeInterval = 0,
        occurredOffset: TimeInterval = 0,
        accountID: AccountID? = nil,
        merchant: MerchantID? = nil,
        note: String? = nil,
        type: TransactionType = .expense,
        category: CategoryID? = nil
    ) -> Transaction {
        Transaction(
            accountID: accountID ?? account, type: type,
            amount: Money(unchecked: minor, currency: cny),
            occurredAt: base.addingTimeInterval(occurredOffset),
            merchantID: merchant, categoryID: category, note: note, source: .manual,
            createdAt: base.addingTimeInterval(createdOffset)
        )
    }

    // 第 19 轮：不同账户的"同金额同商户"不是重复（两个人各付一杯咖啡）。
    func testDifferentAccountsAreNotDuplicates() {
        let merchant = MerchantID()
        let a = tx(3_800, createdOffset: 0, merchant: merchant)
        let b = tx(3_800, createdOffset: 30, accountID: otherAccount, merchant: merchant)
        XCTAssertTrue(ActionProposalEngine.duplicateCandidates(
            transactions: [a, b], merchantNames: [merchant: "咖啡店"]
        ).isEmpty)
    }

    // 第 20 轮：窗口边界是**闭区间**（正好 10 分钟仍算重复）。
    func testDuplicateWindowIsInclusiveAtBoundary() {
        let merchant = MerchantID()
        let a = tx(3_800, createdOffset: 0, merchant: merchant)
        let b = tx(3_800, createdOffset: ActionProposalEngine.duplicateWindow, merchant: merchant)
        XCTAssertEqual(ActionProposalEngine.duplicateCandidates(
            transactions: [a, b], merchantNames: [merchant: "咖啡店"]
        ).count, 1)
    }

    // 第 21 轮：未分类只回溯 90 天——太老的账不该每天来催。
    func testUncategorizedRespectsLookback() {
        let old = tx(1_500, occurredOffset: -120 * 86_400, note: "云海肴")
        XCTAssertTrue(ActionProposalEngine.uncategorizedCandidates(
            transactions: [old], reference: base
        ).isEmpty, "超过回溯窗口的旧账不提")
    }

    // 第 22 轮：一次最多处理 5 笔（按钮点下去的后果要可预期）。
    func testUncategorizedCapsTransactionCount() {
        let ids = (0..<8).map { _ in tx(1_000, occurredOffset: -86_400, note: "便利店") }
        let actions = ActionProposalEngine.uncategorizedCandidates(
            transactions: ids, reference: base
        )
        XCTAssertEqual(actions.first?.uncategorizedTransactions?.count, 5)
        XCTAssertTrue(actions.first?.evidence.contains { $0.contains("8 笔") } == true,
                      "事实里要如实说总共几笔")
    }

    // 第 23 轮：金额偏离中位数超过 ±25% → 视为"已记过"（涨价/换套餐不是漏记）。
    func testMissingBillToleratesAmountDrift() {
        let merchant = MerchantID()
        let series = RecurringSeries(
            merchantID: merchant, kind: .recurringBill, medianAmountMinor: 300_000,
            currency: cny, intervalDays: 30, occurrences: 3,
            lastOccurredAt: base.addingTimeInterval(-35 * 86_400),
            nextExpectedAt: base.addingTimeInterval(-5 * 86_400)
        )
        let drifted = tx(250_000, occurredOffset: -4 * 86_400, merchant: merchant)
        // 300000 → 250000 是 -16.7%，在 ±25% 内 → 认为已记过。
        XCTAssertTrue(ActionProposalEngine.missingBillCandidates(
            transactions: [drifted], recurring: [series],
            merchantNames: [merchant: "房租"], reference: base
        ).isEmpty)
    }

    // 第 24 轮：多个漏记时按发生时间**倒序**（最近的那笔先提）。
    func testMissingBillsSortedNewestFirst() {
        let rent = MerchantID()
        let loan = MerchantID()
        let rentSeries = RecurringSeries(
            merchantID: rent, kind: .recurringBill, medianAmountMinor: 350_000,
            currency: cny, intervalDays: 30, occurrences: 3,
            lastOccurredAt: base.addingTimeInterval(-40 * 86_400),
            nextExpectedAt: base.addingTimeInterval(-10 * 86_400)
        )
        let loanSeries = RecurringSeries(
            merchantID: loan, kind: .recurringBill, medianAmountMinor: 500_000,
            currency: cny, intervalDays: 30, occurrences: 3,
            lastOccurredAt: base.addingTimeInterval(-35 * 86_400),
            nextExpectedAt: base.addingTimeInterval(-5 * 86_400)
        )
        let actions = ActionProposalEngine.missingBillCandidates(
            transactions: [], recurring: [rentSeries, loanSeries],
            merchantNames: [rent: "房租", loan: "房贷"], reference: base
        )
        XCTAssertEqual(actions.count, 2)
        XCTAssertEqual(actions.first?.label, "房贷", "较新的漏记排前面")
    }
}
