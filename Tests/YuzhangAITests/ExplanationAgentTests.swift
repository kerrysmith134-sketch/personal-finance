import XCTest
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangAI

/// 解释层（AnalysisAgent 语言面）：数字幻觉防火墙——
/// LLM 生成文本中出现引擎数字之外的新数字 → Fail Closed 退回确定性文案。
final class ExplanationAgentTests: XCTestCase {
    private func sampleAnswer() -> FinancialAnswer {
        FinancialAnswer(
            intent: .whySpendingMore,
            headline: "按日均折算，本月支出比过去三个月平均高 18%。",
            keyMetrics: [AskMetric(label: "折算差值", valueMinor: 420_00, currency: .cny)],
            evidence: ["外卖：+¥420，贡献 66%"],
            calculations: ["当前 8 天支出 ¥1,507；基线 ¥1,087"],
            caveats: ["相关性归因，不构成因果判断"]
        )
    }

    /// LLM 用槽位模板重述 → App 替换后采用（数字没经过模型的手）。
    func testFaithfulParaphraseAccepted() async {
        let gateway = MockLLMGateway()
        gateway.register(type: ExplanationResponse.self) { _ in
            ExplanationResponse(
                headline: "这个月花得多，主要是{{e0}}。",
                detail: "折算差值{{m0}}，占比可见证据。"
            )
        }
        let agent = ExplanationAgent(gateway: gateway)
        let result = await agent.explain(sampleAnswer())
        XCTAssertTrue(result.contains("外卖"), result)
        XCTAssertTrue(result.contains("¥420"), result)
    }

    /// **旧式"忠实重述"（直接写数字）在 v2 下同样被拒**：数字对、归属错
    /// 的根源就是让数字过模型的手——即使这次数字全对，也不允许。
    func testLegacyDigitStyleIsRejectedInV2() async {
        let gateway = MockLLMGateway()
        gateway.register(type: ExplanationResponse.self) { _ in
            ExplanationResponse(
                headline: "这个月花得多，主要是外卖贡献了 66% 的增量。",
                detail: "比过去三个月平均高 18%。"
            )
        }
        let agent = ExplanationAgent(gateway: gateway)
        let result = await agent.explain(sampleAnswer())
        XCTAssertEqual(result, sampleAnswer().headline, "带裸数字的模板整条拒绝，退回确定性文案")
    }

    /// LLM 编造新数字 → 防火墙拦截，退回确定性 headline。
    func testHallucinatedNumberRejected() async {
        let gateway = MockLLMGateway()
        gateway.register(type: ExplanationResponse.self) { _ in
            ExplanationResponse(
                headline: "本月支出 3,217 元，建议每天少花 45 元。",
                detail: ""
            )
        }
        let agent = ExplanationAgent(gateway: gateway)
        let result = await agent.explain(sampleAnswer())
        XCTAssertEqual(result, sampleAnswer().headline, "3217/45 是引擎之外的数字，必须退回")
    }

    /// 网关失败 → 静默退回确定性文案（INV-18）。
    func testGatewayFailureFallsBack() async {
        let agent = ExplanationAgent(gateway: MockLLMGateway()) // 无 handler → unavailable
        let result = await agent.explain(sampleAnswer())
        XCTAssertEqual(result, sampleAnswer().headline)
    }

    /// 允许集包含 evidence/calculations/caveats 中的数字（18/420/66/1507/1087）。
    func testAllowedNumbersExtraction() {
        let allowed = ExplanationAgent.allowedNumbers(in: sampleAnswer())
        XCTAssertTrue(allowed.contains("18"))
        XCTAssertTrue(allowed.contains("420"))
        XCTAssertTrue(allowed.contains("66"))
        XCTAssertTrue(allowed.contains("1507"))
            }
}
