import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **冲正/删除的连带效果**（TDD，新领域）。
///
/// 这一轮加了拆分与归属之后，"删掉一笔"不再只是改一个状态——
/// 那笔身上还挂着**分类拆分**与**归属**。如果它们活着，
/// 报表会把已经删掉的钱继续算进分类合计与"为谁花的"，
/// 而**账目总额又是对的**（因为总额算的是 `countsTowardTotals`）——
/// 于是出现"分项加起来不等于总额"这种最难查的不一致。
final class CorrectionSideEffectTests: XCTestCase {
    private var store: LedgerStore!
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
    }

    private func record(_ amountMinor: Int64, type: TransactionType = .expense) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: type,
            amount: Money(unchecked: amountMinor, currency: .cny),
            accountID: (try await store.fetchAccounts())[0].id,
            occurredAt: base, source: .manual
        ))
    }

    /// 删除一笔之后，它的**分类拆分不应该还活着**。
    ///
    /// 否则分类报表会把删掉的钱算进去——而账目总额又是对的，两边对不上。
    func testDeletingATransactionClearsItsCategorySplits() async throws {
        let transaction = try await record(12_860)
        let daily = try await store.ensureCategory(named: "日用")
        try await store.saveCategorySplits(transactionID: transaction.id, splits: [
            CategorySplit(categoryID: daily.id, amountMinor: 12_860, itemNames: ["炒锅"]),
        ])
        let initialSplits = try await store.fetchCategorySplits(transactionID: transaction.id)
        XCTAssertEqual(initialSplits.count, 1)

        _ = try await store.correct(transactionID: transaction.id, mode: .delete, reason: "误记")

        let splits = try await store.fetchCategorySplits(transactionID: transaction.id)
        XCTAssertTrue(splits.isEmpty,
                      "删除后拆分必须清掉——否则分类报表会把删掉的钱继续算进去（而总额又是对的）")
    }

    /// 冲销同理。
    func testReversingATransactionClearsItsCategorySplits() async throws {
        let transaction = try await record(5_000)
        let daily = try await store.ensureCategory(named: "日用")
        try await store.saveCategorySplits(transactionID: transaction.id, splits: [
            CategorySplit(categoryID: daily.id, amountMinor: 5_000),
        ])

        _ = try await store.correct(transactionID: transaction.id, mode: .reverse, reason: "记错了")

        let splits = try await store.fetchCategorySplits(transactionID: transaction.id)
        XCTAssertTrue(splits.isEmpty, "冲销后拆分必须清掉")
    }

    /// 删除一笔之后，它不该再出现在"为谁花的"报表里。
    func testDeletingATransactionRemovesItFromBeneficiaryReport() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let transaction = try await record(68_000)
        try await store.setBeneficiary(transactionID: transaction.id, tagID: son.id)

        _ = try await store.correct(transactionID: transaction.id, mode: .delete, reason: "误记")

        let summary = BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(),
            tags: try await store.fetchBeneficiaryTags(), currency: .cny
        )
        XCTAssertTrue(summary.perTag.isEmpty, "删掉的账不该还挂在儿子名下：\(summary.perTag)")
        XCTAssertEqual(summary.unattributedMinor, 0, "也不该落进未归属")
    }

    /// 删除一笔"待报销"的支出后，它不该继续占着"待报销"清单。
    func testDeletingAPendingReimbursementRemovesItFromOutstanding() async throws {
        let transaction = try await record(200_000)
        try await store.setReimbursement(transactionID: transaction.id, status: .pending)
        let before = try await store.fetchOutstandingReimbursements()
        XCTAssertEqual(before.count, 1)

        _ = try await store.correct(transactionID: transaction.id, mode: .delete, reason: "误记")

        let after = try await store.fetchOutstandingReimbursements()
        XCTAssertTrue(after.isEmpty, "删掉的账不该还在待报销里（否则用户会去追一笔不存在的报销）")
    }

    /// 冲正后**账目金额不能被改动**（冲正是"作废"，不是"删行"）。
    func testReversalKeepsTheRowAndItsAmount() async throws {
        let transaction = try await record(9_900)
        _ = try await store.correct(transactionID: transaction.id, mode: .reverse, reason: "记错了")

        let refreshed = try await store.fetchTransaction(transaction.id)
        XCTAssertNotNil(refreshed, "冲正保留行（历史不重写）")
        XCTAssertEqual(refreshed?.amount.minorUnits, 9_900, "金额不能被改动")
        XCTAssertEqual(refreshed?.financialStatus, .reversed)
    }

    /// 冲正**不影响统计**（`countsTowardTotals` 为假）。
    func testReversedTransactionIsExcludedFromTotals() async throws {
        let transaction = try await record(9_900)
        _ = try await store.correct(transactionID: transaction.id, mode: .reverse, reason: "记错了")

        let flow = CashflowEngine.cashflow(
            transactions: try await store.fetchTransactions(),
            period: DateInterval(start: base.addingTimeInterval(-86_400), end: base.addingTimeInterval(86_400)),
            currency: .cny
        )
        XCTAssertEqual(flow.expenseMinor, 0, "冲销后不该再计入支出")
    }
}

