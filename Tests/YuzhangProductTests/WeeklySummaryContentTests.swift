import XCTest
@testable import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangProduct

/// **每周摘要通知的文案**（TDD）。
///
/// 硬约束：本地通知在**排程那一刻**就固定了，周日 20:00 响的那条其实是
/// "上次打开 App 时"的数据。所以文案里**不许放会在几天内过期的数字**——
/// 否则用户周日看到的就是错的。
final class WeeklySummaryContentTests: XCTestCase {

    private func nudge(_ kind: ProactiveNudge.Kind, headline: String) -> ProactiveNudge {
        ProactiveNudge(
            id: "\(kind.rawValue)-1", kind: kind, headline: headline,
            detail: "细节", actionHint: "做法", severity: 50
        )
    }

    /// 没有提醒时 → 中性文案，且**不含任何数字**（永不过期）。
    func testGenericContentHasNoNumbers() {
        let content = WeeklySummaryContent.compose(from: [])
        XCTAssertEqual(content, WeeklySummaryContent.generic)
        XCTAssertFalse(content.body.contains("¥"), "兜底文案不该带数字：\(content.body)")
    }

    /// 有"垫款没报" → 优先用它（长期成立 + 最容易被忘掉的真金白银）。
    func testStaleReimbursementTakesPriority() {
        let content = WeeklySummaryContent.compose(from: [
            nudge(.categorySpike, headline: "「外卖」比上月同期高 100%"),
            nudge(.staleReimbursement, headline: "有 2 笔垫的钱超过 30 天没报"),
        ])
        XCTAssertTrue(content.body.contains("垫的钱"), content.body)
        XCTAssertTrue(content.body.contains("报销到账"), "要告诉用户怎么做：\(content.body)")
    }

    /// 其次"额度撑不到月底"。
    func testBudgetRunningOutIsSecond() {
        let content = WeeklySummaryContent.compose(from: [
            nudge(.categorySpike, headline: "「外卖」比上月同期高 100%"),
            nudge(.budgetRunningOut, headline: "「餐饮」额度按当前节奏撑不到月底"),
        ])
        XCTAssertTrue(content.body.contains("额度"), content.body)
    }

    /// **分类环比不用于通知**：它每天都在变，周日看到的多半已不准。
    ///
    /// 这条是"通知文案不许过期"的具体体现——宁可退回中性文案。
    func testCategorySpikeIsNotUsedForNotification() {
        let content = WeeklySummaryContent.compose(from: [
            nudge(.categorySpike, headline: "「外卖」比上月同期高 100%"),
        ])
        XCTAssertEqual(content, WeeklySummaryContent.generic,
                       "易过期的环比数字不该进通知（周日看到的会是错的）")
    }

    /// 只在内容变化时才重排（避免每次刷新都动通知）。
    func testRescheduleOnlyWhenContentChanges() {
        XCTAssertTrue(WeeklySummaryContent.shouldReschedule(previous: nil, next: "A"))
        XCTAssertFalse(WeeklySummaryContent.shouldReschedule(previous: "A", next: "A"))
        XCTAssertTrue(WeeklySummaryContent.shouldReschedule(previous: "A", next: "B"))
    }
}
