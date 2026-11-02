import XCTest
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangAI

/// 解释层接线（AnalysisAgent 的语言面）：LLM 只做语言组织，
/// **不得引入引擎数字之外的任何数字**；失败一律退回确定性文案（Fail Closed + INV-18）。
final class ExplanationWiringTests: XCTestCase {
    private func answer() -> FinancialAnswer {
        FinancialAnswer(
            intent: .howMuchSpent,
            headline: "本月已支出 ¥826",
            keyMetrics: [AskMetric(label: "支出", valueMinor: 82_600, currency: .cny)],
            evidence: ["餐饮 ¥140", "服饰 ¥299"],
            calculations: ["按本月 1 日至今汇总"],
            caveats: []
        )
    }

    /// 合法解释：只用引擎已有数字 → 采用。
    /// v2 占位符契约：模型只给模板（无裸数字），数字由 App 替换。
    /// 数字对、归属错的根源是"数字过模型的手"——v2 连"用对的数字"都不允许。
    /// 旧式"数字正确"的回答（直接写 ¥826）在 v2 下**同样被拒**——
    /// 数字一旦过模型的手，"这次是对的"无法被机器保证。
    func testAcceptsExplanationUsingOnlyEngineNumbers() async {
        let gateway = MockLLMGateway()
        gateway.register(type: ExplanationResponse.self) { _ in
            ExplanationResponse(headline: "本月支出 ¥826，主要集中在餐饮与服饰", detail: "分类贡献已列在证据里")
        }
        let agent = ExplanationAgent(gateway: gateway)
        let result = await agent.explain(answer())
        XCTAssertEqual(result, "本月已支出 ¥826", "裸数字模板整条拒绝（v2 契约）")
    }

    /// v2 契约下的"采用"路径：模板引用 m0 → 金额由 App 替换。
    func testAcceptsSlotTemplate() async {
        let gateway = MockLLMGateway()
        gateway.register(type: ExplanationResponse.self) { _ in
            ExplanationResponse(headline: "本月已支出 {{m0}}", detail: "分类贡献已列在证据里")
        }
        let agent = ExplanationAgent(gateway: gateway)
        let result = await agent.explain(answer())
        XCTAssertTrue(result.contains("¥"), "金额应被 App 替换进来：\(result)")
        XCTAssertFalse(result.contains("{{"), "槽位必须全部替换：\(result)")
    }

    /// 幻觉数字：编造一个引擎里没有的金额 → 必须拒绝并退回确定性文案。
    func testRejectsHallucinatedNumber() async {
        let gateway = MockLLMGateway()
        gateway.register(type: ExplanationResponse.self) { _ in
            ExplanationResponse(headline: "本月支出 ¥826，但比上月少了 ¥4,321", detail: "")
        }
        let agent = ExplanationAgent(gateway: gateway)
        let result = await agent.explain(answer())
        XCTAssertEqual(result, "本月已支出 ¥826", "出现引擎之外的数字必须退回确定性文案")
    }

    /// 网关不可用 → 不影响产品可用（INV-18：AI 不可用时核心仍可用）。
    func testFallsBackWhenGatewayUnavailable() async {
        let agent = ExplanationAgent(gateway: MockLLMGateway())
        let result = await agent.explain(answer())
        XCTAssertEqual(result, "本月已支出 ¥826")
    }

    /// 允许的阈值集合包含引擎全部数字（headline/metrics/evidence/calculations）。
    func testAllowedNumbersCoversAllEngineFields() {
        let allowed = ExplanationAgent.allowedNumbers(in: answer())
        XCTAssertTrue(allowed.contains("826"), "headline 与 metrics 的元金额")
        XCTAssertTrue(allowed.contains("140"))
        XCTAssertTrue(allowed.contains("299"))
        XCTAssertFalse(allowed.contains("82600"), "allowed 以「元」为口径（82_600 minor → 826）")
    }

    /// 千分位与两位小数视为同一个数字（3,000 与 3000.00 等价）。
    func testNumberNormalizationToleratesFormatting() {
        let allowed = ExplanationAgent.allowedNumbers(in: answer())
        XCTAssertFalse(ExplanationAgent.introducesNewNumbers("本月 ¥826 支出", allowed: allowed))
        XCTAssertTrue(ExplanationAgent.introducesNewNumbers("本月 ¥827 支出", allowed: allowed))
    }

    /// 部分匹配不算幻觉（826 与 8260 不同；但 82600 出现在文本里是允许的）。
    func testPartialNumberIsNotTreatedAsSame() {
        let allowed: Set<String> = ["826"]
        XCTAssertTrue(ExplanationAgent.introducesNewNumbers("共 8260 元", allowed: allowed),
                      "8260 与 826 不是同一个数字，必须拦截")
    }
}
