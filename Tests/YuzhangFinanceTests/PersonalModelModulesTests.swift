import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// Personal Model 14 模块分解（规格 192250）：每个模块都从确定性产物推导，
/// 数据不足就缺位——宁缺毋假（"Pattern ≠ Personality"）。
final class PersonalModelModulesTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))! }
    private func tx(_ type: TransactionType, _ yuan: Int64, daysAgo: Double, category: CategoryID? = nil) -> Transaction {
        Transaction(accountID: AccountID(), type: type,
                    amount: Money(unchecked: yuan * 100, currency: cny),
                    occurredAt: reference.addingTimeInterval(-daysAgo * 86_400),
                    categoryID: category, source: .manual)
    }

    private var account: Account { Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 2_000_000) }

    private func input(
        transactions: [Transaction]? = nil,
        goals: [(goal: GoalDefinition, progress: GoalProgress)] = [],
        memories: [MemoryItem] = [],
        interventions: [(outcome: String, at: Date)] = [],
        bufferTarget: Int64? = nil,
        backtest: ForecastEngine.ForecastBacktest? = nil
    ) -> PersonalModelModulesBuilder.Input {
        let ledger = transactions ?? {
            // 三个月工资（储蓄率/趋势需要多月收入口径）
            var txs: [Transaction] = [tx(.income, 15_000, daysAgo: 5), tx(.income, 15_000, daysAgo: 35), tx(.income, 15_000, daysAgo: 65)]
            for day in 1...90 { txs.append(tx(.expense, 100, daysAgo: Double(day))) }
            return txs
        }()
        let sheet = BalanceSheetEngine.sheet(
            accounts: [account], balances: [:], monthlyAverageExpenseMinor: 240_000, bufferMinor: bufferTarget
        )
        let incomeModel = IncomeModelEngine.model(transactions: ledger, currency: cny, reference: reference)
        let profile = PersonalProfileEngine.build(
            transactions: ledger, merchantNames: [:], recurring: [],
            incomeModel: incomeModel, lookbackDays: 90, reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        return PersonalModelModulesBuilder.Input(
            transactions: ledger, categories: [], accounts: [account], balances: [:],
            goals: goals, recurring: [], monthlyIncomeMinor: incomeModel?.medianAmountMinor,
            bufferTargetMinor: bufferTarget, sheet: sheet, profile: profile,
            memories: memories, interventionOutcomes: interventions,
            forecastBacktest: backtest, reference: reference,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    func testFullLedgerProducesMostModules() {
        // 带一份已校准的回测 → CalibrationState 产出
        let backtest = ForecastEngine.ForecastBacktest(
            windows: 6, maeMinor: 50_000, mapePercent: 8, biasPercent: 3, coveragePercent: 100
        )
        let labels = PersonalModelModulesBuilder.build(input(backtest: backtest))
        for expected in ["ExpenseModel", "CashBufferModel", "SavingsModel",
                         "SpendingElasticityModel", "FinancialIdentity", "CalibrationState"] {
            XCTAssertTrue(labels.keys.contains(expected), "缺模块 \(expected)")
        }
        // FinancialIdentity：储蓄率 = (45,000 − 9,000) / 45,000 ≈ 80% → 储蓄优先型
        XCTAssertTrue(labels["FinancialIdentity"]?.contains("储蓄优先型") == true,
                      "实际：\(labels["FinancialIdentity"] ?? "nil")")
        XCTAssertTrue(labels["CalibrationState"]?.contains("已校准") == true,
                      "实际：\(labels["CalibrationState"] ?? "nil")")
    }

    func testCalibrationAbsentWithoutBacktest() {
        let labels = PersonalModelModulesBuilder.build(input(backtest: nil))
        XCTAssertNil(labels["CalibrationState"], "没有回测就不能宣称已校准")
    }

    func testDebtModelAbsentWithoutCreditCard() {
        let labels = PersonalModelModulesBuilder.build(input())
        XCTAssertNil(labels["DebtBehaviorModel"], "无信用账户时不编造债务画像")
    }

    func testGoalModelCountsOnTrack() {
        let goal = GoalDefinition(name: "旅行基金", targetMinor: 1_000_000, currency: cny,
                                  deadline: nil, createdAt: reference.addingTimeInterval(-30 * 86_400))
        let progress = GoalEngine.progress(goal: goal, transactions: [tx(.income, 15_000, daysAgo: 5)],
                                           reference: reference)
        let labels = PersonalModelModulesBuilder.build(
            input(goals: [(goal, progress)], memories: [], interventions: [])
        )
        XCTAssertTrue(labels["GoalBehaviorModel"]?.contains("1 个目标") == true,
                      "实际：\(labels["GoalBehaviorModel"] ?? "nil")")
    }

    func testAttentionModelFromInterventionOutcomes() {
        let now = reference
        let labels = PersonalModelModulesBuilder.build(input(
            interventions: [("acted", now), ("acted", now), ("dismissed", now)]
        ))
        XCTAssertTrue(labels["AttentionPreferenceModel"]?.contains("采纳 2 · 不感兴趣 1") == true,
                      "实际：\(labels["AttentionPreferenceModel"] ?? "nil")")
    }

    func testDecisionPreferenceOnlyFromFirewalledMemories() {
        let memory = MemoryItem(kind: .explicitPreference, key: "preference.weekend",
                                value: "周末不设上限", source: "user",
                                confidence: 1, createdAt: reference)
        let labels = PersonalModelModulesBuilder.build(input(memories: [memory]))
        XCTAssertTrue(labels["DecisionPreferenceModel"]?.contains("周末不设上限") == true)
    }

    /// 「Pattern ≠ Personality」：数据不足时身份标签是「观察中」而非硬归类。
    func testIdentityStaysUnknownWithThinData() {
        let labels = PersonalModelModulesBuilder.build(
            input(transactions: [tx(.expense, 100, daysAgo: 1)])
        )
        XCTAssertNil(labels["FinancialIdentity"], "几天数据不给身份标签（profile 为 nil 时不产出）")
    }
}
