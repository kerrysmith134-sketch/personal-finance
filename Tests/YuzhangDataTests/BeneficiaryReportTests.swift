import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **身份标签报表**口径（TDD：先写期望，再补齐实现）。
///
/// 报表要回答的是"**我到底为谁花了多少**"，所以每条断言都围绕"口径不能含糊"：
/// 区间、币种、哪些类型算、未归属是否同口径。
final class BeneficiaryReportTests: XCTestCase {
    private var store: LedgerStore!
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
        // 多币种与转账都要有对应的账户才能记（账本会拒绝币种不匹配/缺目标账户）
        _ = try await store.createAccount(
            name: "美元", type: .bank, currency: .usd, initialBalanceMinor: 1_000_000
        )
        _ = try await store.createAccount(
            name: "储蓄", type: .bank, currency: .cny, initialBalanceMinor: 1_000_000
        )
    }

    private func account(for currency: CurrencyCode) async throws -> AccountID {
        let accounts = try await store.fetchAccounts()
        return (accounts.first { $0.currency == currency } ?? accounts[0]).id
    }

    private func record(
        _ amountMinor: Int64, at when: Date, type: TransactionType = .expense,
        currency: CurrencyCode = .cny, tag: BeneficiaryTagID? = nil
    ) async throws {
        let source = try await account(for: currency)
        // 转账目标必须是**同币种**的另一个账户
        let destination = type == .transfer
            ? (try await store.fetchAccounts().first { $0.id != source && $0.currency == currency })?.id
            : nil
        let transaction = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: type,
            amount: Money(unchecked: amountMinor, currency: currency),
            accountID: source, destinationAccountID: destination,
            occurredAt: when, source: .manual
        ))
        if let tag {
            try await store.setBeneficiary(transactionID: transaction.id, tagID: tag)
        }
    }

    private func summary(period: DateInterval?) async throws -> BeneficiarySummary {
        BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(),
            tags: try await store.fetchBeneficiaryTags(),
            currency: .cny, period: period
        )
    }

    // MARK: 轮次 1 · 时间区间

    /// 区间是**半开** `[start, end)`：边界那一天不能既算进去又算不进去。
    func testPeriodFilterIsHalfOpenAndMatchesCashflowConvention() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        try await record(10_000, at: date(2026, 10, 1), tag: son.id)    // 区间内（起始当天）
        try await record(20_000, at: date(2026, 10, 15), tag: son.id)   // 区间内
        try await record(40_000, at: date(2026, 11, 1), tag: son.id)    // **区间外**（end 当天）
        try await record(80_000, at: date(2026, 9, 30), tag: son.id)    // 区间外（start 前一天）

        let period = DateInterval(start: date(2026, 10, 1), end: date(2026, 11, 1))
        let result = try await summary(period: period)
        XCTAssertEqual(result.perTag.first?.amountMinor, 30_000, "只算 [10/1, 11/1) 内的")
        XCTAssertEqual(result.perTag.first?.count, 2)
    }

    /// **未归属必须与各人同区间**——否则报表里"未归属"这一行会和别的行不是一回事。
    func testUnattributedUsesTheSamePeriodAsTaggedRows() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        try await record(10_000, at: date(2026, 10, 5), tag: son.id)
        try await record(30_000, at: date(2026, 10, 6), tag: nil)       // 区间内未归属
        try await record(99_000, at: date(2026, 12, 1), tag: nil)       // 区间外未归属

        let result = try await summary(period: DateInterval(start: date(2026, 10, 1), end: date(2026, 11, 1)))
        XCTAssertEqual(result.unattributedMinor, 30_000, "区间外的未归属不该混进来")
        XCTAssertEqual(result.unattributedCount, 1)
        // 完整性在这个区间内也要成立
        XCTAssertTrue(BeneficiaryRule.isComplete(summary: result, totalSpendingMinor: 40_000))
    }

    // MARK: 轮次 2 · 币种

    /// 只看目标币种：美元支出不该混进人民币报表。
    func testOtherCurrenciesAreExcluded() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        try await record(10_000, at: date(2026, 10, 5), currency: .cny, tag: son.id)
        try await record(50_000, at: date(2026, 10, 5), currency: .usd, tag: son.id)

        let result = try await summary(period: nil)
        XCTAssertEqual(result.perTag.first?.amountMinor, 10_000, "美元那笔不该进人民币报表")
    }

    // MARK: 轮次 3 · 哪些类型算

    /// **退款不算"为谁花的"**：它是把钱拿回来。
    ///
    /// 这条尤其要紧：报销冲抵走的就是 refund。若算进来，
    /// "给儿子垫的钱"会在报销后**再被计一次**，数字直接翻倍。
    func testRefundsAndTransfersAreNotAttributed() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        try await record(10_000, at: date(2026, 10, 5), type: .expense, tag: son.id)
        try await record(10_000, at: date(2026, 10, 6), type: .refund, tag: son.id)
        try await record(20_000, at: date(2026, 10, 7), type: .transfer, tag: son.id)
        try await record(30_000, at: date(2026, 10, 8), type: .income, tag: son.id)

        let result = try await summary(period: nil)
        XCTAssertEqual(result.perTag.first?.amountMinor, 10_000, "只有支出算「为谁花的」")
        XCTAssertEqual(result.perTag.first?.count, 1)
    }

    // MARK: 轮次 4 · 明细与合计自洽

    /// 点进某个标签看到的明细，条数/合计必须与汇总完全一致。
    func testDrillDownTransactionsAgreeWithSummary() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let me = try await store.ensureBeneficiaryTag(named: "我")
        try await record(10_000, at: date(2026, 10, 5), tag: son.id)
        try await record(20_000, at: date(2026, 10, 6), tag: son.id)
        try await record(70_000, at: date(2026, 10, 7), tag: me.id)
        try await record(55_000, at: date(2026, 10, 8), tag: nil)

        let period = DateInterval(start: date(2026, 10, 1), end: date(2026, 11, 1))
        let transactions = try await store.fetchTransactions()
        let result = BeneficiaryEngine.summary(
            transactions: transactions, tags: try await store.fetchBeneficiaryTags(),
            currency: .cny, period: period
        )
        let sonRow = try XCTUnwrap(result.perTag.first { $0.tag.name == "儿子" })
        let sonDetail = BeneficiaryEngine.transactions(
            forTag: son.id, transactions: transactions, currency: .cny, period: period
        )
        XCTAssertEqual(sonDetail.count, sonRow.count, "明细条数与汇总必须一致")
        XCTAssertEqual(sonDetail.reduce(0) { $0 + $1.amount.minorUnits }, sonRow.amountMinor,
                       "明细合计与汇总必须一致")

        // 未归属也能下钻
        let unattributed = BeneficiaryEngine.transactions(
            forTag: nil, transactions: transactions, currency: .cny, period: period
        )
        XCTAssertEqual(unattributed.count, result.unattributedCount)
        XCTAssertEqual(unattributed.reduce(0) { $0 + $1.amount.minorUnits }, result.unattributedMinor)
    }

    /// 明细按时间倒序（最近的在最上面）。
    func testDrillDownIsNewestFirst() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        try await record(10_000, at: date(2026, 10, 5), tag: son.id)
        try await record(20_000, at: date(2026, 10, 20), tag: son.id)
        try await record(30_000, at: date(2026, 10, 12), tag: son.id)

        let detail = BeneficiaryEngine.transactions(
            forTag: son.id, transactions: try await store.fetchTransactions(), currency: .cny
        )
        XCTAssertEqual(detail.map(\.amount.minorUnits), [20_000, 30_000, 10_000])
    }

    // MARK: 轮次 5 · 多标签同币种完整性

    /// 多个标签 + 未归属，完整性必须成立（各人合计 + 未归属 == 区间内总支出）。
    func testCompletenessAcrossMultipleTags() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let daughter = try await store.ensureBeneficiaryTag(named: "女儿")
        let me = try await store.ensureBeneficiaryTag(named: "我")
        try await record(10_000, at: date(2026, 10, 5), tag: son.id)
        try await record(20_000, at: date(2026, 10, 6), tag: daughter.id)
        try await record(30_000, at: date(2026, 10, 7), tag: me.id)
        try await record(40_000, at: date(2026, 10, 8), tag: nil)

        let period = DateInterval(start: date(2026, 10, 1), end: date(2026, 11, 1))
        let result = try await summary(period: period)
        XCTAssertEqual(result.perTag.count, 3)
        XCTAssertEqual(result.attributedMinor, 60_000)
        XCTAssertTrue(BeneficiaryRule.isComplete(summary: result, totalSpendingMinor: 100_000))
    }
}
