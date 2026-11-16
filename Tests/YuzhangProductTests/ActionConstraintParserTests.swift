import XCTest
import Foundation
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangProduct

/// S4：从用户原话里捕获硬约束（确定性、可解释、不误伤记账）。
final class ActionConstraintParserTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    func testCapturesCapabilitySpecificConstraints() throws {
        let budget = try XCTUnwrap(ActionConstraintParser.parse("以后别自动改我的预算"))
        XCTAssertEqual(budget.memoryKey, "preference.action.budgetAdjust.disabled")
        XCTAssertEqual(budget.capability, .budgetAdjust)
        XCTAssertTrue(budget.confirmation.contains("预算"), budget.confirmation)

        let subscribe = try XCTUnwrap(ActionConstraintParser.parse("以后不要再替我处理订阅"))
        XCTAssertEqual(subscribe.memoryKey, "preference.action.subscriptionMarkCancelled.disabled")

        let memo = try XCTUnwrap(ActionConstraintParser.parse("以后不要自动分类"))
        XCTAssertEqual(memo.memoryKey, "preference.action.categorizeBatch.disabled")
    }

    func testCapturesBufferProtection() throws {
        let draft = try XCTUnwrap(ActionConstraintParser.parse("以后别动应急金"))
        XCTAssertEqual(draft.memoryKey, "constraint.buffer.protected")
        XCTAssertNil(draft.capability)
        XCTAssertTrue(draft.confirmation.contains("应急金"), draft.confirmation)
    }

    func testCapturesGlobalDisable() throws {
        let draft = try XCTUnwrap(ActionConstraintParser.parse("以后别自动动我的钱"))
        XCTAssertEqual(draft.memoryKey, "preference.action.all.disabled")
    }

    /// 记账不能被误伤：这是最重要的负向测试。
    func testDoesNotSwallowOrdinaryRecords() {
        let ordinary = [
            "别买奶茶 20",
            "以后旅游预算 5000",
            "今天午饭 35，别放辣椒",
            "存 3 万旅行基金",
            "订阅会员 25",
        ]
        for text in ordinary {
            XCTAssertNil(ActionConstraintParser.parse(text), "普通记录不能被当成约束：\(text)")
        }
    }

    /// 只有"别"但没有能力词/长期语气，不命中。
    func testRequiresCapabilityOrLongTermTone() {
        XCTAssertNil(ActionConstraintParser.parse("别再买了"))
    }

    /// 记忆值与键可被否决链路直接使用（记忆是"用户声明"）。
    func testDraftBecomesUserStatementMemory() throws {
        let draft = try XCTUnwrap(ActionConstraintParser.parse("以后别自动改我的预算"))
        let memory = draft.memory(at: now)
        XCTAssertEqual(memory.kind, .userStatement)
        XCTAssertEqual(memory.source, "user")
        XCTAssertEqual(memory.key, draft.memoryKey)
        XCTAssertEqual(memory.value, "以后别自动改我的预算")
        XCTAssertGreaterThanOrEqual(memory.confidence, 0.9)
    }
}
