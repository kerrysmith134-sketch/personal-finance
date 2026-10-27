import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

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
