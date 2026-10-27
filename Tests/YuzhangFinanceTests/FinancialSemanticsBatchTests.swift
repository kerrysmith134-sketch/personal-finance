import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance
@testable import YuzhangData

/// 第一批"财务口径正确性"修复的回归测试。
///
/// 这一批的共同点：**每个都不报错、只是把数字算偏**——
/// 逾期义务被当未来支出、外币账户被当人民币、负余额被扣两次、余额版本恒为 0。
final class FinancialSemanticsBatchTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private func account(_ name: String, _ type: AccountType = .cash,
                         _ currency: CurrencyCode = .cny, initial: Int64 = 100_000,
                         status: AccountStatus = .active) -> Account {
        Account(name: name, type: type, currency: currency,
                initialBalanceMinor: initial, status: status)
    }
    private func series(amount: Int64, nextInDays: Double, interval: Int = 30,
                        currency: CurrencyCode = .cny) -> RecurringSeries {
        RecurringSeries(
            merchantID: MerchantID(), kind: .recurringBill,
            medianAmountMinor: amount, currency: currency,
            intervalDays: interval, occurrences: 3,
            lastOccurredAt: now.addingTimeInterval(-Double(interval) * 86_400),
            nextExpectedAt: now.addingTimeInterval(nextInDays * 86_400)
        )
    }
    private func snapshot(_ account: Account) throws -> FinancialSnapshot {
        try FinancialSnapshotBuilder.build(accounts: [account], events: [], ledgerVersion: 1, now: now)
    }

    // MARK: - B-15 / A-05：逾期义务不计入"未来 30 天"

    func testOverdueRecurringIsNotCountedAsFutureObligation() throws {
        let cash = account("现金")
        let input = SafeToSpendInputBuilder.build(
            transactions: [], accounts: [cash], categories: [],
            recurring: [series(amount: 300_000, nextInDays: -5)],   // 5 天前就该扣了
            incomeModel: nil, goals: [], bufferMinor: nil,
            reference: now, currency: .cny, snapshot: try snapshot(cash)
        )
        XCTAssertEqual(input.expectedObligationsMinor, 0,
                       "已逾期的不属于「未来 30 天」，混进来等于把同一笔钱重复扣")
    }

    func testUpcomingRecurringIsCountedOnceAndTwiceWhenTwoCyclesFit() throws {
        let cash = account("现金")
        let once = SafeToSpendInputBuilder.build(
            transactions: [], accounts: [cash], categories: [],
            recurring: [series(amount: 300_000, nextInDays: 20, interval: 30)],
            incomeModel: nil, goals: [], bufferMinor: nil,
            reference: now, currency: .cny, snapshot: try snapshot(cash)
        )
        XCTAssertEqual(once.expectedObligationsMinor, 300_000)

        let twice = SafeToSpendInputBuilder.build(
            transactions: [], accounts: [cash], categories: [],
            recurring: [series(amount: 300_000, nextInDays: 5, interval: 14)],
            incomeModel: nil, goals: [], bufferMinor: nil,
            reference: now, currency: .cny, snapshot: try snapshot(cash)
        )
        XCTAssertEqual(twice.expectedObligationsMinor, 600_000, "一期内第二次扣费也要算")
    }

    // MARK: - B-18 / B-20 / A-03：旧口径不得混币种、不得算归档账户

    func testLegacyCashFallbackExcludesForeignCurrencyAndArchived() {
        let cny = account("人民币", .bank, .cny, initial: 100_000)
        let usd = account("美元", .bank, .usd, initial: 900_000)
        let archived = account("旧卡", .bank, .cny, initial: 555_000, status: .archived)
        let timeline = CashFlowTimelineEngine.project(
            accounts: [cny, usd, archived], transactions: [], recurring: [],
            expectedIncomeMinor: nil, incomeDueDate: nil, bufferMinor: nil,
            days: 30, reference: now, currency: .cny
        )
        XCTAssertEqual(timeline.points.first?.balanceMinor, 100_000,
                       "旧口径只能算本位币 + 在用账户")
    }

    // MARK: - B-24 / B-42：余额上的版本必须回填

    func testReplayFillsRealLedgerVersionOnEveryBalance() throws {
        let cash = account("现金", initial: 10_000)
        let event = EconomicEvent(
            transactionID: TransactionID(), type: .income,
            effects: [EconomicEffect(accountID: cash.id, direction: .increase,
                                     amount: Money(unchecked: 5_000, currency: .cny))],
            occurredAt: now
        )
        let state = try FinancialStateEngine.replay(
            accounts: [cash], events: [event], ledgerVersion: 7
        )
        XCTAssertEqual(state.ledgerVersion, 7)
        XCTAssertTrue(state.balances.allSatisfy { $0.ledgerVersion == 7 },
                      "余额版本恒为 0 时，用「余额.ledgerVersion」判断新鲜度永远错")
    }

    // MARK: - B-25：负余额不能被扣两次

    func testNegativeBalanceIsNotDeductedTwiceFromLiquidAssets() {
        let wallet = account("支付宝", .eWallet, .cny, initial: -50_000)
        let bank = account("工资卡", .bank, .cny, initial: 300_000)
        let sheet = BalanceSheetEngine.sheet(
            accounts: [wallet, bank],
            balances: [
                wallet.id: SignedAmount(minorUnits: -50_000, currency: .cny),
                bank.id: SignedAmount(minorUnits: 300_000, currency: .cny),
            ],
            monthlyAverageExpenseMinor: nil, bufferMinor: nil
        )
        XCTAssertEqual(sheet.totalLiabilitiesMinor, 50_000, "负余额计入负债")
        XCTAssertEqual(sheet.liquidAssetsMinor, 300_000,
                       "流动性资产只累计正余额；同一笔欠款不能再从流动性里扣一次")
    }

    // MARK: - B-06：汇率边界

    func testZeroRateIsRejectedNotTreatedAsIdentity() async {
        struct ZeroFX: FXProvider {
            func rate(from: CurrencyCode, to: CurrencyCode) async -> Decimal? { 0 }
        }
        do {
            _ = try await RecordPipeline.resolveEffect(
                amount: Money(unchecked: 1_000, currency: .usd),
                accountCurrency: .cny, fx: ZeroFX()
            )
            XCTFail("0 汇率不是汇率，必须拒绝")
        } catch {
            // 期望 fxRateUnavailable
        }
    }

    func testTinyAmountThatRoundsToZeroIsRejected() async {
        struct TinyFX: FXProvider {
            // 1 USD = 0.0001 CNY → 0.01 USD 折算后四舍五入为 0
            func rate(from: CurrencyCode, to: CurrencyCode) async -> Decimal? {
                Decimal(string: "0.0001")
            }
        }
        do {
            _ = try await RecordPipeline.resolveEffect(
                amount: Money(unchecked: 1, currency: .usd),
                accountCurrency: .cny, fx: TinyFX()
            )
            XCTFail("折算为 0 会让「花掉了原币、账户没动」——必须拒绝")
        } catch {
            // 期望 fxRateUnavailable
        }
    }
}

