import XCTest
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData


/// **改类型后不该继续挂着报销状态**（第 3 轮 TDD 发现）。
///
/// 可达路径：用户把一笔"待报销的支出"编辑成退款/收入，`amend` 会继承
/// `reimbursement = .pending`。而「待报销」查询现在要求 `type == .expense`，
/// 所以两处都要守住——否则会同时出现"审计里挂着待报销"和"待报销列表里没有"。
final class AmendmentReimbursementTypeTests: XCTestCase {
    private var store: LedgerStore!
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
    }

    private func recordPendingExpense() async throws -> Transaction {
        let account = try await store.fetchAccounts()[0]
        let transaction = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("reimb-1"), type: .expense,
            amount: Money(unchecked: 149_800, currency: .cny), accountID: account.id,
            occurredAt: base, source: .manual
        ))
        try await store.setReimbursement(transactionID: transaction.id, status: .pending)
        return try await store.fetchTransaction(transaction.id)!
    }

    /// 支出 → 改成退款：新记录**不该**再是 pending。
    func testChangingExpenseToRefundClearsReimbursement() async throws {
        let original = try await recordPendingExpense()
        let account = try await store.fetchAccounts()[0]
        let amended = try await store.amend(
            transactionID: original.id,
            to: TransactionAmendment(
                type: .refund, amountMinor: 149_800, currency: .cny,
                accountID: account.id, categoryID: original.categoryID,
                occurredAt: base, note: nil
            ),
            reason: "改成退款", clock: FixedClock(base)
        )
        XCTAssertEqual(amended.reimbursement, .notApplicable,
                       "改成退款后不该还挂着'待报销'")
        let afterRefund = try await store.fetchTransactions()
        XCTAssertTrue(ReimbursementQuery.outstanding(in: afterRefund).isEmpty)
    }

    /// 支出 → 仍改成支出：报销状态**要保留**（用户只是想改金额）。
    func testChangingExpenseAmountKeepsReimbursement() async throws {
        let original = try await recordPendingExpense()
        let account = try await store.fetchAccounts()[0]
        let amended = try await store.amend(
            transactionID: original.id,
            to: TransactionAmendment(
                type: .expense, amountMinor: 150_000, currency: .cny,
                accountID: account.id, categoryID: original.categoryID,
                occurredAt: base, note: nil
            ),
            reason: "金额记错", clock: FixedClock(base)
        )
        XCTAssertEqual(amended.reimbursement, .pending, "只改金额不该丢掉待报销状态")
        let afterAmend = try await store.fetchTransactions()
        XCTAssertEqual(ReimbursementQuery.outstanding(in: afterAmend).count, 1)
    }
}
