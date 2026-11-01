import XCTest
import Foundation
@testable import YuzhangProduct

/// 「可放心使用」卡的上下文与引导语（2026-11-01 用户实测反馈回归）。
///
/// 反馈原文：「顶部的可放心使用：一直是暂无法可靠估算，是不是根本没接入数据，
/// 支出和收入都显示是0，可是明明已经有很多记账数据了」。
///
/// 根因复盘：
///   1. 引擎义务闸门是 60 天 → 头两个月首页旗舰数字永远"暂无法可靠估算"（引擎侧已改 30 天）；
///   2. 月初/新装机时「本月已支出 ¥0 · 收入 ¥0」是对的，但用户读成"数据没接上"——
///      现在补上月流水上下文（`zeroMonthContext`）让 0 变得可解释；
///   3. `unavailableGuidance` 曾承诺"记满一周、设现金底线"——两条都是假承诺
///      （一周不够、设底线不解锁任何闸门），已改为与引擎真实门槛一致的文案。
final class HomeStateContextTests: XCTestCase {
    private func state(
        monthSpent: Int64 = 0, monthIncome: Int64 = 0,
        lastExpense: Int64? = nil, lastIncome: Int64? = nil,
        safeToSpend: HomeState.EstimateDisplay = .unavailable
    ) -> HomeState {
        HomeState(
            monthSpentMinor: monthSpent, monthIncomeMinor: monthIncome,
            lastMonthExpenseMinor: lastExpense, lastMonthIncomeMinor: lastIncome,
            safeToSpend: safeToSpend, headline: nil, ledgerVersion: 1
        )
    }

    /// 本月为 0 且有上月数据 → 补上月实况（让 ¥0 可解释）。
    func testZeroMonthShowsLastMonthContext() {
        let s = state(lastExpense: 800_000, lastIncome: 1_500_000)
        let context = try! XCTUnwrap(s.zeroMonthContext)
        XCTAssertTrue(context.contains("本月尚无记账"), context)
        XCTAssertTrue(context.contains("8,000"), "上月支出要可读：\(context)")
        XCTAssertTrue(context.contains("15,000"), "上月收入要可读：\(context)")
    }

    /// 本月为 0 但没有上月数据（全新用户）→ 不硬造上下文。
    func testZeroMonthWithoutHistoryHasNoContext() {
        XCTAssertNil(state().zeroMonthContext)
    }

    /// 本月有流水 → 不显示上月上下文（正常显示本月）。
    func testNonZeroMonthHasNoContext() {
        XCTAssertNil(state(monthSpent: 50_000, lastExpense: 800_000).zeroMonthContext)
    }

    /// 引导语必须与引擎真实门槛一致（此前承诺"记满一周、设现金底线"是假的）。
    func testGuidanceMatchesEngineThreshold() {
        let guidance = state().unavailableGuidance
        XCTAssertNotNil(guidance)
        XCTAssertTrue(guidance!.contains("30 天"), "要与引擎 30 天门槛一致：\(guidance!)")
        XCTAssertFalse(guidance!.contains("一周"), "旧假承诺（一周不够）不得复现")
        XCTAssertFalse(guidance!.contains("现金底线"), "旧假承诺（设底线不解锁闸门）不得复现")
    }

    /// 可估算时不该出现引导语。
    func testGuidanceAbsentWhenEstimated() {
        XCTAssertNil(state(safeToSpend: .approximate(100)).unavailableGuidance)
    }
}
