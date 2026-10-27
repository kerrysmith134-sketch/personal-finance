import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
import YuzhangFinance
@testable import YuzhangData

/// B-35：导入批次必须持久化——进程被杀后用户能查到"上次导了多少、失败多少"。
final class ImportBatchRecordTests: XCTestCase {
    private var store: LedgerStore!

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )
    }

    func testBatchLifecycleIsPersisted() async throws {
        var batch = try await store.beginImportBatch(sourceKind: "alipay", startedAt: Date())
        let running = try await store.fetchImportBatches(limit: 5)
        XCTAssertEqual(running.first?.status, .running, "开始导入先落 running，进程被杀才能被收尾")

        batch.finishedAt = Date()
        batch.totalRows = 10
        batch.imported = 7
        batch.duplicatesSkipped = 2
        batch.failedCount = 1
        batch.status = .completed
        try await store.finishImportBatch(batch)

        let rows = try await store.fetchImportBatches(limit: 5)
        let saved = try XCTUnwrap(rows.first)
        XCTAssertEqual(saved.status, .completed)
        XCTAssertEqual(saved.imported, 7)
        XCTAssertEqual(saved.duplicatesSkipped, 2)
        XCTAssertEqual(saved.failedCount, 1)
        XCTAssertEqual(saved.totalRows, 10)
        XCTAssertNotNil(saved.finishedAt)
    }

    /// 进程被杀留下的 running 批次：启动时诚实收尾为 failed，而不是永远"导入中"。
    func testStaleRunningBatchIsAbandoned() async throws {
        let old = Date().addingTimeInterval(-3_600)
        _ = try await store.beginImportBatch(sourceKind: "wechat", startedAt: old)

        let abandoned = try await store.abandonStaleImportBatches(olderThan: 300)
        XCTAssertEqual(abandoned, 1)
        let rows = try await store.fetchImportBatches(limit: 5)
        XCTAssertEqual(rows.first?.status, .failed)
        XCTAssertNotNil(rows.first?.finishedAt)
    }
}

/// B-30：校准操作留痕——目标余额 / 校准前余额 / 实际差额 / 交易 / 版本都可查。
final class CalibrationOperationRecordTests: XCTestCase {
    func testCalibrationIsRecordedWithBeforeAndAfter() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(
            name: "支付宝", type: .eWallet, currency: .cny, initialBalanceMinor: 100_000
        )
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            calibrationOperations: store,
            clock: FixedClock(Date(timeIntervalSince1970: 1_760_000_000)),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let versionBefore = try await store.currentLedgerVersion()

        let outcome = try await pipeline.calibrateBalance(accountID: account.id, expectedMinor: 88_000)
        guard case .recorded(let delta, _, let transaction) = outcome else {
            return XCTFail("校准应成功：\(outcome)")
        }
        XCTAssertEqual(delta, -12_000)

        let ops = try await store.fetchCalibrationOperations(limit: 5)
        let op = try XCTUnwrap(ops.first)
        XCTAssertEqual(op.accountID, account.id)
        XCTAssertEqual(op.expectedMinor, 88_000, "用户声明的目标余额")
        XCTAssertEqual(op.previousMinor, 100_000, "校准前系统算出的余额")
        XCTAssertEqual(op.deltaMinor, -12_000, "实际写入的差额")
        XCTAssertEqual(op.adjustmentTransactionID, transaction.id)
        XCTAssertEqual(op.ledgerVersion, versionBefore, "本次校准基于的账本版本")
    }

    /// 校准被拒绝（负数）时不产生留痕——只记录成功写入的操作。
    func testRejectedCalibrationLeavesNoRecord() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(
            name: "支付宝", type: .eWallet, currency: .cny, initialBalanceMinor: 100_000
        )
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            calibrationOperations: store,
            clock: FixedClock(Date()), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        _ = try? await pipeline.calibrateBalance(accountID: account.id, expectedMinor: -1)
        let ops = try await store.fetchCalibrationOperations(limit: 5)
        XCTAssertTrue(ops.isEmpty)
    }
}
