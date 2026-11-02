import XCTest
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangAI

/// 占位符式回答（备忘录第 8 项）：数字对、归属错的根治。
///
/// 旧防火墙只验证"数字在允许集合里"——「交通花了 ¥300」（¥300 其实是餐饮的）
/// 能原样通过。根治办法：**数字根本不过模型的手**。模型只输出模板与槽位引用，
/// 数值由 App 从确定性的 metrics/evidence 里替换；模板里出现任何裸数字 → 整条拒绝。
final class PlaceholderAnswerTests: XCTestCase {
    private var answer: FinancialAnswer {
        FinancialAnswer(
            intent: .whySpendingMore,
            headline: "餐饮是本月最大支出",
            keyMetrics: [
                .init(label: "餐饮支出", valueMinor: 30_000, currency: .cny),
                .init(label: "交通支出", valueMinor: 12_000, currency: .cny),
            ],
            evidence: ["区间：3月1日 起"],
            calculations: ["餐饮 ¥300 ÷ 总支出 ¥420 = 71%"],
            caveats: []
        )
    }

    // 第 46 轮：合法模板 → 槽位被确定性替换，数值与标签**逐字**来自 metrics。
    func testValidTemplateGetsSubstituted() throws {
        let template = ExplanationResponse(
            headline: "本月{{m0.label}}最多，共 {{m0}}。",
            detail: "其次是{{m1.label}} {{m1}}。"
        )
        let result = try ExplanationAgent.render(template, in: answer)
        XCTAssertEqual(result.headline, "本月餐饮支出最多，共 ¥300。")
        XCTAssertEqual(result.detail, "其次是交通支出 ¥120。")
    }

    // 第 47 轮：模板里出现裸数字 → 整条拒绝（归属错的载体就是这些数字）。
    func testRawDigitInTemplateIsRejected() {
        let template = ExplanationResponse(
            headline: "交通支出 {{m1}}，其实你花得最多。",
            detail: ""
        )
        // 这个例子数字来自槽位（合法），再造一个裸数字才触发拒绝：
        let bad = ExplanationResponse(
            headline: "餐饮支出 300 元，是{{m0.label}}的最大头。",
            detail: ""
        )
        XCTAssertThrowsError(try ExplanationAgent.render(bad, in: answer))
        _ = template
    }

    // 第 48 轮：未知槽位 / 越界索引 → 拒绝（宁可退回确定性文案，不留一个没替换的 {{）。
    func testUnknownOrOutOfRangeSlotsAreRejected() {
        let unknown = ExplanationResponse(headline: "参考 {{e9}}", detail: "")
        XCTAssertThrowsError(try ExplanationAgent.render(unknown, in: answer))
        let outOfRange = ExplanationResponse(headline: "{{m5}} 是大头", detail: "")
        XCTAssertThrowsError(try ExplanationAgent.render(outOfRange, in: answer))
    }

    // 第 49 轮：证据/计算行可以整行引用（里面的数字是引擎的，原样插入合法）。
    func testEvidenceAndCalculationSlots() throws {
        let template = ExplanationResponse(
            headline: "{{m0.label}}占比最高。",
            detail: "口径：{{c0}}。依据：{{e0}}。"
        )
        let result = try ExplanationAgent.render(template, in: answer)
        XCTAssertEqual(result.detail, "口径：餐饮 ¥300 ÷ 总支出 ¥420 = 71%。依据：区间：3月1日 起。")
    }

    // 第 50 轮：替换后的最终文本仍要过数字防火墙（双保险：槽位替换是机械的，
    // 但万一 metrics/evidence 之间有口径打架，最后一道闸还在）。
    func testFinalFirewallStillApplies() throws {
        let template = ExplanationResponse(
            headline: "{{m0}} 与 {{m1}} 合计 {{c0}}。",
            detail: ""
        )
        // c0 是一行计算（含 ¥420 等数字，都在允许集合内）→ 应通过。
        XCTAssertNoThrow(try ExplanationAgent.render(template, in: answer))
    }
}
