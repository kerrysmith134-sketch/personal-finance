import XCTest
import os
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangAI

// TransactionAgent：云端补全合并策略 + 降级路径（INV-18）。
// LLM 一律 Mock —— 模型随机性绝不进入测试不确定性（docs/06 §1）。

final class TransactionAgentTests: XCTestCase {
    /// 本地能高置信解析 → 不应调用云端。
    func testHighConfidenceSkipsCloud() async {
        let gateway = MockLLMGateway()
        let called = OSAllocatedUnfairLock(initialState: false)
        gateway.register(type: LLMExtractionResponse.self) { _ in
            called.withLock { $0 = true }
            return nil
        }
        let agent = TransactionAgent(gateway: gateway)
        let extraction = await agent.extract("星巴克 35")
        XCTAssertFalse(called.withLock { $0 }, "高置信度不应触发云端补全")
        XCTAssertEqual(extraction.merchant, "星巴克")
    }

    /// 低置信度（用高阈值配置模拟）+ 云端可用 → LLM 只填空缺字段，不覆盖本地结果（合并策略冻结）。
    func testCloudFillsOnlyMissingFields() async {
        let gateway = MockLLMGateway()
        gateway.register(type: LLMExtractionResponse.self) { input in
            XCTAssertTrue(input.contains("买了个东西")) // 确认收到的是原始输入
            return LLMExtractionResponse(
                amountMinor: 1234, currency: "CNY",
                merchant: "某某商店", category: "数码",
                type: "income", note: "同事拼单", confidence: 0.9
            )
        }
        // 阈值 0.99 → 本地 0.95 也强制触发云端（模拟低置信度路径）
        let agent = TransactionAgent(gateway: gateway, config: NLParserConfig(cloudThreshold: 0.99))
        let extraction = await agent.extract("买了个东西 45")
        // 本地已有字段 → 不被 LLM 覆盖（金额 45、类型 expense、动宾商户「东西」）
        XCTAssertEqual(extraction.amount?.minorUnits, 4_500)
        XCTAssertEqual(extraction.merchant, "东西")
        XCTAssertEqual(extraction.type, .expense)
        // 本地为 nil 的字段被补全（分类、备注）
        XCTAssertEqual(extraction.category, "数码")
        XCTAssertEqual(extraction.note, "同事拼单")
        XCTAssertGreaterThanOrEqual(extraction.confidence.value, 0.7)
    }

    /// 云端失败/超时 → 静默回落本地解析（INV-18：AI 死了记账不能死）。
    func testCloudFailureFallsBackToLocal() async {
        let gateway = MockLLMGateway() // 未注册任何 handler → providerUnavailable
        let agent = TransactionAgent(gateway: gateway, config: NLParserConfig(cloudThreshold: 0.99))
        let extraction = await agent.extract("买了个东西 45")
        XCTAssertEqual(extraction.amount?.minorUnits, 4_500, "云端失败必须回落本地结果")
        XCTAssertEqual(extraction.type, .expense)
    }

    /// 未配置云端（nil gateway）→ 永远本地。
    func testNilGatewayIsLocalOnly() async {
        let agent = TransactionAgent(gateway: nil, config: NLParserConfig(cloudThreshold: 0.99))
        let extraction = await agent.extract("买了个东西 45")
        XCTAssertEqual(extraction.amount?.minorUnits, 4_500)
    }

    /// 合并策略：非法字段被丢弃（金额负数 / 类型未知 / 币种不合法）。
    func testMergeRejectsInvalidCloudFields() {
        let local = TransactionExtraction(
            amount: MoneyCandidate(minorUnits: 4_500, currency: .cny, confidence: FieldConfidence(0.55)),
            type: .expense,
            confidence: FieldConfidence(0.55)
        )
        let merged = TransactionAgent.merge(
            local: local,
            cloud: LLMExtractionResponse(
                amountMinor: -100, currency: "XXX",
                merchant: "商户", category: nil,
                type: "gambling", note: nil, confidence: 0.99
            ),
            config: .standard
        )
        // 本地金额不被非法云端金额覆盖（负数 + 不合法币种）
        XCTAssertEqual(merged.amount?.minorUnits, 4_500)
        XCTAssertEqual(merged.amount?.currency, .cny)
        XCTAssertEqual(merged.merchant, "商户")
        // 非法类型字符串被丢弃，保留本地类型
        XCTAssertEqual(merged.type, .expense)
    }

    /// OpenAI 兼容 Provider：内容提取 + 载荷解码（不发真实网络请求）。
    func testOpenAIResponseDecoding() throws {
        let json = #"{"choices":[{"message":{"content":"{\"merchant\":\"星巴克\"}"}}]}"#
        let content = try OpenAICompatibleProvider.contentString(from: Data(json.utf8))
        let payload = try OpenAICompatibleProvider.decodePayload(content, as: Payload.self)
        XCTAssertEqual(payload.merchant, "星巴克")
    }

    private struct Payload: Codable, Sendable { let merchant: String }
}
