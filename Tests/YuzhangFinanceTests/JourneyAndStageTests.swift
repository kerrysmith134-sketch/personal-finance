import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// YuZhang 2.0：财务阶段与成长等级（纯函数、可解释、非游戏化）。
final class JourneyAndStageTests: XCTestCase {
    // MARK: - 财务阶段

    private func signals(
        income: Int64? = 1_000_000, expense: Int64? = 600_000,
        liquid: Int64 = 5_000_000, debt: Int64 = 0,
        hasBudget: Bool = true, hasBuffer: Bool = true
    ) -> FinancialStageSignals {
        FinancialStageSignals(
            monthlyIncomeMinor: income, monthlyExpenseMinor: expense,
            liquidAssetsMinor: liquid, totalDebtMinor: debt,
            hasBudget: hasBudget, hasEmergencyBuffer: hasBuffer
        )
    }

    func testUnknownIncomeOrExpenseGivesStartingStage() {
        XCTAssertEqual(FinancialStageEngine.assess(signals(income: nil)).stage, .starting)
        XCTAssertEqual(FinancialStageEngine.assess(signals(expense: 0)).stage, .starting)
        let assessment = FinancialStageEngine.assess(signals(income: nil))
        XCTAssertFalse(assessment.priorities.isEmpty, "数据不足也要给可执行的下一步")
    }

    func testCashflowTightWhenSurplusIsNegative() {
        let assessment = FinancialStageEngine.assess(signals(income: 500_000, expense: 700_000))
        XCTAssertEqual(assessment.stage, .cashflowTight)
        XCTAssertTrue(assessment.priorities.contains { $0.contains("现金流") || $0.contains("上限") })
    }

    func testDebtHeavyWhenDebtExceedsLiquidAndMonthlyExpense() {
        let assessment = FinancialStageEngine.assess(signals(liquid: 100_000, debt: 3_000_000, hasBuffer: false))
        XCTAssertEqual(assessment.stage, .debtHeavy)
        XCTAssertTrue(assessment.evidence.contains { $0.contains("负债") })
    }

    func testLeakingWhenSavingsRateBelowTenPercent() {
        // 收入 10000，支出 9500 → 储蓄率 5%
        let assessment = FinancialStageEngine.assess(signals(income: 1_000_000, expense: 950_000))
        XCTAssertEqual(assessment.stage, .leaking)
        XCTAssertTrue(assessment.evidence.contains { $0.contains("储蓄率") })
    }

    func testBuildingBufferWhenEmergencyBufferMissing() {
        let assessment = FinancialStageEngine.assess(
            signals(income: 1_000_000, expense: 500_000, liquid: 200_000, hasBuffer: false)
        )
        XCTAssertEqual(assessment.stage, .buildingBuffer)
        XCTAssertTrue(assessment.evidence.contains { $0.contains("应急储备") })
    }

    func testGrowingWhenEverythingIsHealthy() {
        let assessment = FinancialStageEngine.assess(signals())
        XCTAssertEqual(assessment.stage, .growing)
        XCTAssertTrue(assessment.priorities.contains { $0.contains("净资产") })
    }

    // MARK: - 成长等级

    private func journey(
        days: Int = 30, categorized: Int = 50, hasBudget: Bool = true,
        hasGoal: Bool = true, buffer: Bool = true, managesAssets: Bool = true, trendMonths: Int = 6
    ) -> JourneySignals {
        JourneySignals(
            recordedDays: days, categorizedTransactions: categorized,
            hasBudget: hasBudget, hasGoal: hasGoal, hasEmergencyBuffer: buffer,
            managesDebtOrAssets: managesAssets, netWorthTrendMonths: trendMonths
        )
    }

    func testNewUserIsRecorderWithConcreteNextStep() {
        let progress = FinancialJourneyEngine.assess(journey(days: 3, categorized: 2))
        XCTAssertEqual(progress.level, .recorder)
        XCTAssertEqual(progress.nextLevel, .observer)
        XCTAssertTrue(progress.nextRequirements.contains { $0.contains("7 天") },
                      progress.nextRequirements.joined(separator: "；"))
    }

    /// 不能跳级：已有预算+目标，但记录天数不够 → 仍是记录者，下一步是先记录。
    func testCannotSkipLevelsByHavingSettingsOnly() {
        let progress = FinancialJourneyEngine.assess(journey(days: 2, categorized: 50))
        XCTAssertEqual(progress.level, .recorder)
        XCTAssertTrue(progress.nextRequirements.contains { $0.contains("14 天") || $0.contains("7 天") })
    }

    func testObserverRequiresEnoughCategorizedTransactions() {
        let progress = FinancialJourneyEngine.assess(journey(days: 20, categorized: 5))
        XCTAssertEqual(progress.level, .recorder)
        XCTAssertTrue(progress.nextRequirements.contains { $0.contains("分类") })
    }

    func testManagerRequiresBudgetAndGoal() {
        let progress = FinancialJourneyEngine.assess(journey(hasBudget: true, hasGoal: false))
        XCTAssertEqual(progress.level, .observer)
        XCTAssertTrue(progress.nextRequirements.contains { $0.contains("目标") })

        // 有预算+目标、但缓冲不足 → 管理者，下一步是规划者（缓冲/资产）
        let ok = FinancialJourneyEngine.assess(journey(buffer: false))
        XCTAssertEqual(ok.level, .manager)
        XCTAssertEqual(ok.nextLevel, .planner)
        XCTAssertFalse(ok.nextRequirements.isEmpty, "尚未成为规划者，必须列出下一步要求")
    }

    func testPlannerRequiresBufferAndManagedAssets() {
        let progress = FinancialJourneyEngine.assess(journey(buffer: false, managesAssets: true))
        XCTAssertEqual(progress.level, .manager)
        XCTAssertTrue(progress.nextRequirements.contains { $0.contains("应急储备") })
    }

    func testBuilderRequiresThreeMonthNetWorthTrend() {
        let progress = FinancialJourneyEngine.assess(journey(trendMonths: 2))
        XCTAssertEqual(progress.level, .planner)
        XCTAssertEqual(progress.nextLevel, .builder)
        XCTAssertTrue(progress.nextRequirements.contains { $0.contains("3 个月") })
        let built = FinancialJourneyEngine.assess(journey(trendMonths: 4))
        XCTAssertEqual(built.level, .builder)
        XCTAssertNil(built.nextLevel, "最高级没有下一级")
    }

    /// 等级只由行为/状态决定：同样数据重复评估结果稳定（可重放）。
    func testAssessmentIsDeterministic() {
        let s = journey()
        XCTAssertEqual(FinancialJourneyEngine.assess(s), FinancialJourneyEngine.assess(s))
    }
}
