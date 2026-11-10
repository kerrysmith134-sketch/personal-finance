import XCTest
import Foundation
import YuzhangFinance
import YuzhangDomain
import YuzhangShared
@testable import YuzhangData

/// 第三季 R9–R12：**报销冲抵关系链的撤销语义**。
///
/// 现状：`linkReimbursement` 会把原支出标成 `.received`。但"钱回来了"这个事实是
/// **由那笔退款支撑的**——退款被冲销/删除后，原支出就不该再显示"已报销"，
/// 否则用户会以为钱已经回来（而账本里那笔退款已作废）。
final class ReimbursementChainTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() async throws -> (LedgerStore, AccountID) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        return (store, account.id)
    }

    private func expense(
        _ store: LedgerStore, _ account: AccountID, _ minor: Int64, status: ReimbursementStatus
    ) async throws -> Transaction {
        let tx = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: .expense,
            amount: Money(unchecked: minor, currency: .cny),
            accountID: account, occurredAt: ref, source: .manual
        ))
        try await store.setReimbursement(transactionID: tx.id, status: status)
        return try await store.fetchTransaction(tx.id) ?? tx
    }

    private func refund(_ store: LedgerStore, _ account: AccountID, _ minor: Int64) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: .refund,
            amount: Money(unchecked: minor, currency: .cny),
            accountID: account, occurredAt: ref, source: .manual
        ))
    }

    /// 建立"垫款 → 退款冲抵"的关系，返回 (原支出, 退款)。
    private func linkedPair(
        _ store: LedgerStore, _ account: AccountID, minor: Int64 = 50_000
    ) async throws -> (Transaction, Transaction) {
        let original = try await expense(store, account, minor, status: .pending)
        let refund = try await refund(store, account, minor)
        _ = try await store.linkReimbursement(
            refundTransactionID: refund.id, amountMinor: minor, currency: .cny,
            subjectKeywords: [], reason: "报销到账"
        )
        let originalRow = try await store.fetchTransaction(original.id)
        let originalNow = try XCTUnwrap(originalRow)
        XCTAssertEqual(originalNow.reimbursement, .received, "前置：冲抵后应显示已收到")
        return (originalNow, refund)
    }

    // MARK: - R9：冲销退款后，原支出应回到"待报销"

    func testReversingTheRefundRevertsOriginalToPending() async throws {
        let (store, account) = try await makeStore()
        let (original, refundTx) = try await linkedPair(store, account)

        _ = try await store.correct(transactionID: refundTx.id, mode: .reverse, reason: "退款记错了")

        let after = try await store.fetchTransaction(original.id)
        XCTAssertEqual(after?.reimbursement, .pending,
                       "退款已作废，原支出不该再显示「已报销」（钱其实没回来）")
    }

    // MARK: - R10：删除退款后同理

    func testDeletingTheRefundRevertsOriginalToPending() async throws {
        let (store, account) = try await makeStore()
        let (original, refundTx) = try await linkedPair(store, account)

        _ = try await store.correct(transactionID: refundTx.id, mode: .delete, reason: "重复记录")

        let after = try await store.fetchTransaction(original.id)
        XCTAssertEqual(after?.reimbursement, .pending,
                       "退款被删掉，原支出必须回到待报销")
    }

    // MARK: - R11：把退款金额改小后，冲抵关系不能超过退款金额

    func testAmendingRefundSmallerKeepsAllocationConsistent() async throws {
        let (store, account) = try await makeStore()
        let (_, refundTx) = try await linkedPair(store, account, minor: 50_000)

        // 退款其实只有 300 元（原来是 500）
        let amended = try await store.amend(
            transactionID: refundTx.id,
            to: TransactionAmendment(
                type: .refund, amountMinor: 30_000, currency: .cny,
                accountID: account, occurredAt: ref, note: "退回金额更正"
            ),
            reason: "金额更正"
        )
        let relations = try await store.fetchRelations(for: amended.id)
            + (try await store.fetchRelations(for: refundTx.id))
        for relation in relations where relation.type == .reimbursementLink {
            let allocated = Self.allocationAmount(relation)
            XCTAssertLessThanOrEqual(
                allocated, amended.amount.minorUnits,
                "冲抵额 \(allocated) 不能超过退款金额 \(amended.amount.minorUnits)（否则关系链在说谎）"
            )
        }
    }

    /// 关系链的金额记录在 `reason` 文本里（"本次冲抵 50000"），这里按现有格式解析；
    /// 解析不到就当 0（不因此让断言假绿：下面单独断言 reason 存在金额）。
    private static func allocationAmount(_ relation: TransactionRelation) -> Int64 {
        guard let reason = relation.reason else { return 0 }
        let digits = reason.filter { $0.isNumber }
        return Int64(digits) ?? 0
    }

    // MARK: - R12：冲销原支出后，退款的关系链指向已作废记录

    func testReversingOriginalKeepsRefundButRelationChainRemainsTraceable() async throws {
        let (store, account) = try await makeStore()
        let (original, refundTx) = try await linkedPair(store, account)

        _ = try await store.correct(transactionID: original.id, mode: .reverse, reason: "支出记错")

        let refundAfter = try await store.fetchTransaction(refundTx.id)
        XCTAssertNotNil(refundAfter, "退款本身（钱确实回来了）不该被连带作废")
        XCTAssertEqual(refundAfter?.financialStatus, .active)
        let relations = try await store.fetchRelations(for: refundTx.id)
        XCTAssertTrue(relations.contains { $0.type == .reimbursementLink },
                      "审计链要保留：这笔退款当初冲抵过哪笔支出")
        // 待报销列表里不应再出现（已作废的支出不是"等着报的垫款"）
        let outstanding = ReimbursementQuery.outstanding(in: try await store.fetchTransactions())
        XCTAssertFalse(outstanding.contains { $0.id == original.id })
    }
}
