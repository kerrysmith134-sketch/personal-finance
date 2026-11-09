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

    /// 轮 7：**编辑不能把分类拆分弄丢**。小票账的"这笔钱分属哪些分类"
    /// （零食 60 / 日用 40）是用户看得见的明细；只改备注/日期时它依然成立。
    /// 旧实现 amend 只 `DELETE` 原拆分、不重建 → 编辑后分类报表退回单一分类，
    /// 且**任何界面都不提示**（静默丢明细）。
    func testAmendKeepsCategorySplitsWhenAmountAndCategoryUnchanged() async throws {
        let (store, account, coffee) = try await makeStore()
        let shopping = try await store.createCategory(name: "测试类目B", kind: .expense)
        let original = try await record(
            store, account: account, category: coffee,
            rawInput: "超市小票", receiptPath: nil
        )
        try await store.saveCategorySplits(transactionID: original.id, splits: [
            CategorySplit(categoryID: coffee, amountMinor: 2_000, itemNames: ["咖啡豆"]),
            CategorySplit(categoryID: shopping.id, amountMinor: 1_500, itemNames: ["纸巾"]),
        ])
        let before = try await store.fetchCategorySplits(transactionID: original.id)
        XCTAssertEqual(before.count, 2, "前置：拆分已写入")

        // 只改备注（金额与分类都没动）
        let amended = try await store.amend(
            transactionID: original.id,
            to: TransactionAmendment(
                type: .expense, amountMinor: 3_500, currency: .cny,
                accountID: account, categoryID: coffee, occurredAt: ref, note: "改了备注"
            ),
            reason: "测试"
        )
        XCTAssertEqual(amended.amount.minorUnits, 3_500)
        let after = try await store.fetchCategorySplits(transactionID: amended.id)
        XCTAssertEqual(after.count, 2,
                       "金额与分类都没变时，拆分必须跟到新记录上（否则报表静默退回单一分类）")
        XCTAssertEqual(Set(after.map(\.amountMinor)), [2_000, 1_500])
    }

    /// 轮 8（负向）：**金额变了就不能继承拆分**——拆分合计必须等于交易金额（硬规则），
    /// 否则分类报表与账本总额成了两套对不上的数字。拆掉是正确行为；
    /// 但要确认"旧的也清掉、新的不带"（不留孤儿行）。
    func testAmendWithChangedAmountDropsSplitsCleanly() async throws {
        let (store, account, coffee) = try await makeStore()
        let shopping = try await store.createCategory(name: "测试类目C", kind: .expense)
        let original = try await record(
            store, account: account, category: coffee,
            rawInput: nil, receiptPath: nil
        )
        try await store.saveCategorySplits(transactionID: original.id, splits: [
            CategorySplit(categoryID: coffee, amountMinor: 2_000),
            CategorySplit(categoryID: shopping.id, amountMinor: 1_500),
        ])

        let amended = try await store.amend(
            transactionID: original.id,
            to: amendment(account, category: coffee, note: "改金额"),
            reason: "测试"
        )
        XCTAssertEqual(amended.amount.minorUnits, 4_200)
        let after = try await store.fetchCategorySplits(transactionID: amended.id)
        XCTAssertTrue(after.isEmpty, "金额变了，拆分不再平衡 → 不能继承（宁可退回单一分类）")
        let orphan = try await store.fetchCategorySplits(transactionID: original.id)
        XCTAssertTrue(orphan.isEmpty, "旧记录（已冲销）上的拆分必须清掉，否则报表重复计入")
    }

    /// 轮 9：**转账的编辑**。转账是双边效应（转出账户减、转入账户加）；
    /// 编辑后两边必须按新金额重放，且原转账完全作废。
    func testAmendTransferRebalancesBothAccounts() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let from = try await store.createAccount(name: "工资卡", type: .bank, currency: .cny)
        let to = try await store.createAccount(name: "零钱", type: .cash, currency: .cny)
        let original = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: .transfer,
            amount: Money(unchecked: 10_000, currency: .cny),
            accountID: from.id, destinationAccountID: to.id, occurredAt: ref, source: .manual
        ))
        let amended = try await store.amend(
            transactionID: original.id,
            to: TransactionAmendment(
                type: .transfer, amountMinor: 30_000, currency: .cny,
                accountID: from.id, destinationAccountID: to.id, occurredAt: ref
            ),
            reason: "测试"
        )
        XCTAssertEqual(amended.amount.minorUnits, 30_000)
        let state = try FinancialStateEngine.replay(
            accounts: try await store.fetchAccounts(),
            events: try await store.fetchEvents(),
            ledgerVersion: try await store.currentLedgerVersion()
        )
        XCTAssertEqual(state.balance(of: from.id)?.minorUnits, -30_000, "转出账户只按新金额扣")
        XCTAssertEqual(state.balance(of: to.id)?.minorUnits, 30_000, "转入账户只按新金额加")
    }

    /// 轮 10：**冲销转账**——两边效应都要作废，余额归零。
    func testReverseTransferVoidsBothSides() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let from = try await store.createAccount(name: "工资卡", type: .bank, currency: .cny)
        let to = try await store.createAccount(name: "零钱", type: .cash, currency: .cny)
        let transfer = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: .transfer,
            amount: Money(unchecked: 25_000, currency: .cny),
            accountID: from.id, destinationAccountID: to.id, occurredAt: ref, source: .manual
        ))
        _ = try await store.correct(transactionID: transfer.id, mode: .reverse, reason: "记错了")
        let state = try FinancialStateEngine.replay(
            accounts: try await store.fetchAccounts(),
            events: try await store.fetchEvents(),
            ledgerVersion: try await store.currentLedgerVersion()
        )
        XCTAssertEqual(state.balance(of: from.id)?.minorUnits ?? 0, 0, "转出侧效应应作废")
        XCTAssertEqual(state.balance(of: to.id)?.minorUnits ?? 0, 0, "转入侧效应应作废")
    }
}
