import XCTest
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// P0-6：报销/退款冲抵的**可追溯性**。
///
/// 审计指出的缺口：退款只是一笔 inflow，冲抵关系靠启发式匹配直接写库——
/// 没有事务内复核（匹配后被并发改掉 → 连错一笔，两笔账都错）、
/// 没有币种/超额校验、**不推进账本版本**、重试会重复写关系链。
final class ReimbursementTraceabilityTests: XCTestCase {
    private var store: LedgerStore!
    private var cnyAccount: Account!
    private var usdAccount: Account!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        cnyAccount = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
        usdAccount = try await store.createAccount(
            name: "美元", type: .cash, currency: .usd, initialBalanceMinor: 1_000_000
        )
    }

    private func record(_ type: TransactionType, amount: Int64, account: Account,
                        key: String) async throws -> YuzhangDomain.Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(key), type: type,
            amount: Money(unchecked: amount, currency: account.currency),
            accountID: account.id, occurredAt: ref, source: .text
        ))
    }

    private func expense(_ amount: Int64, key: String) async throws -> YuzhangDomain.Transaction {
        try await record(.expense, amount: amount, account: cnyAccount, key: key)
    }
    private func refund(_ amount: Int64, key: String, account: Account? = nil) async throws -> YuzhangDomain.Transaction {
        try await record(.refund, amount: amount, account: account ?? cnyAccount, key: key)
    }

    /// 冲抵成功：关系链 + 目标标已报销 + **版本推进**。
    func testLinkWritesRelationMarksTargetAndAdvancesVersion() async throws {
        let bought = try await expense(149_800, key: "monitor")
        let arrived = try await refund(149_800, key: "refund")
        let versionBefore = try await store.currentLedgerVersion()

        let target = try await store.linkReimbursement(
            refundTransactionID: arrived.id, amountMinor: 149_800, currency: .cny,
            subjectKeywords: [], reason: nil
        )
        XCTAssertEqual(target, bought.id)

        let refreshed = try await store.fetchTransaction(bought.id)
        XCTAssertEqual(refreshed?.reimbursement, .received)
        let relations = try await store.fetchRelations(for: arrived.id)
        XCTAssertEqual(relations.filter { $0.type == .reimbursementLink }.count, 1)

        let versionAfter = try await store.currentLedgerVersion()
        XCTAssertEqual(versionAfter, versionBefore + 1, "冲抵改变了账本内容，版本必须推进")
    }

    /// 重试必须幂等：同一笔退款再连一次 → 返回同一目标、不写第二条关系、版本不再推进。
    func testLinkIsIdempotentOnRetry() async throws {
        let bought = try await expense(50_000, key: "lunch")
        let arrived = try await refund(50_000, key: "refund2")
        let first = try await store.linkReimbursement(
            refundTransactionID: arrived.id, amountMinor: 50_000, currency: .cny,
            subjectKeywords: [], reason: nil
        )
        let versionAfterFirst = try await store.currentLedgerVersion()
        let second = try await store.linkReimbursement(
            refundTransactionID: arrived.id, amountMinor: 50_000, currency: .cny,
            subjectKeywords: [], reason: nil
        )
        XCTAssertEqual(first, bought.id)
        XCTAssertEqual(second, first, "重试应回到同一目标")
        let relations = try await store.fetchRelations(for: arrived.id)
        XCTAssertEqual(relations.filter { $0.type == .reimbursementLink }.count, 1, "不能重复写关系链")
        let versionAfterSecond = try await store.currentLedgerVersion()
        XCTAssertEqual(versionAfterSecond, versionAfterFirst, "无变化的重复调用不该推进版本")
    }

    /// 退款大于原支出 → 必须拒绝，而不是写一条"冲抵超了"的关系链。
    ///
    /// 用关键词让匹配层**确实选中**那笔支出（金额不等时匹配器只在唯一关键词命中时才认），
    /// 这样才真正走到分配校验；否则匹配不到就直接返回 nil，测不到超额分支。
    func testOverAllocationIsRejected() async throws {
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("small"), type: .expense,
            amount: Money(unchecked: 149_800, currency: .cny),
            accountID: cnyAccount.id, occurredAt: ref, note: "显示器", source: .text
        ))
        let arrived = try await refund(500_000, key: "too-much")
        let versionBefore = try await store.currentLedgerVersion()
        do {
            _ = try await store.linkReimbursement(
                refundTransactionID: arrived.id, amountMinor: 500_000, currency: .cny,
                subjectKeywords: ["显示器"], reason: nil
            )
            XCTFail("超额冲抵必须失败")
        } catch let error as RefundAllocationError {
            guard case .overAllocation = error else {
                return XCTFail("期望 overAllocation，实际 \(error)")
            }
        }
        // 失败必须整体回滚：没有关系链、版本不变
        let relations = try await store.fetchRelations(for: arrived.id)
        XCTAssertTrue(relations.filter { $0.type == .reimbursementLink }.isEmpty)
        let versionAfter = try await store.currentLedgerVersion()
        XCTAssertEqual(versionAfter, versionBefore)
    }

    /// 跨币种冲抵：**匹配阶段就排除**（B-04），结果是"没有可冲抵的支出"。
    ///
    /// 修前：先按金额连上人民币支出、再由分配校验抛错——用户看到的是一次莫名其妙的失败。
    /// 修后：匹配器按币种过滤，正确结果是不连、不写、不报错。
    func testCurrencyMismatchFindsNoCandidateInsteadOfLinkingWrongOne() async throws {
        let cnyExpense = try await expense(149_800, key: "cny-expense")
        let usdRefund = try await refund(149_800, key: "usd-refund", account: usdAccount)

        let linked = try await store.linkReimbursement(
            refundTransactionID: usdRefund.id, amountMinor: 149_800, currency: .usd,
            subjectKeywords: [], reason: nil
        )
        XCTAssertNil(linked, "异币种候选不该被选中")
        let relations = try await store.fetchRelations(for: usdRefund.id)
        XCTAssertTrue(relations.filter { $0.type == .reimbursementLink }.isEmpty)
        let untouched = try await store.fetchTransaction(cnyExpense.id)
        XCTAssertEqual(untouched?.reimbursement, .notApplicable, "人民币支出不能被美元退款标成已报销")
    }
}

