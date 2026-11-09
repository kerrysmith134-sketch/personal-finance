import XCTest
import Foundation
import YuzhangFinance
import YuzhangDomain
@testable import YuzhangData

/// 轮 12–14：**"作废"必须穿透到所有派生口径**（预算 / 目标 / 报销关系链）。
///
/// 项目历史教训（docs/27 铁律）：删除/冲正后分类拆分还活着 → 分项加起来不等于总额。
/// 同一类问题会在每个派生口径上各犯一次——所以逐条钉：冲销后的钱不能再算进
/// 预算已用、目标已存、报销冲抵关系。
final class ReversalPropagationTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var ref: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
    }

    private func makeStore() async throws -> (LedgerStore, AccountID) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000
        )
        return (store, account.id)
    }

    private func expense(
        _ store: LedgerStore, account: AccountID, minor: Int64, category: CategoryID?
    ) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: .expense,
            amount: Money(unchecked: minor, currency: .cny),
            accountID: account, occurredAt: ref, categoryID: category, source: .manual
        ))
    }

    // MARK: - 轮 12：预算执行不含已冲销的支出

    func testBudgetSpentExcludesReversedExpense() async throws {
        let (store, account) = try await makeStore()
        let category = try await store.createCategory(name: "测试预算类", kind: .expense)
        let tx = try await expense(store, account: account, minor: 30_000, category: category.id)
        let budget = CategoryBudget(categoryID: category.id, monthlyMinor: 100_000)
        let categories = try await store.fetchCategories()

        let before = BudgetEngine.statuses(
            transactions: try await store.fetchTransactions(), categories: categories,
            budgets: [budget], reference: ref, currency: .cny, calendar: calendar
        )
        XCTAssertEqual(before.first?.spentMinor, 30_000, "前置：已用 300")

        _ = try await store.correct(transactionID: tx.id, mode: .reverse, reason: "记错了")
        let after = BudgetEngine.statuses(
            transactions: try await store.fetchTransactions(), categories: categories,
            budgets: [budget], reference: ref, currency: .cny, calendar: calendar
        )
        XCTAssertEqual(after.first?.spentMinor, 0, "冲销后的支出不能再占预算（否则用户以为已花超）")
    }

    // MARK: - 轮 13：目标进度不含已冲销的收入

    func testGoalProgressExcludesReversedIncome() async throws {
        let (store, account) = try await makeStore()
        let goal = GoalDefinition(
            name: "旅行", targetMinor: 500_000, currency: .cny,
            deadline: nil, createdAt: ref.addingTimeInterval(-30 * 86_400)
        )
        let income = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: .income,
            amount: Money(unchecked: 100_000, currency: .cny),
            // 放在 ref 之前一小时：进度区间是半开的 [createdAt, reference)，
            // 恰好等于右端点的交易会被排除（既有口径，见 CashflowEngine 的区间语义）
            accountID: account, occurredAt: ref.addingTimeInterval(-3_600), source: .manual
        ))
        let txs = try await store.fetchTransactions()
        let before = GoalEngine.progress(goal: goal, transactions: txs, reference: ref)
        XCTAssertEqual(before.savedMinor, 100_000, "前置：已存 1000")

        _ = try await store.correct(transactionID: income.id, mode: .reverse, reason: "记错了")
        let after = GoalEngine.progress(
            goal: goal, transactions: try await store.fetchTransactions(), reference: ref
        )
        XCTAssertEqual(after.savedMinor, 0, "冲销后的收入不能再算目标进度（否则目标假装前进）")
    }

    // MARK: - 轮 14：报销冲抵关系在"编辑退款"后仍可追溯

    func testReimbursementLinkSurvivesAmendingTheRefund() async throws {
        let (store, account) = try await makeStore()
        let pending = try await expense(store, account: account, minor: 50_000, category: nil)
        try await store.setReimbursement(transactionID: pending.id, status: .pending)
        let refund = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: .refund,
            amount: Money(unchecked: 50_000, currency: .cny),
            accountID: account, occurredAt: ref, source: .manual
        ))
        let linked = try await store.linkReimbursement(
            refundTransactionID: refund.id, amountMinor: 50_000, currency: .cny,
            subjectKeywords: [], reason: "报销到账"
        )
        XCTAssertEqual(linked, pending.id, "前置：退款已冲抵那笔垫款")

        // 用户改退款的备注（金额不变）→ 关系链应指向**新**退款记录，而不是已作废的旧行
        let amended = try await store.amend(
            transactionID: refund.id,
            to: TransactionAmendment(
                type: .refund, amountMinor: 50_000, currency: .cny,
                accountID: account, occurredAt: ref, note: "改备注"
            ),
            reason: "测试"
        )
        // 审计语义：旧记录上的报销关系是**历史事实**（那笔退款确实冲抵过），必须保留；
        // 新记录通过 reversal 关系指回旧记录——链条跨编辑仍可追溯。
        let oldRelations = try await store.fetchRelations(for: refund.id)
        XCTAssertTrue(oldRelations.contains { $0.type == .reimbursementLink },
                      "已冲销记录上的历史关系不能丢（否则审计链断）")
        let newRelations = try await store.fetchRelations(for: amended.id)
        XCTAssertTrue(newRelations.contains { $0.type == .reversal },
                      "新记录要有 reversal 关系指回旧记录，才能把编辑前后串起来")
        // 垫款的报销状态不受影响（它冲的是"同一笔钱"，金额没变）
        let pendingAfter = try await store.fetchTransaction(pending.id)
        XCTAssertEqual(pendingAfter?.reimbursement, .received, "冲抵结果不变")
    }
}