// MARK: - 编辑一笔（走"冲销原记录 + 重记"）之后的连带状态

/// 编辑实现是"冲销 + 重记一笔新的"，所以**新记录必须继承那些不属于金额的属性**。
/// 否则用户只改了金额，却顺带丢掉了归属、报销状态、小票明细——
/// 而他完全没有被告知（金额变了，这些"看起来"就该保留）。
final class AmendmentSideEffectTests: XCTestCase {
    private var store: LedgerStore!
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
    }

    private func record(_ amountMinor: Int64) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: .expense,
            amount: Money(unchecked: amountMinor, currency: .cny),
            accountID: (try await store.fetchAccounts())[0].id,
            occurredAt: base, source: .manual
        ))
    }

    private func amend(_ transaction: Transaction, toAmount: Int64) async throws -> Transaction {
        let account = try await store.fetchAccounts()[0]
        return try await store.amend(
            transactionID: transaction.id,
            to: TransactionAmendment(
                type: .expense, amountMinor: toAmount, currency: .cny,
                accountID: account.id, categoryID: transaction.categoryID,
                occurredAt: base, note: transaction.note
            ),
            reason: "改金额",
            clock: FixedClock(base)
        )
    }

    /// 编辑**不该丢掉归属**。
    func testAmendingKeepsTheBeneficiaryAssignment() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let transaction = try await record(6_800)
        try await store.setBeneficiary(transactionID: transaction.id, tagID: son.id)

        let replacement = try await amend(transaction, toAmount: 8_800)

        XCTAssertEqual(replacement.beneficiaryTagID, son.id,
                       "只改了金额，归属不该消失（用户没有被告知会丢）")
        let summary = BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(),
            tags: try await store.fetchBeneficiaryTags(), currency: .cny
        )
        XCTAssertEqual(summary.perTag.first?.amountMinor, 8_800, "报表要看到改后的金额")
    }

    /// 编辑**不该丢掉报销状态**。
    func testAmendingKeepsTheReimbursementStatus() async throws {
        let transaction = try await record(200_000)
        try await store.setReimbursement(transactionID: transaction.id, status: .pending)

        let replacement = try await amend(transaction, toAmount: 210_000)

        XCTAssertEqual(replacement.reimbursement, .pending,
                       "只改了金额，'这笔要报销'不该被忘掉")
        let outstanding = try await store.fetchOutstandingReimbursements()
        XCTAssertEqual(outstanding.count, 1, "待报销清单里还该有这一笔")
        XCTAssertEqual(outstanding.first?.amount.minorUnits, 210_000)
    }

    /// 编辑后**原记录的拆分必须清掉**（否则它会被算进分类报表，而原记录已作废）。
    func testAmendingClearsSplitsOnTheReversedOriginal() async throws {
        let transaction = try await record(12_860)
        let daily = try await store.ensureCategory(named: "日用")
        try await store.saveCategorySplits(transactionID: transaction.id, splits: [
            CategorySplit(categoryID: daily.id, amountMinor: 12_860),
        ])

        _ = try await amend(transaction, toAmount: 15_000)

        let stale = try await store.fetchCategorySplits(transactionID: transaction.id)
        XCTAssertTrue(stale.isEmpty, "原记录已作废，它的拆分必须清掉（否则报表重复计入）")
    }
}
