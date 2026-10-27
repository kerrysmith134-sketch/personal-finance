import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
import YuzhangFinance
@testable import YuzhangData

/// P0-5 遗留项：**跨币种交易的汇率必须随账留存**。
///
/// 原币金额与账户币种金额分开存之后，没有汇率就无法回溯"当时的换算是怎么来的"，
/// 导出/审计也无法复核；而汇率是那一瞬间的事实（之后再查已经变了）。
/// 这条测试盯住：汇率真的进了审计链，且同币种交易不会被塞入无意义的汇率。
final class FXSnapshotAuditTests: XCTestCase {
    private var store: LedgerStore!
    private var cny: Account!
    private var usd: Account!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        cny = try await store.createAccount(name: "人民币", type: .bank, currency: .cny, initialBalanceMinor: 0)
        usd = try await store.createAccount(name: "美元", type: .bank, currency: .usd, initialBalanceMinor: 0)
    }

    func testCrossCurrencyRecordPersistsRateInAuditChain() async throws {
        // 10.00 USD，汇率 7.15 → 71.50 CNY（7150 minor）
        let rate = Decimal(string: "7.15")!
        let command = LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("fx-1"),
            type: .expense,
            amount: Money(unchecked: 1_000, currency: .usd),
            effectAmount: Money(unchecked: 7_150, currency: .cny),
            fxRate: rate,
            accountID: cny.id,
            occurredAt: ref,
            source: .manual
        )
        _ = try await store.record(command)

        let rows = try await store.debugAuditRows()
        let fxRow = try XCTUnwrap(rows.first { $0.contains("fx=") }, "审计链必须记录汇率，实际：\(rows)")
        XCTAssertTrue(fxRow.contains("7.15"), "必须记录实际使用的汇率：\(fxRow)")
        XCTAssertTrue(fxRow.contains("USD→CNY"), "必须记录换算方向：\(fxRow)")
        XCTAssertTrue(fxRow.contains("effect=7150"), "必须记录折算后的金额：\(fxRow)")

        // 余额按账户币种生效
        let state = try await store.fetchEvents()
        XCTAssertEqual(state.count, 1)
    }

    func testSameCurrencyRecordHasNoFXNoise() async throws {
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("fx-2"), type: .expense,
            amount: Money(unchecked: 3_500, currency: .cny), accountID: cny.id,
            occurredAt: ref, source: .manual
        ))
        let rows = try await store.debugAuditRows()
        XCTAssertFalse(rows.contains { $0.contains("fx=") }, "同币种交易不该有汇率噪声：\(rows)")
    }

    /// 折算函数必须**返回所用汇率**（而不是只返回金额，让调用方自己再查一次——那就会不一致）。
    func testResolveEffectReturnsRateUsed() async throws {
        struct FixedFX: FXProvider {
            let value: Decimal
            func rate(from: CurrencyCode, to: CurrencyCode) async -> Decimal? { value }
        }
        let result = try await RecordPipeline.resolveEffect(
            amount: Money(unchecked: 1_000, currency: .usd),
            accountCurrency: .cny, fx: FixedFX(value: Decimal(string: "7.15")!)
        )
        XCTAssertEqual(result.amount?.minorUnits, 7_150)
        XCTAssertEqual(result.rate, Decimal(string: "7.15"))

        // 同币种：不折算、不带汇率
        let same = try await RecordPipeline.resolveEffect(
            amount: Money(unchecked: 1_000, currency: .cny),
            accountCurrency: .cny, fx: FixedFX(value: 7)
        )
        XCTAssertNil(same.amount)
        XCTAssertNil(same.rate)
    }
}
