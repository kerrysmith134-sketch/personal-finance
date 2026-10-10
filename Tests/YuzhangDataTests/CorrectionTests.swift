import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// 更正：Delete ≠ Reverse（规格 Phase 1 缺口）。
/// 关键不变量：不物理删除、不重写历史；派生状态排除被更正的记录；
/// 重复更正明确拒绝；冲销留下关系链与审计。
final class CorrectionTests: XCTestCase {
    private var store: LedgerStore!
    private var account: Account!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        account = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000)
    }

    private func record(_ type: TransactionType, _ yuan: Int64, note: String = "") async throws -> YuzhangDomain.Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("corr-\(UUID().uuidString)"),
            type: type,
            amount: Money(unchecked: yuan * 100, currency: .cny),
            accountID: account.id,
            occurredAt: ref,
            note: note.isEmpty ? nil : note,
            source: .manual
        ))
    }

    private func balance() async throws -> Int64 {
        let accounts = try await store.fetchAccounts()
        let events = try await store.fetchEvents()
        let state = try FinancialStateEngine.replay(
            accounts: accounts, events: events, ledgerVersion: try await store.currentLedgerVersion()
        )
        return state.balance(of: account.id)?.minorUnits ?? 0
    }

    // MARK: Delete（误记）

    func testDeleteExcludesFromDerivedStateButKeepsHistory() async throws {
        let expense = try await record(.expense, 200)
        let balanceAfter1 = try await balance()
        XCTAssertEqual(balanceAfter1, 980_000, "期初 1,000 元(1,000,000 分) − 200 元(20,000 分) = 980,000 分")

        let outcome = try await store.correct(transactionID: expense.id, mode: .delete, reason: "重复记了", clock: FixedClock(ref))
        XCTAssertEqual(outcome.mode, .delete)
        XCTAssertNil(outcome.relation, "删除代表「从未发生」，不留业务关系")

        let balanceAfter2 = try await balance()
        XCTAssertEqual(balanceAfter2, 1_000_000, "删除后派生状态回到 1,000")
        let all = try await store.fetchTransactions()
        XCTAssertEqual(all.count, 1, "记录行保留（不物理删除，审计可回溯）")
        XCTAssertEqual(all.first?.financialStatus, .deleted)
        let events = try await store.fetchEvents()
        XCTAssertTrue(events.allSatisfy { $0.isVoided }, "经济事件被作废但行仍在")
    }

    func testDeleteExcludesFromAnalytics() async throws {
        let expense = try await record(.expense, 300)
        _ = try await record(.expense, 100)
        let period = DateInterval(start: ref.addingTimeInterval(-30 * 86_400), end: ref.addingTimeInterval(30 * 86_400))
        let before = CashflowEngine.cashflow(transactions: try await store.fetchTransactions(), period: period, currency: .cny)
        XCTAssertEqual(before.expenseMinor, 40_000, "400 元支出")

        _ = try await store.correct(transactionID: expense.id, mode: .delete, reason: nil, clock: FixedClock(ref))
        let after = CashflowEngine.cashflow(transactions: try await store.fetchTransactions(), period: period, currency: .cny)
        XCTAssertEqual(after.expenseMinor, 10_000, "删除的 300 不再计入统计")
    }

    // MARK: Reverse（记错了）

    func testReverseKeepsRelationChainAndVoidsEvents() async throws {
        let expense = try await record(.expense, 500, note: "写错金额")
        let outcome = try await store.correct(transactionID: expense.id, mode: .reverse, reason: "金额应为 50", clock: FixedClock(ref))

        XCTAssertEqual(outcome.mode, .reverse)
        XCTAssertNotNil(outcome.relation, "冲销必须留下关系链")
        XCTAssertEqual(outcome.relation?.reason, "金额应为 50")
        XCTAssertEqual(outcome.relation?.type, .reversal)

        let balanceAfter3 = try await balance()
        XCTAssertEqual(balanceAfter3, 1_000_000, "冲销后派生状态排除该笔")

        let relations = try await store.fetchRelations(for: expense.id)
        XCTAssertEqual(relations.count, 1)
        XCTAssertEqual(relations.first?.fromTransactionID, expense.id)

        let all = try await store.fetchTransactions()
        XCTAssertEqual(all.first?.financialStatus, .reversed)
    }

    /// 更正不重写历史：事件行与审计事件都在。
    func testCorrectionLeavesAuditTrail() async throws {
        let expense = try await record(.expense, 100)
        _ = try await store.correct(transactionID: expense.id, mode: .reverse, reason: "科目记错", clock: FixedClock(ref))
        let rows = try await store.debugAuditRows()
        XCTAssertTrue(rows.contains { $0.contains("transaction_reversed") }, "审计记录了更正动作：\(rows)")
        XCTAssertTrue(rows.contains { $0.contains("科目记错") }, "审计记录了原因")
    }

    /// 重复更正明确拒绝（而不是静默成功）——终态不可再改。
    func testSecondCorrectionIsRejected() async throws {
        let expense = try await record(.expense, 100)
        _ = try await store.correct(transactionID: expense.id, mode: .delete, reason: nil, clock: FixedClock(ref))
        do {
            _ = try await store.correct(transactionID: expense.id, mode: .reverse, reason: nil, clock: FixedClock(ref))
            XCTFail("已删除的记录不应允许再次冲销")
        } catch let error as LedgerError {
            guard case .correctionNotAllowed(let status) = error else {
                return XCTFail("应为 correctionNotAllowed，实际 \(error)")
            }
            XCTAssertEqual(status, "deleted")
        }
    }

    func testCorrectingUnknownTransactionThrows() async throws {
        do {
            _ = try await store.correct(transactionID: TransactionID(), mode: .delete, reason: nil, clock: FixedClock(ref))
            XCTFail("不存在的记录应抛错")
        } catch let error as LedgerError {
            guard case .unknownTransaction = error else { return XCTFail("应为 unknownTransaction") }
        }
    }

    /// 更正会推进 LedgerVersion（派生状态变了，依赖它的缓存必须失效）。
    func testCorrectionBumpsLedgerVersion() async throws {
        _ = try await record(.expense, 100)
        let before = try await store.currentLedgerVersion()
        let expense = try await record(.expense, 50)
        let outcome = try await store.correct(transactionID: expense.id, mode: .delete, reason: nil, clock: FixedClock(ref))
        XCTAssertGreaterThan(outcome.newLedgerVersion, before)
    }

    /// 更正后再记一笔正确的：账本回到正确状态（这是真实工作流）。
    func testCorrectThenRecordProperTransaction() async throws {
        let wrong = try await record(.expense, 500, note: "记错成 500")
        _ = try await store.correct(transactionID: wrong.id, mode: .reverse, reason: "实际 50", clock: FixedClock(ref))
        _ = try await record(.expense, 50)
        let balanceAfter4 = try await balance()
        XCTAssertEqual(balanceAfter4, 995_000, "1,000 − 50（被冲销的 500 不计入）= 995 元 = 99,500 分")
    }
}