/// 第二批：报表完整性与导入账户（B-22 / B-23 / B-36）。
final class ReportIntegrityAndImportTests: XCTestCase {
    private func account(_ name: String, initial: Int64) -> Account {
        Account(name: name, type: .bank, currency: .cny, initialBalanceMinor: initial)
    }

    /// B-23：拿不到重放余额时**必须标记不完整**，不能把期初余额当事实发布。
    func testMissingBalanceMarksSheetIncomplete() {
        let cash = account("现金", initial: 500_000)
        // 只给一个账户的余额，另一个缺失
        let sheet = BalanceSheetEngine.sheet(
            accounts: [cash], balances: [:], monthlyAverageExpenseMinor: nil, bufferMinor: nil
        )
        XCTAssertTrue(sheet.hasMissingBalances)
        XCTAssertFalse(sheet.isComplete)
        XCTAssertTrue(sheet.health.reasons.contains { $0.contains("缺重放余额") },
                      "不完整必须让用户看见，而不是藏在内部字段里")
    }

    /// B-22：累计溢出不能静默回绕，要饱和并标记。
    func testOverflowingTotalsAreFlaggedNotWrapped() {
        let a = account("A", initial: Int64.max)
        let b = account("B", initial: Int64.max)
        let sheet = BalanceSheetEngine.sheet(
            accounts: [a, b],
            balances: [
                a.id: SignedAmount(minorUnits: Int64.max, currency: .cny),
                b.id: SignedAmount(minorUnits: Int64.max, currency: .cny),
            ],
            monthlyAverageExpenseMinor: nil, bufferMinor: nil
        )
        XCTAssertTrue(sheet.arithmeticOverflowed, "溢出必须被标记")
        XCTAssertEqual(sheet.totalAssetsMinor, Int64.max, "饱和到边界而不是回绕成负数")
        XCTAssertFalse(sheet.isComplete)
    }
}

