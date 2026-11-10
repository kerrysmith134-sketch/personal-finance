import XCTest
import Foundation
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangProduct

/// 首页 Safe-to-Spend 卡的**自相矛盾**回归测试。
///
/// 缺陷（由 UI 走查的**核心循环**测试复现）：新用户记一笔 ¥35 后，
/// 首页同时显示「暂无法可靠估算」和「已优先留出：本月剩余日常支出 ¥2.30」。
///
/// 根因：`SafeToSpendEngine.compute()` 在**义务未知**时返回 `.insufficientData`
/// （拒绝发布数字），而 `explain()` 不检查这一条、照样算出扣减明细——
/// 两个口径一起显示就成了"一边拒绝给数、一边摆出算好的数"，
/// 而那个 ¥2.30 恰恰是被拒绝发布的估算。
///
/// 修法：把"该不该摆扣减明细"抽成 `HomeState.deductionFootnote`（纯属性），
/// 视图只渲染它——于是这条规则可被单测锁住。
final class SafeToSpendFootnoteTests: XCTestCase {

    private func clamped() -> SafeToSpendEngine.Explanation {
        SafeToSpendEngine.Explanation(
            isClamped: true, rawMinor: -230,
            deductions: [("本月剩余日常支出", 230)]
        )
    }

    /// 拒绝给数字时，不得摆出扣减明细（那是被拒绝发布的估算）
    func testUnavailableShowsNoDeductionBreakdown() {
        let state = HomeState(
            monthSpentMinor: 3_500, monthIncomeMinor: 0,
            safeToSpend: .unavailable, headline: nil, ledgerVersion: 1,
            explanation: clamped()
        )
        XCTAssertNil(state.deductionFootnote, "拒绝给数字时不该显示扣减明细")
        XCTAssertEqual(
            state.unavailableGuidance,
            "继续记账约 30 天（或出现房租、订阅这类固定支出）后，这里就能给出估算。",
            "应该给用户一条可行动的引导，而不是沉默"
        )
    }

    /// 有数字但被截断到 0 时，必须说明是什么吃掉了额度（原有的好规则，不能被修丢）
    func testClampedToZeroStillExplainsDeductions() {
        let state = HomeState(
            monthSpentMinor: 3_500, monthIncomeMinor: 0,
            safeToSpend: .approximate(0), headline: nil, ledgerVersion: 1,
            explanation: clamped()
        )
        let footnote = state.deductionFootnote
        XCTAssertTrue(footnote?.contains("已优先留出") == true, "截断到 0 必须说明扣减：\(footnote ?? "nil")")
        XCTAssertTrue(footnote?.contains("¥2.30") == true, "要给出具体金额：\(footnote ?? "nil")")
        XCTAssertNil(state.unavailableGuidance, "给了数字就不该再显示引导语")
    }

    /// 被截断到 0 但没有可列扣减项：不能留半句话（原有规则）
    func testClampedWithoutDeductionsUsesFallbackCopy() {
        let empty = SafeToSpendEngine.Explanation(isClamped: true, rawMinor: -1, deductions: [])
        let state = HomeState(
            monthSpentMinor: 0, monthIncomeMinor: 0,
            safeToSpend: .approximate(0), headline: nil, ledgerVersion: 1,
            explanation: empty
        )
        XCTAssertEqual(state.deductionFootnote, "可用现金不足，先按 0 计")
    }

    /// 没有被截断（raw > 0）时不显示任何扣减说明
    func testNotClampedShowsNothing() {
        let fine = SafeToSpendEngine.Explanation(isClamped: false, rawMinor: 3_500, deductions: [])
        let state = HomeState(
            monthSpentMinor: 3_500, monthIncomeMinor: 0,
            safeToSpend: .exact(3_500), headline: nil, ledgerVersion: 1,
            explanation: fine
        )
        XCTAssertNil(state.deductionFootnote)
        XCTAssertNil(state.unavailableGuidance)
    }
}
