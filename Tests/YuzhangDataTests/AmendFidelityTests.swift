import XCTest
import YuzhangFinance
import YuzhangDomain
@testable import YuzhangData

/// 轮 1（TDD 扫荡）：**编辑更正（amend）的旁路数据保真**。
///
/// amend 的语义是「冲销原记录 + 按新值重记一笔」，但用户改的是金额/分类/备注，
/// 不是"这笔账从哪来"。所以原始输入、小票图这类**可追溯字段**必须跟着走——
/// 项目此前修过同一类缺陷（备份恢复静默丢原始输入/小票图），
/// 且 `Transaction.rawInput` 的文档写明是"落库后详情页可追溯"的依据。
final class AmendFidelityTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() async throws -> (LedgerStore, AccountID, CategoryID) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        let coffee = try await store.createCategory(name: "咖啡", kind: .expense)
        return (store, account.id, coffee.id)
    }

    private func record(
        _ store: LedgerStore, account: AccountID, category: CategoryID?,
        rawInput: String?, receiptPath: String?
    ) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString),
            type: .expense,
            amount: Money(unchecked: 3_500, currency: .cny),
            accountID: account, occurredAt: ref,
            categoryID: category, note: "原备注",
            rawInput: rawInput, receiptPath: receiptPath, source: .receipt
        ))
    }

    private func amendment(_ account: AccountID, category: CategoryID, note: String?) -> TransactionAmendment {
        TransactionAmendment(
            type: .expense, amountMinor: 4_200, currency: .cny,
            accountID: account, categoryID: category, occurredAt: ref, note: note
        )
    }

    /// 改金额/备注后，**原始输入**必须还在（否则用户再也说不清"这笔是怎么来的"）。
    func testAmendPreservesRawInput() async throws {
        let (store, account, coffee) = try await makeStore()
        let original = try await record(
            store, account: account, category: coffee,
            rawInput: "午饭 35", receiptPath: nil
        )
        let amended = try await store.amend(
            transactionID: original.id,
            to: amendment(account, category: coffee, note: "改了金额"),
            reason: "测试"
        )
        XCTAssertEqual(amended.rawInput, "午饭 35",
                       "编辑不能丢原始输入（追溯依据）")
    }

    /// 小票图路径同理：改一笔小票账的分类后，详情页不该变成"没有小票"。
    func testAmendPreservesReceiptPath() async throws {
        let (store, account, coffee) = try await makeStore()
        let original = try await record(
            store, account: account, category: coffee,
            rawInput: nil, receiptPath: "receipts/abc.jpg"
        )
        let amended = try await store.amend(
            transactionID: original.id,
            to: amendment(account, category: coffee, note: nil),
            reason: "测试"
        )
        XCTAssertEqual(amended.receiptPath, "receipts/abc.jpg",
                       "编辑不能丢小票图（详情页/追溯）")
    }


    /// 轮 2：**外币交易的编辑**。多币种记账（U1–U5）已上线——
    /// 用户记了一笔"12000 日元"（写入时快照 0.048，效应 576.00 CNY），
    /// 之后想把分类从"餐饮"改成"购物"。编辑必须保住汇率快照与效应金额，
    /// 否则要么"保存失败"，要么把余额按 12000 分 CNY 改掉（差 100 倍）。
    func testAmendCrossCurrencyTransactionKeepsEffectSnapshot() async throws {
        let (store, account, coffee) = try await makeStore()
        _ = coffee
        let shopping = try await store.createCategory(name: "测试类目A", kind: .expense)
        let rate = Decimal(string: "0.048")!
        let original = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString),
            type: .expense,
            amount: Money(unchecked: 12_000, currency: .jpy),
            effectAmount: Money(unchecked: 57_600, currency: .cny),
            fxRate: rate,
            accountID: account, occurredAt: ref, source: .manual
        ))
        XCTAssertEqual(original.effectAmountMinor, 57_600)

        let amended = try await store.amend(
            transactionID: original.id,
            to: TransactionAmendment(
                type: .expense, amountMinor: 12_000, currency: .jpy,
                accountID: account, categoryID: shopping.id, occurredAt: ref, note: "改分类"
            ),
            reason: "测试"
        )
        XCTAssertEqual(amended.amount.minorUnits, 12_000, "原币金额不能变")
        XCTAssertEqual(amended.amount.currency, .jpy, "原币币种不能变")
        XCTAssertEqual(amended.effectAmountMinor, 57_600,
                       "编辑必须保住写入时的效应金额（否则余额按分×汇率错算）")
    }
}
