import XCTest
import Foundation
@testable import YuzhangAI

/// 云端智能分类：LLM 做选择题（类目名单本机给，逐字校验），本地规则回落。
final class SmartCategorizerTests: XCTestCase {
    /// 提示词捕获（Sendable 闭包 → 静态中转；测试串行执行）
    final class PromptCapture: @unchecked Sendable {
        var content: String?
    }
    nonisolated(unsafe) static let promptCapture = PromptCapture()
    private let categories = ["餐饮", "交通", "咖啡饮品", "购物", "人情", "日用"]
    private let decoder = JSONDecoder()

    private func makeGateway(_ payload: String) -> MockLLMGateway {
        let gateway = MockLLMGateway()
        let decoder = JSONDecoder()   // 局部值，避免捕获 non-Sendable 的 self
        gateway.register(type: SmartCategorization.self) { _ in
            (try? decoder.decode(SmartCategorizationResponse.self, from: Data(payload.utf8)))
                .map { SmartCategorization(guesses: $0.guesses.map { CategoryGuess(name: $0.name, confidence: $0.confidence) }, reason: $0.reason) }
        }
        return gateway
    }

    // 与网络响应同形的解码载体（SmartCategorization 的成员初始化是 internal）
    private struct SmartCategorizationResponse: Decodable {
        struct Guess: Decodable { let name: String; let confidence: Double }
        let guesses: [Guess]
        let reason: String?
    }

    private func makeCategorizer(_ payload: String) -> SmartCategorizer {
        SmartCategorizer(gateway: makeGateway(payload))
    }