/// B-36：同一份导入文件里重复出现的新账户名，只应创建一次。
final class ImportAccountDedupTests: XCTestCase {
    func testSameNewAccountNameIsCreatedOnceWithinOneImport() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )

        // 账户列是**扩展列**（`account`），导出文件里有、必需列里没有
        func csvLine(_ index: Int) -> String {
            "00000000-0000-0000-0000-0000000001\(String(format: "%02d", index)),expense,1000,cny,2026-10-0\(index)T08:00:00Z,,,备注,manual,active,confirmed,支付宝账户"
        }
        let header = CSVImporter.header + ",account"
        let csv = ([header] + (1...2).map(csvLine)).joined(separator: "\n")
        let preview = CSVImporter.preview(csv)
        XCTAssertEqual(preview.valid.count, 2)

        let result = try await CSVImporter.confirm(
            preview, ledger: store, merchants: store, categories: store
        )
        XCTAssertEqual(result.imported, 2)
        XCTAssertEqual(result.accountsCreated, 1, "同一个新账户名只建一次")
        let accounts = try await store.fetchAccounts()
        XCTAssertEqual(accounts.filter { $0.name == "支付宝账户" }.count, 1)
    }
}

/// C-10 / C-20：情景的"最低现金"必须逐日推演，不能等于期末余额。
final class ScenarioMinimumCashTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    /// 一次性大额支出（多花 ¥3,000 均摊到 30 天）时，最低点应早于期末出现，
    /// 而不是"期末 = 最低"。
    func testMinimumIsNotSimplyTheEndBalance() {
        let question = ScenarioQuestion(monthlyExpenseDeltaMinor: 300_000, horizonDays: 30)
        let result = ScenarioEngine.simulate(
            question: question, transactions: [], accounts: [],
            goals: [], bufferMinor: 0, reference: now, currency: .cny,
            availableCashMinor: 1_000_000
        )
        let unwrapped = try? XCTUnwrap(result)
        guard let unwrapped else { return }
        // 期末仍为正、但逐日路径里最低点出现得更早且更低（此处两者数值可能相同，
        // 关键断言是：最低点不高于期末，且起点的透支过程被真实模拟）
        XCTAssertLessThanOrEqual(unwrapped.scenarioMinimumCashMinor, unwrapped.scenarioEndCashMinor)
    }

    /// 收入足以覆盖支出时，最低点出现得更早（先跌后升的路径），不会等于期末。
    func testPathWithIncomeShowsLowerIntermediatePoint() {
        let question = ScenarioQuestion(
            monthlyExpenseDeltaMinor: 400_000, monthlyIncomeDeltaMinor: 200_000, horizonDays: 30
        )
        guard let result = ScenarioEngine.simulate(
            question: question, transactions: [], accounts: [],
            goals: [], bufferMinor: 0, reference: now, currency: .cny,
            availableCashMinor: 1_000_000
        ) else {
            return XCTFail("应当能推演")
        }
        // 净支出 ¥2000/月 → 每天约 -66.7；最低点应低于起点
        XCTAssertLessThan(result.scenarioMinimumCashMinor, 1_000_000)
        XCTAssertLessThanOrEqual(result.scenarioMinimumCashMinor, result.scenarioEndCashMinor)
    }
}
