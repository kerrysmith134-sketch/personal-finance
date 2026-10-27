import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance
@testable import YuzhangData

/// B-03：**草稿阶段不写正式实体**。
///
/// 修前 `draft()` 直接 `upsertMerchant` / `ensureCategory`：用户只打了一句话、
/// 最后没确认，商户表/分类表里就多了一行再也不会用到的数据。
final class DraftSideEffectTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000, isDefault: true
        )
        pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: FixedClock(ref), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    private func merchantCount() async throws -> Int {
        try await store.fetchMerchantNames().count
    }

    /// 起草阶段不建商户：只挂名字。
    func testDraftingDoesNotCreateMerchant() async throws {
        let before = try await merchantCount()
        let draft = try await pipeline.draft(from: "星巴克 35")
        let after = try await merchantCount()
        XCTAssertEqual(after, before, "草稿阶段不该写商户表")
        XCTAssertEqual(draft.pendingMerchantName, "星巴克")
    }

    /// 丢弃草稿后，商户表仍然干净。
    func testDiscardedDraftLeavesNoMerchant() async throws {
        let before = try await merchantCount()
        _ = try await pipeline.draft(from: "瑞幸 19")
        _ = try await pipeline.draft(from: "麦当劳 42")
        let after = try await merchantCount()
        XCTAssertEqual(after, before, "没确认的两句不该留下任何商户")
    }

    /// 确认时才建商户，并真的写进这笔交易。
    func testConfirmCreatesMerchantAndPersistsID() async throws {
        let draft = try await pipeline.draft(from: "星巴克 35")
        let transaction = try await pipeline.confirm(draft, rawInput: "星巴克 35", source: .text)
        let names = try await store.fetchMerchantNames()
        let created = try XCTUnwrap(names.first { $0.value == "星巴克" }?.key)
        XCTAssertEqual(transaction.merchantID, created, "确认后交易应指向新建的商户")
    }

    /// 最坏情况：草稿阶段既没有商户也没有分类，靠 pending 名称在确认时补齐。
    func testPendingNamesAreMaterializedAtConfirm() async throws {
        var draft = try await pipeline.draft(from: "买咖啡 25")
        draft.resolvedMerchantID = nil
        draft.resolvedCategoryID = nil
        draft.pendingMerchantName = "测试商户X"
        draft.pendingCategoryName = "测试分类Y"

        let transaction = try await pipeline.confirm(draft, rawInput: "买咖啡 25", source: .text)
        let names = try await store.fetchMerchantNames()
        let merchantID = try XCTUnwrap(names.first { $0.value == "测试商户X" }?.key)
        XCTAssertEqual(transaction.merchantID, merchantID)

        let categories = try await store.fetchCategories()
        let category = try XCTUnwrap(categories.first { $0.name == "测试分类Y" })
        XCTAssertEqual(transaction.categoryID, category.id)
    }
}

/// B-03 剩余：转账的占位对方账户也延迟到确认时创建。
final class PendingDestinationAccountTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000, isDefault: true
        )
        pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: FixedClock(ref), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    func testDraftingTransferDoesNotCreatePlaceholderAccount() async throws {
        let before = try await store.fetchAccounts().count
        let draft = try await pipeline.draft(from: "转给妈妈 500")
        let after = try await store.fetchAccounts().count
        XCTAssertEqual(after, before, "草稿阶段不该创建占位账户")
        XCTAssertEqual(draft.pendingDestinationAccountName, "外部·妈妈")
    }

    func testConfirmCreatesPlaceholderAndPersistsDestination() async throws {
        let draft = try await pipeline.draft(from: "转给妈妈 500")
        let transaction = try await pipeline.confirm(draft, rawInput: "转给妈妈 500", source: .text)
        let accounts = try await store.fetchAccounts()
        let placeholder = try XCTUnwrap(accounts.first { $0.name == "外部·妈妈" })
        XCTAssertEqual(transaction.destinationAccountID, placeholder.id, "确认后才建对方账户并写进交易")
    }

    /// 丢弃草稿 → 账户表零残留。
    func testDiscardedTransferDraftLeavesNoAccount() async throws {
        let before = try await store.fetchAccounts().count
        _ = try await pipeline.draft(from: "转给小王 200")
        _ = try await pipeline.draft(from: "转给小李 300")
        let after = try await store.fetchAccounts().count
        XCTAssertEqual(after, before)
    }
}

/// B-09 / C-41：账本有被隔离的坏数据时，余额校准必须拒绝（残差会把错账写进账本）。
final class CalibrationIntegrityGateTests: XCTestCase {
    func testCalibrationRefusesWhenLedgerIsIncomplete() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000, isDefault: true
        )
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            calibrationOperations: store,
            ledgerIntegrity: store,
            clock: FixedClock(Date()), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        // 记一笔，然后把事件类型改坏 → 读取时被隔离，账本变为 degraded
        let tx = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("integrity-1"), type: .expense,
            amount: Money(unchecked: 3_500, currency: .cny), accountID: account.id,
            occurredAt: Date(), source: .manual
        ))
        try await store.executeForTesting(
            "UPDATE economic_events SET event_type = 'mystery' WHERE transaction_id = ?",
            [.text(tx.id.rawValue.uuidString)]
        )
        _ = try await store.fetchEvents()   // 触发隔离计数

        do {
            _ = try await pipeline.calibrateBalance(accountID: account.id, expectedMinor: 50_000)
            XCTFail("账本不完整时对账必须拒绝")
        } catch let error as RecordPipelineError {
            guard case .ledgerIncomplete = error else {
                return XCTFail("期望 ledgerIncomplete，实际 \(error)")
            }
        }
    }
}
