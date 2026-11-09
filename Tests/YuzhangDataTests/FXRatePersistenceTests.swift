import XCTest
import Foundation
import YuzhangFinance
import YuzhangDomain
@testable import YuzhangData

/// 第二季扫荡 S1：**汇率快照的持久化精度**。
///
/// 迁移 028 把 `fx_rate` 存成 REAL（Double），读回用 `Decimal(Double)`
/// ——二进制→十进制转换会带出尾随噪声（Decimal(0.048) 不是 0.048），
/// 而汇率是**审计事实**：它要能被导出/复核/用于后续编辑折算。
/// 快照漂移会让"同一笔账在编辑后折算值变了"或审计数字对不上。
final class FXRatePersistenceTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    func testFXRateRoundTripsExactly() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let cny = try await store.createAccount(name: "人民币", type: .bank, currency: .cny)
        for text in ["0.048", "0.0521", "7.15", "150.37"] {
            let rate = try XCTUnwrap(Decimal(string: text))
            let tx = try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("fx-round-\(text)"),
                type: .expense,
                amount: Money(unchecked: 12_000, currency: .jpy),
                effectAmount: Money(unchecked: 57_600, currency: .cny),
                fxRate: rate,
                accountID: cny.id, occurredAt: ref, source: .manual
            ))
            let fetchedRow = try await store.fetchTransaction(tx.id)
            let fetched = try XCTUnwrap(fetchedRow)
            XCTAssertEqual(fetched.fxRate, rate,
                           "汇率快照 \(text) 读回后必须逐位相同（不能带二进制噪声）")
            _ = try? await store.correct(transactionID: tx.id, mode: .delete, reason: "清理")
        }
    }
}