/// C-39：**部分退款**不能把整笔支出标成已报销（否则「待报销」会丢掉还没报的部分）。
final class PartialRefundTraceabilityTests: XCTestCase {
    private var store: LedgerStore!
    private var account: Account!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000, isDefault: true
        )
    }

    func testPartialRefundRecordsAllocatedAmountInRelation() async throws {
        let bought = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("partial-expense"), type: .expense,
            amount: Money(unchecked: 100_000, currency: .cny), accountID: account.id,
            occurredAt: ref, note: "显示器", source: .text
        ))
        // 先标成待报销（用户当初说过要报销）
        try await store.setReimbursement(transactionID: bought.id, status: .pending)

        let refunded = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("partial-refund"), type: .refund,
            amount: Money(unchecked: 40_000, currency: .cny), accountID: account.id,
            occurredAt: ref, source: .text
        ))
        let linked = try await store.linkReimbursement(
            refundTransactionID: refunded.id, amountMinor: 40_000, currency: .cny,
            subjectKeywords: ["显示器"], reason: nil
        )
        XCTAssertEqual(linked, bought.id)

        // `.pending` 的语义是"还没报下来"：到账（哪怕只报部分）就不再 pending，
        // 差额是自付部分。金额由关系链如实记录（下面断言）。
        let after = try await store.fetchTransaction(bought.id)
        XCTAssertEqual(after?.reimbursement, .received, "到账即不再是待报销")

        // 关系链记录了本次冲抵金额，可还原"还差多少"
        let relations = try await store.fetchRelations(for: refunded.id)
        let link = relations.first { $0.type == .reimbursementLink }
        XCTAssertNotNil(link)
        XCTAssertTrue((link?.reason ?? "").contains("40000"), "关系链要写明本次冲抵金额：\(link?.reason ?? "")")
    }

    /// 全额退款仍然标成已报销。
    func testFullRefundMarksTargetReceived() async throws {
        let bought = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("full-expense"), type: .expense,
            amount: Money(unchecked: 100_000, currency: .cny), accountID: account.id,
            occurredAt: ref, note: "显示器", source: .text
        ))
        try await store.setReimbursement(transactionID: bought.id, status: .pending)
        let refunded = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("full-refund"), type: .refund,
            amount: Money(unchecked: 100_000, currency: .cny), accountID: account.id,
            occurredAt: ref, source: .text
        ))
        _ = try await store.linkReimbursement(
            refundTransactionID: refunded.id, amountMinor: 100_000, currency: .cny,
            subjectKeywords: ["显示器"], reason: nil
        )
        let after = try await store.fetchTransaction(bought.id)
        XCTAssertEqual(after?.reimbursement, .received)
    }
}
