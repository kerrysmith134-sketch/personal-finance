import XCTest
import YuzhangShared
@testable import YuzhangFinance

/// 审计 P1-9「Debt Optimization Engine」：此前只有"先还哪笔"的排序，没有"这样还省多少、早几个月"。
///
/// 纪律：所有数字逐月推演可复算；月供不够付利息 → 如实说"永远还不清"，不画饼；
/// 雪崩在数学上不会比雪球多付利息（相等时取还清更快的）。
final class DebtOptimizationTests: XCTestCase {
    // 第 188 轮：A（高利率）/ B（低利率）各一笔，每月多还 500：
    // 雪崩省利息 ≥ 雪球 ≥ 只还最低；顺序与各笔还清月份一致；总付款 = 本金 + 利息。
    func testAvalancheBeatsSnowballBeatsBaseline() {
        let debts = [
            DebtEngine.DebtObligation(name: "A", balanceMinor: 1_000_000, annualRatePercent: 18, minimumPaymentMinor: 20_000),
            DebtEngine.DebtObligation(name: "B", balanceMinor: 500_000, annualRatePercent: 6, minimumPaymentMinor: 10_000),
        ]
        guard case .plans(let plans) = DebtEngine.optimize(debts: debts, extraMonthlyMinor: 50_000) else {
            return XCTFail("应给出方案")
        }
        XCTAssertEqual(plans.recommended, .avalanche)
        XCTAssertLessThanOrEqual(plans.avalanche.totalInterestMinor, plans.snowball.totalInterestMinor)
        XCTAssertLessThan(plans.snowball.totalInterestMinor, plans.baseline.totalInterestMinor)
        XCTAssertLessThan(plans.avalanche.monthsToDebtFree, plans.baseline.monthsToDebtFree)
        XCTAssertGreaterThan(plans.interestSavedMinor, 0)
        XCTAssertGreaterThan(plans.monthsSaved, 0)
        XCTAssertEqual(plans.avalanche.order, ["A", "B"])
        XCTAssertEqual(plans.snowball.order, ["B", "A"])
        for plan in [plans.baseline, plans.avalanche, plans.snowball] {
            XCTAssertEqual(plan.totalPaidMinor, 1_500_000 + plan.totalInterestMinor)
            XCTAssertEqual(plan.paidOffAt.map(\.name), plan.order)
            XCTAssertEqual(plan.paidOffAt.map(\.paidOffAtMonth).max() ?? 0, plan.monthsToDebtFree)
        }
        // 雪崩：A 先清；B 的最低月供在 A 清后滚入额外池
        let aCleared = plans.avalanche.paidOffAt.first { $0.name == "A" }!.paidOffAtMonth
        XCTAssertLessThan(aCleared, plans.avalanche.monthsToDebtFree)
    }

    // 第 189 轮：月供 ≤ 月利息 → 永远还不清，点名哪笔、差多少。
    func testNeverPaysOffWhenBelowInterest() {
        let debts = [DebtEngine.DebtObligation(name: "卡债", balanceMinor: 10_000_000, annualRatePercent: 24, minimumPaymentMinor: 100_000)]
        guard case .neverPaysOff(let debt, let shortfall) = DebtEngine.optimize(debts: debts, extraMonthlyMinor: 0) else {
            return XCTFail("月利息 2,000 > 月供 1,000，不该给出方案")
        }
        XCTAssertEqual(debt, "卡债")
        XCTAssertEqual(shortfall, 100_000)
        XCTAssertEqual(DebtEngine.optimize(debts: [], extraMonthlyMinor: 5_000), .noDebt)
        XCTAssertEqual(DebtEngine.optimize(debts: [DebtEngine.DebtObligation(name: "已清", balanceMinor: 0, annualRatePercent: 10, minimumPaymentMinor: 0)], extraMonthlyMinor: 0), .noDebt)
    }

    // 第 190 轮：单笔债每月多还 1,000 → 更早还清、少付利息，且金额与"只还最低"自洽。
    func testExtraPaymentOnSingleDebtShortensAndSaves() {
        let debt = [DebtEngine.DebtObligation(name: "消费贷", balanceMinor: 600_000, annualRatePercent: 7.2, minimumPaymentMinor: 10_000)]
        guard case .plans(let plans) = DebtEngine.optimize(debts: debt, extraMonthlyMinor: 100_000) else { return XCTFail("应给出方案") }
        XCTAssertLessThan(plans.avalanche.monthsToDebtFree, plans.baseline.monthsToDebtFree)
        XCTAssertLessThan(plans.avalanche.totalInterestMinor, plans.baseline.totalInterestMinor)
        XCTAssertEqual(plans.avalanche.totalInterestMinor, plans.snowball.totalInterestMinor, "单笔债两种策略一样")
        XCTAssertEqual(plans.interestSavedMinor, plans.baseline.totalInterestMinor - plans.avalanche.totalInterestMinor)
        XCTAssertEqual(plans.monthsSaved, plans.baseline.monthsToDebtFree - plans.avalanche.monthsToDebtFree)
        // 只还最低：月供 10,000，利息逐月递减——总利息必须小于"全程按初始利息 × 月数"的上界
        let roughUpperBound: Int64 = Int64(Double(plans.baseline.monthsToDebtFree) * 600_000 * 0.072 / 12)
        XCTAssertLessThan(plans.baseline.totalInterestMinor, roughUpperBound)
    }
}