// MARK: 审计收尾（进程被杀留下的孤儿 running 记录）

extension CorrectionTests {
    func testStaleRunningAIRunsAreAbandoned() async throws {
        // 模拟：上次进程被杀，留下一条 10 分钟前的 running
        let staleStart = Date().addingTimeInterval(-600)
        try await store.recordAIRun(AIRun(
            agent: "TransactionAgent", model: "g/m", promptVersion: "p", schemaVersion: "s",
            inputHash: "h", status: .running, startedAt: staleStart
        ))
        // 以及一条刚启动的（不应被误伤）
        try await store.recordAIRun(AIRun(
            agent: "TransactionAgent", model: "g/m", promptVersion: "p", schemaVersion: "s",
            inputHash: "h2", status: .running, startedAt: Date()
        ))
        let abandoned = try await store.abandonStaleAIRuns(olderThan: 120)
        XCTAssertEqual(abandoned, 1, "只收尾过期的，不误伤正在跑的")
        let runs = try await store.fetchRecentAIRuns(limit: 10)
        XCTAssertEqual(runs.filter { $0.status == .failed }.count, 1)
        XCTAssertEqual(runs.filter { $0.status == .running }.count, 1)
        XCTAssertTrue(runs.first { $0.status == .failed }?.error?.contains("进程中断") == true)
    }
}

// MARK: 编辑已录入交易（原子：冲销 + 按新值重记）

extension CorrectionTests {
    private func amend(_ tx: YuzhangDomain.Transaction, to amendment: TransactionAmendment) async throws -> YuzhangDomain.Transaction {
        try await store.amend(transactionID: tx.id, to: amendment, reason: "改金额", clock: FixedClock(ref))
    }

    func testAmendChangesAmountAndKeepsHistory() async throws {
        let expense = try await record(.expense, 500, note: "记错了")
        let replacement = try await amend(expense, to: TransactionAmendment(
            type: .expense, amountMinor: 5_000, currency: .cny,   // ¥50
            accountID: account.id, occurredAt: ref, note: "改正为 50"
        ))

        // 净效果 = 新值
        let balanceNow = try await balance()
        XCTAssertEqual(balanceNow, 995_000, "1,000 − 50")
        // 原记录保留为冲销，且事件作废
        let all = try await store.fetchTransactions()
        XCTAssertEqual(all.count, 2, "原记录 + 新记录都在（历史不重写）")
        XCTAssertEqual(all.first { $0.id == expense.id }?.financialStatus, .reversed)
        let events = try await store.fetchEvents()
        XCTAssertTrue(events.filter { $0.transactionID == expense.id }.allSatisfy { $0.isVoided })
        // 关系链可追溯"改成了哪一笔"
        let relation = try await store.replacement(for: expense.id)
        XCTAssertEqual(relation, replacement.id)
        XCTAssertEqual(all.first { $0.id == replacement.id }?.amount.minorUnits, 5_000)
    }

