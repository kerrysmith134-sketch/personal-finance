import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 可执行提议的检测器：**只报信号最强的重复记账**。
/// 误报的代价是用户点"冲销"后真的改错了账，所以这里宁严勿松。
final class ActionProposalEngineTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private let account = AccountID()
    private let base = Date(timeIntervalSince1970: 1_780_000_000)

    private func tx(
        _ minor: Int64,
        createdOffset: TimeInterval = 0,
        occurredOffset: TimeInterval = 0,
        merchant: MerchantID? = nil,
        note: String? = nil,
        type: TransactionType = .expense
    ) -> Transaction {
        Transaction(
            accountID: account, type: type,
            amount: Money(unchecked: minor, currency: cny),
            occurredAt: base.addingTimeInterval(occurredOffset),
            merchantID: merchant, note: note, source: .manual,
            createdAt: base.addingTimeInterval(createdOffset)
        )
    }

    func testDetectsDuplicateRecordedWithinWindow() {
        let merchant = MerchantID()
        let first = tx(3_800, createdOffset: 0, merchant: merchant)
        let second = tx(3_800, createdOffset: 60, merchant: merchant)
        let actions = ActionProposalEngine.duplicateCandidates(
            transactions: [first, second], merchantNames: [merchant: "咖啡店"]
        )
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions.first?.duplicateTarget, second.id, "冲销较晚录入的那笔")
        XCTAssertEqual(actions.first?.duplicateKeep, first.id)
        XCTAssertTrue(actions.first?.evidence.first?.contains("咖啡店") == true)
    }

    /// 录入时间相隔很久（比如隔天又喝了一杯同价咖啡）不算重复。
    func testDoesNotFlagWhenRecordedFarApart() {
        let merchant = MerchantID()
        let first = tx(3_800, createdOffset: 0, merchant: merchant)
        let second = tx(3_800, createdOffset: 26 * 3_600, merchant: merchant)
        XCTAssertTrue(ActionProposalEngine.duplicateCandidates(
            transactions: [first, second], merchantNames: [merchant: "咖啡店"]
        ).isEmpty)
    }

    func testDifferentAmountOrLabelAreNotDuplicates() {
        let merchant = MerchantID()
        let other = MerchantID()
        let a = tx(3_800, createdOffset: 0, merchant: merchant)
        let b = tx(3_900, createdOffset: 30, merchant: merchant)   // 金额不同
        let c = tx(3_800, createdOffset: 40, merchant: other)      // 商户不同
        XCTAssertTrue(ActionProposalEngine.duplicateCandidates(
            transactions: [a, b, c], merchantNames: [merchant: "咖啡店", other: "面馆"]
        ).isEmpty)
    }

    /// 已冲销/删除的记录不再提（`countsTowardTotals` 为 false）。
    func testIgnoresNonCountedTransactions() {
        let merchant = MerchantID()
        var first = tx(3_800, createdOffset: 0, merchant: merchant)
        first.financialStatus = .reversed
        let second = tx(3_800, createdOffset: 60, merchant: merchant)
        XCTAssertTrue(ActionProposalEngine.duplicateCandidates(
            transactions: [first, second], merchantNames: [merchant: "咖啡店"]
        ).isEmpty)
    }

    /// 收入重复不在本轮范围（语义不同：可能是两笔到账）。
    func testIgnoresIncome() {
        let merchant = MerchantID()
        let a = tx(100_000, createdOffset: 0, merchant: merchant, type: .income)
        let b = tx(100_000, createdOffset: 30, merchant: merchant, type: .income)
        XCTAssertTrue(ActionProposalEngine.duplicateCandidates(
            transactions: [a, b], merchantNames: [merchant: "公司"]
        ).isEmpty)
    }

    // MARK: - 漏记的固定支出

    private func bill(
        merchant: MerchantID, amount: Int64,
        lastSeen: Date, next: Date, interval: Int = 30,
        kind: RecurringSeries.Kind = .recurringBill
    ) -> RecurringSeries {
        RecurringSeries(
            merchantID: merchant, kind: kind, medianAmountMinor: amount, currency: cny,
            intervalDays: interval, occurrences: 3, lastOccurredAt: lastSeen, nextExpectedAt: next
        )
    }

    /// 该扣没扣 → 提议补记（金额取中位数、日期取预期日）。
    func testMissingBillIsProposed() {
        let merchant = MerchantID()
        let series = bill(
            merchant: merchant, amount: 350_000,
            lastSeen: base.addingTimeInterval(-35 * 86_400),
            next: base.addingTimeInterval(-5 * 86_400)   // 已过 5 天，超过 3 天宽限
        )
        let actions = ActionProposalEngine.missingBillCandidates(
            transactions: [], recurring: [series], merchantNames: [merchant: "房租"], reference: base
        )
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions.first?.kind, .recordMissing)
        XCTAssertEqual(actions.first?.amountMinor, 350_000)
        XCTAssertEqual(actions.first?.label, "房租")
        XCTAssertEqual(actions.first?.missingRecord?.merchantID, merchant)
    }

    /// 已经记过（金额相近）→ 不提议。
    func testMissingBillNotProposedWhenAlreadyRecorded() {
        let merchant = MerchantID()
        let series = bill(
            merchant: merchant, amount: 350_000,
            lastSeen: base.addingTimeInterval(-35 * 86_400),
            next: base.addingTimeInterval(-5 * 86_400)
        )
        let recorded = Transaction(
            accountID: account, type: .expense,
            amount: Money(unchecked: 350_000, currency: cny),
            occurredAt: base.addingTimeInterval(-4 * 86_400),
            merchantID: merchant, source: .manual
        )
        XCTAssertTrue(ActionProposalEngine.missingBillCandidates(
            transactions: [recorded], recurring: [series], merchantNames: [merchant: "房租"], reference: base
        ).isEmpty)
    }

    /// 宽限期内（才过 1 天）不催。
    func testMissingBillWaitsForGracePeriod() {
        let merchant = MerchantID()
        let series = bill(
            merchant: merchant, amount: 350_000,
            lastSeen: base.addingTimeInterval(-31 * 86_400),
            next: base.addingTimeInterval(-1 * 86_400)
        )
        XCTAssertTrue(ActionProposalEngine.missingBillCandidates(
            transactions: [], recurring: [series], merchantNames: [merchant: "房租"], reference: base
        ).isEmpty)
    }

    /// 订阅消失多半是用户自己取消了（省钱），不该催着补记。
    func testSubscriptionIsNotTreatedAsMissingBill() {
        let merchant = MerchantID()
        let series = bill(
            merchant: merchant, amount: 2_500,
            lastSeen: base.addingTimeInterval(-40 * 86_400),
            next: base.addingTimeInterval(-10 * 86_400),
            kind: .subscription
        )
        XCTAssertTrue(ActionProposalEngine.missingBillCandidates(
            transactions: [], recurring: [series], merchantNames: [merchant: "会员"], reference: base
        ).isEmpty)
    }

    // MARK: - 未分类归类

    /// 未分类支出按标签聚成一批（一次只提最大的一组，不刷屏）。
    func testUncategorizedGroupsByLabelAndPicksLargest() {
        let a = tx(1_500, occurredOffset: -86_400, note: "云海肴")
        let b = tx(2_000, occurredOffset: -2 * 86_400, note: "云海肴")
        let c = tx(900, occurredOffset: -3 * 86_400, note: "便利店")
        let actions = ActionProposalEngine.uncategorizedCandidates(transactions: [a, b, c], reference: base.addingTimeInterval(86_400))
        XCTAssertEqual(actions.count, 1, "一次只提一批")
        XCTAssertEqual(actions.first?.kind, .classifyUncategorized)
        XCTAssertEqual(actions.first?.label, "云海肴", "笔数最多的那组优先")
        XCTAssertEqual(actions.first?.uncategorizedTransactions?.count, 2)
        XCTAssertEqual(actions.first?.amountMinor, 3_500, "合计是该组总金额")
    }

    /// 已分类的不进候选（没什么可整理的）。
    func testUncategorizedSkipsClassified() {
        var classified = tx(1_500, occurredOffset: -86_400, note: "云海肴")
        classified.categoryID = CategoryID()
        XCTAssertTrue(ActionProposalEngine.uncategorizedCandidates(
            transactions: [classified], reference: base.addingTimeInterval(86_400)
        ).isEmpty)
    }

    /// 同一秒录三笔（连点）时，应为后两笔各生成一条，且都指向最早那笔为保留项。
    func testTripleTapProducesTwoProposals() {
        let merchant = MerchantID()
        let first = tx(1_200, createdOffset: 0, merchant: merchant)
        let second = tx(1_200, createdOffset: 5, merchant: merchant)
        let third = tx(1_200, createdOffset: 9, merchant: merchant)
        let actions = ActionProposalEngine.duplicateCandidates(
            transactions: [first, second, third], merchantNames: [merchant: "便利店"]
        )
        XCTAssertEqual(actions.count, 2)
        XCTAssertTrue(actions.allSatisfy { $0.duplicateKeep == first.id })
    }
}
