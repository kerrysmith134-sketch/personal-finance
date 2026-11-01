import XCTest
import YuzhangFinance
@testable import YuzhangAI

/// 每日洞察的数字防火墙：AI 只能说事实包里的数。
/// 这是"禁假精确"在主动性上的落点——批量生成的洞察最容易出现幻觉金额。
final class InsightFirewallTests: XCTestCase {
    private let facts = InsightFacts(facts: [
        InsightFact(id: "S1", text: "本月至今（1 天）支出 ¥38.21，基线（30 天）¥100，差额 -62%（-¥61.79）"),
        InsightFact(id: "S2", text: "本月支出构成前三：餐饮 ¥38.21（100%）"),
        InsightFact(id: "S7", text: "账本覆盖 1 天（样本偏少，结论要谨慎）"),
    ])

    func testAcceptsInsightUsingOnlyFactNumbers() throws {
        let insight = DailyInsight(
            topic: "spending",
            headline: "本月支出比上月同期低 62%",
            detail: "餐饮占了全部 ¥38.21，账本才覆盖 1 天，先不必下结论。",
            evidenceIDs: ["S1", "S2", "S7"]
        )
        XCTAssertNoThrow(try InsightFirewall.validate(insight, facts: facts))
    }

    /// 编一个事实包里没有的金额 → 必须拒绝（这正是以前"约 ¥12,062.74"的来源）。
    func testRejectsFabricatedAmount() {
        let insight = DailyInsight(
            topic: "spending",
            headline: "本月支出 ¥12,062.74",
            detail: "主要来自餐饮。",
            evidenceIDs: ["S1"]
        )
        XCTAssertThrowsError(try InsightFirewall.validate(insight, facts: facts)) { error in
            guard case DailyInsightError.fabricatedNumber = error else {
                return XCTFail("应判为编造数字，实际：\(error)")
            }
        }
    }

    /// 引用不存在的事实编号 → 拒绝（证据必须可点开、可复核）。
    func testRejectsUnknownEvidence() {
        let insight = DailyInsight(
            topic: "spending",
            headline: "本月支出比上月低 62%",
            detail: "餐饮占 100%。",
            evidenceIDs: ["S9"]
        )
        XCTAssertThrowsError(try InsightFirewall.validate(insight, facts: facts)) { error in
            guard case DailyInsightError.unknownEvidence = error else {
                return XCTFail("应判为证据编号不存在，实际：\(error)")
            }
        }
    }

    /// 空标题/空解释（模型偶尔返回空串）→ 拒绝，让调用方回落确定性简报。
    func testRejectsEmptyOutput() {
        let insight = DailyInsight(topic: "spending", headline: " ", detail: "", evidenceIDs: ["S1"])
        XCTAssertThrowsError(try InsightFirewall.validate(insight, facts: facts))
    }

    /// topic=none 是合法的高质量输出（"今天没什么值得说的"）。
    func testAllowsNothingTopic() throws {
        let insight = DailyInsight(topic: "none", headline: "", detail: "", evidenceIDs: [])
        let result = try InsightFirewall.validate(insight, facts: facts)
        XCTAssertTrue(result.isNothing)
    }
}
