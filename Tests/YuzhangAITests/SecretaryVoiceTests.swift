import XCTest
import Foundation
@testable import YuzhangAI

/// 秘书语气（U5）：LLM 把引擎结论说暖，但**一个数字都不许新增**。
/// Fail Closed：网关挂了/数字幻觉/空文案 → nil，调用方保留引擎原文。
final class SecretaryVoiceTests: XCTestCase {
    /// 提示词捕获（Sendable 闭包 → 静态中转；测试串行执行）
    final class PromptCapture: @unchecked Sendable {
        var content: String?
    }
    nonisolated(unsafe) static let promptCapture = PromptCapture()

    private func makeVoice(_ payload: String?) -> SecretaryVoice {
        let gateway = MockLLMGateway()
        let decoder = JSONDecoder()
        gateway.register(type: SecretaryVoice.Wording.self) { content in
            Self.promptCapture.content = content
            guard let payload else { return nil }   // nil → providerUnavailable
            return try? decoder.decode(SecretaryVoice.Wording.self, from: Data(payload.utf8))
        }
        return SecretaryVoice(gateway: gateway)
    }

    /// 正常路径：重述通过，且不引入新数字。
    func testRephrasePassesThroughCleanWording() async {
        let voice = makeVoice(#"""
        {"title":"外卖这周花得有点快","detail":"已经 420 元，比上月同期多了四成——明天自己煮一顿就追回来了"}
        """#)
        // 输入数字：420；"四成"是文字不是数字。输出没有新数字 → 通过
        let wording = await voice.rephrase(
            title: "「外卖」比上月同期高 40%",
            detail: "本月至今 ¥420，上月同期 ¥300"
        )
        XCTAssertNotNil(wording)
        XCTAssertEqual(wording?.title, "外卖这周花得有点快")
    }

    /// **防火墙**：输出冒出输入没有的数字（999）→ 整条拒绝，退回原文。
    func testRephraseRejectsNewNumbers() async {
        let voice = makeVoice(#"""
        {"title":"外卖花得多","detail":"已经 999 元了，注意一下"}
        """#)
        let wording = await voice.rephrase(
            title: "「外卖」比上月同期高 40%",
            detail: "本月至今 ¥420，上月同期 ¥300"
        )
        XCTAssertNil(wording, "引入引擎之外的数字必须退回原文")
    }

    /// 网关不可用（无 Key/离线）→ nil：INV-18，确定性文案永远在。
    func testGatewayFailureReturnsNil() async {
        let voice = makeVoice(nil)
        let wording = await voice.rephrase(title: "标题", detail: "细节 100")
        XCTAssertNil(wording)
    }

    /// 铁律必须写进提示词（防幻觉的第一道防线）。
    func testPromptCarriesNumericLaw() async throws {
        let gateway = MockLLMGateway()
        gateway.register(type: SecretaryVoice.Wording.self) { content in
            Self.promptCapture.content = content
            return nil
        }
        _ = await SecretaryVoice(gateway: gateway).rephrase(title: "标题", detail: "细节 100")
        let prompt = try XCTUnwrap(Self.promptCapture.content)
        XCTAssertTrue(prompt.contains("100"), "输入的引擎数字要在提示词里（也是允许集来源）")
    }

    /// 周报归纳：干净输出通过；新数字拒绝。
    func testWeeklySummaryFirewall() async {
        let voice = makeWeekly("这周支出比上周多了 30%，主要是外卖；存钱进度没落下，稳稳的。")
        let summary = await voice.summarizeWeekly(
            weekLabel: "10/20–10/26",
            sections: [("支出", ["本周支出 ¥1,200，比上周多 30%"]), ("目标", ["旅行基金已存 40%"])]
        )
        XCTAssertNotNil(summary, "归纳里只有 30% 这一个输入数字，应通过")
    }

    /// 归纳冒出新数字 → nil（页面不显示归纳段）。
    func testWeeklySummaryRejectsNewNumbers() async {
        let voice = makeWeekly("这周花了 1,500 元，比上周多 30%。")
        let summary = await voice.summarizeWeekly(
            weekLabel: "10/20–10/26",
            sections: [("支出", ["本周支出 ¥1,200，比上周多 30%"])]
        )
        XCTAssertNil(summary, "1,500 是编造的数字，整段不得显示")
    }

    /// 周报归纳的 schema 是 internal 的 WeeklySummaryResponse，用 @testable 注册桩。
    private func makeWeekly(_ summary: String?) -> SecretaryVoice {
        let gateway = MockLLMGateway()
        gateway.register(type: SecretaryVoice.WeeklySummaryResponse.self) { _ in
            summary.map { SecretaryVoice.WeeklySummaryResponse(summary: $0) }
        }
        return SecretaryVoice(gateway: gateway)
    }
}
