import XCTest
import Foundation
@testable import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangData
@testable import YuzhangShared

/// 单笔汇率校正（U5）：银行实际入账 ≠ 中间价折算时，用户校正效应金额。
///
/// 校正同时更新 transactions.corrected_effect_amount_minor（统计层）与
/// economic_effects.amount_minor（余额重放）——不改这里，余额与统计会分叉。
final class FxCorrectionTests: XCTestCase {
    private var store: LedgerStore!

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true)
    }

    func testCorrectEffectAmountUpdatesBothTablesAndAdvancesVersion() async throws {
        // 记一笔外币交易（12,000 JPY × 0.05 = 600.00 CNY = 60,000 minor）
        let fxPipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: FixedClock(Date(timeIntervalSince1970: 1_800_000_000)),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            fx: FixedRateFXProvider(["JPY-CNY": 0.05])
        )
        let draft = try await fxPipeline.draft(from: "在日本买了个包 12000 日元")
        let transaction = try await fxPipeline.confirm(draft, rawInput: "在日本买了个包 12000 日元", source: .text)
        let versionBefore = try await store.currentLedgerVersion()

        // 校正为 63,000 CNY（银行加了 5% 费用）
        try await store.correctEffectAmount(transactionID: transaction.id, correctedMinor: 63_000)
        let versionAfter = try await store.currentLedgerVersion()

        // 金融版本推进
        XCTAssertGreaterThan(versionAfter, versionBefore, "效应金额变了 = 账本事实变了")

        // 交易行更新
        let fetched = try await store.fetchTransaction(transaction.id)
        XCTAssertEqual(fetched?.correctedEffectAmountMinor, 63_000, "统计层用校正值")

        // 余额反映校正值（60,000 → 63,000）
        let state = try FinancialStateEngine.replay(
            accounts: try await store.fetchAccounts(),
            events: try await store.fetchEvents(),
            ledgerVersion: versionAfter
        )
        XCTAssertEqual(state.balance(of: transaction.accountID)?.minorUnits, 0 - 63_000, "余额按校正值重放")
    }

    func testCorrectEffectAmountRejectsZeroOrNegative() async throws {
        let fxPipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: FixedClock(Date(timeIntervalSince1970: 1_800_000_000)),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            fx: FixedRateFXProvider(["JPY-CNY": 0.05])
        )
        let draft = try await fxPipeline.draft(from: "在日本买了个包 12000 日元")
        let transaction = try await fxPipeline.confirm(draft, rawInput: "在日本买了个包 12000 日元", source: .text)

        do {
            try await store.correctEffectAmount(transactionID: transaction.id, correctedMinor: 0)
            XCTFail("0 校正必须拒绝")
        } catch {}
    }
}