    /// 方向也能改（支出 ↔ 收入）——这是"金额/方向不可修改"旧设计的最大痛点。
    func testAmendCanFlipDirection() async throws {
        let expense = try await record(.expense, 300)
        _ = try await amend(expense, to: TransactionAmendment(
            type: .income, amountMinor: 30_000, currency: .cny,
            accountID: account.id, occurredAt: ref
        ))
        let balanceNow = try await balance()
        XCTAssertEqual(balanceNow, 1_030_000, "1,000 + 300（支出改成收入）")
    }

    func testAmendChangesCategoryAndAccount() async throws {
        let other = try await store.createAccount(name: "招行", type: .bank, currency: .cny, initialBalanceMinor: 0)
        let category = try await store.ensureCategory(named: "餐饮")
        let expense = try await record(.expense, 100)
        let replacement = try await amend(expense, to: TransactionAmendment(
            type: .expense, amountMinor: 10_000, currency: .cny, accountID: other.id,
            categoryID: category.id, occurredAt: ref
        ))
        XCTAssertEqual(replacement.accountID, other.id)
        XCTAssertEqual(replacement.categoryID, category.id)
        // 现金账户不再受影响；招行扣 100
        let accounts = try await store.fetchAccounts()
        let events = try await store.fetchEvents()
        let state = try FinancialStateEngine.replay(accounts: accounts, events: events, ledgerVersion: try await store.currentLedgerVersion())
        XCTAssertEqual(state.balance(of: account.id)?.minorUnits, 1_000_000, "原账户恢复")
        XCTAssertEqual(state.balance(of: other.id)?.minorUnits, -10_000, "新账户承担支出")
    }

    func testAmendRejectsNonPositiveAmount() async throws {
        let expense = try await record(.expense, 100)
        do {
            _ = try await amend(expense, to: TransactionAmendment(
                type: .expense, amountMinor: 0, currency: .cny, accountID: account.id, occurredAt: ref
            ))
            XCTFail("金额必须为正")
        } catch let error as LedgerError {
            guard case .invalidAmount = error else { return XCTFail("应为 invalidAmount") }
        }
    }

    func testCannotAmendAlreadyCorrectedTransaction() async throws {
        let expense = try await record(.expense, 100)
        _ = try await store.correct(transactionID: expense.id, mode: .delete, reason: nil, clock: FixedClock(ref))
        do {
            _ = try await amend(expense, to: TransactionAmendment(
                type: .expense, amountMinor: 200, currency: .cny, accountID: account.id, occurredAt: ref
            ))
            XCTFail("已更正的记录不应再编辑")
        } catch let error as LedgerError {
            guard case .correctionNotAllowed = error else { return XCTFail("应为 correctionNotAllowed，实际 \(error)") }
        }
    }

    func testAmendmentDiffDetection() async throws {
        let expense = try await record(.expense, 100, note: "x")
        XCTAssertFalse(TransactionAmendment(
            type: .expense, amountMinor: 10_000, currency: .cny, accountID: account.id,
            occurredAt: expense.occurredAt, note: "x"
        ).differs(from: expense), "无变化时不应触发保存")
        XCTAssertTrue(TransactionAmendment(
            type: .expense, amountMinor: 20_000, currency: .cny, accountID: account.id,
            occurredAt: expense.occurredAt, note: "x"
        ).differs(from: expense), "金额变化应被识别")
    }

    /// 统计口径跟着新值走（编辑后旧值不再计入）。
    func testAmendmentReflectedInAnalytics() async throws {
        let expense = try await record(.expense, 500)   // ¥500
        _ = try await amend(expense, to: TransactionAmendment(
            type: .expense, amountMinor: 5_000, currency: .cny, accountID: account.id, occurredAt: ref
        ))
        let period = DateInterval(start: ref.addingTimeInterval(-86_400), end: ref.addingTimeInterval(86_400))
        let flow = CashflowEngine.cashflow(transactions: try await store.fetchTransactions(), period: period, currency: .cny)
        XCTAssertEqual(flow.expenseMinor, 5_000, "统计只认新值 ¥50")
    }
}