    /// 正常路径：两个逐字合法的候选，降序保留。
    func testVerbatimGuessesPassThrough() async throws {
        let result = try await makeCategorizer(#"""
        {"guesses":[{"name":"咖啡饮品","confidence":0.9},{"name":"餐饮","confidence":0.4}],"reason":"咖啡是饮品"}
        """#).categorize(text: "瑞幸 15", categories: categories, ruleHint: "咖啡饮品")
        XCTAssertEqual(result.top?.name, "咖啡饮品")
        XCTAssertEqual(result.second?.name, "餐饮")
        XCTAssertEqual(result.top?.confidence, 0.9)
    }

    /// 防火墙：幻觉类目（名单外）整条丢弃；全不合法 → 抛错回落本地规则。
    func testHallucinatedCategoriesAreDropped() async throws {
        let hallucinated = #"""
        {"guesses":[{"name":"美食","confidence":0.95},{"name":"餐饮-夜宵","confidence":0.5}],"reason":null}
        """#
        let categorizer = makeCategorizer(hallucinated)
        do {
            _ = try await categorizer.categorize(text: "烧烤 88", categories: categories, ruleHint: nil)
            XCTFail("全部是幻觉类目，应当抛错")
        } catch let error as SmartCategorizerError {
            XCTAssertEqual(error, .noVerbatimMatch)
        }
    }

    /// 降序不是模型的义务，是我们排序的义务（模型可能乱序返回）。
    func testGuessesAreSortedByConfidenceLocally() async throws {
        let result = try await makeCategorizer(#"""
        {"guesses":[{"name":"交通","confidence":0.3},{"name":"餐饮","confidence":0.8}],"reason":null}
        """#).categorize(text: "打车 26", categories: categories, ruleHint: nil)
        XCTAssertEqual(result.top?.name, "餐饮", "实际：\(String(describing: result.top))")
    }

    /// 覆盖判定：达门槛且与规则不同才覆盖；规则命中时不折腾。
    func testAdoptionThreshold() {
        let high = SmartCategorization(guesses: [CategoryGuess(name: "人情", confidence: 0.85)], reason: nil)
        let low = SmartCategorization(guesses: [CategoryGuess(name: "人情", confidence: 0.5)], reason: nil)
        XCTAssertTrue(SmartCategorizer.shouldAdopt(high, ruleCategory: "餐饮"), "高置信且与规则不同 → 覆盖")
        XCTAssertFalse(SmartCategorizer.shouldAdopt(low, ruleCategory: "餐饮"), "低置信只作备选展示")
        XCTAssertFalse(SmartCategorizer.shouldAdopt(high, ruleCategory: "人情"), "与规则一致 → 不折腾")
    }

    /// 自动采纳：高把握直接定，中把握只建议，低把握不动，与规则一致不折腾。
    ///
    /// 这条规则决定"AI 到底有没有进入记账闭环"：只有 .auto 才算 AI 替用户做了决定。
    func testAdoptionLevels() {
        // 高把握且与规则不同 → 直接归类（不再要求用户点一下）
        XCTAssertEqual(
            SmartCategorizer.adoption(confidence: 0.92, topName: "人情", ruleCategory: "餐饮"),
            .auto
        )
        // 恰好 0.85 → auto（门槛含等号）
        XCTAssertEqual(
            SmartCategorizer.adoption(confidence: 0.85, topName: "人情", ruleCategory: "餐饮"),
            .auto
        )
        // 中等把握 → 只建议
        XCTAssertEqual(
            SmartCategorizer.adoption(confidence: 0.80, topName: "人情", ruleCategory: "餐饮"),
            .suggest
        )
        // 低把握 → 不动（规则结果保留）
        XCTAssertEqual(
            SmartCategorizer.adoption(confidence: 0.40, topName: "人情", ruleCategory: "餐饮"),
            .none
        )
        // 与规则一致 → 不动（即便模型非常自信，也没有"改进"）
        XCTAssertEqual(
            SmartCategorizer.adoption(confidence: 0.99, topName: "餐饮", ruleCategory: "餐饮"),
            .none
        )
        // 规则没给出分类 → 高把握直接定
        XCTAssertEqual(
            SmartCategorizer.adoption(confidence: 0.90, topName: "餐饮", ruleCategory: nil),
            .auto
        )
    }

    // MARK: - 批量

    /// 批量：一次调用覆盖多条，顺序与输入对齐；漏答的条目返回空猜测（调用方回落规则）。
    func testBatchCoversEachItemInOrder() async throws {
        let gateway = MockLLMGateway()
        let decoder = JSONDecoder()
        gateway.register(type: SmartCategorizer.BatchResponse.self) { _ in
            try? decoder.decode(SmartCategorizer.BatchResponse.self, from: Data(#"""
            {"results":[
              {"index":2,"guesses":[{"name":"交通","confidence":0.93}],"reason":"打车"},
              {"index":1,"guesses":[{"name":"餐饮","confidence":0.9}],"reason":"午饭"}
            ]}
            """#.utf8))
        }
        let results = try await SmartCategorizer(gateway: gateway).categorizeBatch(
            texts: ["午饭 30", "打车 26", "忘了模型没答这句"],
            ruleHints: [nil, nil, nil],
            categories: categories
        )
        XCTAssertEqual(results.count, 3)
        XCTAssertEqual(results[0].top?.name, "餐饮", "第 1 条对应 index=1")
        XCTAssertEqual(results[1].top?.name, "交通", "第 2 条对应 index=2")
        XCTAssertTrue(results[2].guesses.isEmpty, "模型漏答 → 空猜测，回落本地规则")
    }

    /// 批量同样过逐字防火墙：幻觉类目整条丢弃。
    func testBatchDropsHallucinatedCategories() async throws {
        let gateway = MockLLMGateway()
        let decoder = JSONDecoder()
        gateway.register(type: SmartCategorizer.BatchResponse.self) { _ in
            try? decoder.decode(SmartCategorizer.BatchResponse.self, from: Data(#"""
            {"results":[{"index":1,"guesses":[{"name":"美食","confidence":0.99}],"reason":null}]}
            """#.utf8))
        }
        let results = try await SmartCategorizer(gateway: gateway).categorizeBatch(
            texts: ["云海肴 186"], ruleHints: [nil], categories: categories
        )
        XCTAssertTrue(results[0].guesses.isEmpty, "不在名单里的类目不许进账本")
    }

    /// 提示词必须带逐字名单约束——这是防幻觉的第一道防线。
    func testPromptCarriesVerbatimConstraint() async throws {
        let gateway = MockLLMGateway()
        gateway.register(type: SmartCategorization.self) { content in
            Self.promptCapture.content = content
            return nil   // 返回 nil → 走到 providerUnavailable，不影响断言
        }
        _ = try? await SmartCategorizer(gateway: gateway)
            .categorize(text: "午饭 30", categories: categories, ruleHint: "餐饮")
        let prompt = try XCTUnwrap(Self.promptCapture.content)
        XCTAssertTrue(prompt.contains("逐字"), "提示词要写明逐字约束：\(prompt)")
        for category in categories {
            XCTAssertTrue(prompt.contains(category), "名单类目 \(category) 必须在提示词里")
        }
    }
}
