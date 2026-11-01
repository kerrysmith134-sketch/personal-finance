import XCTest
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangAI

/// 提议措辞层：AI 只能引用真实候选与真实数字，不能发明动作。
final class ActionProposalAgentTests: XCTestCase {
    private let action = ProposedAction(
        id: "dup:abc",
        kind: .reverseDuplicate,
        payload: .reverseDuplicate(target: TransactionID(), keep: TransactionID()),
        amountMinor: 3_800,
        currency: .cny,
        occurredAt: Date(timeIntervalSince1970: 1_780_000_000),
        label: "咖啡店",
        evidence: [
            "同一账户、同一金额 ¥38、同一标签「咖啡店」",
            "两笔记录相隔 1 分钟录入",
        ]
    )

    func testAcceptsMessageUsingCandidateAndFactNumbers() throws {
        let message = ActionProposalMessage(
            proposalID: "dup:abc",
            headline: "「咖啡店」可能有重复记账",
            detail: "同一金额 ¥38 相隔 1 分钟记了两次，要冲销后一笔吗？"
        )
        XCTAssertNoThrow(
            try ActionProposalAgent.validate(message, candidates: [action], fallback: action)
        )
    }

    /// 编一个候选里不存在的 id → 拒绝（AI 不能凭空造动作）。
    func testRejectsUnknownProposalID() {
        let message = ActionProposalMessage(
            proposalID: "dup:zzz", headline: "重复", detail: "¥38 记了两次"
        )
        XCTAssertThrowsError(
            try ActionProposalAgent.validate(message, candidates: [action], fallback: action)
        ) { error in
            guard case ActionProposalError.unknownProposal = error else {
                return XCTFail("应判为未知提议，实际：\(error)")
            }
        }
    }

    /// 数字必须是候选事实里的 → 编造金额拒绝。
    func testRejectsFabricatedNumber() {
        let message = ActionProposalMessage(
            proposalID: "dup:abc", headline: "重复记账 ¥99.99", detail: "相隔 1 分钟"
        )
        XCTAssertThrowsError(
            try ActionProposalAgent.validate(message, candidates: [action], fallback: action)
        ) { error in
            guard case ActionProposalError.fabricatedNumber = error else {
                return XCTFail("应判为编造数字，实际：\(error)")
            }
        }
    }

    func testRejectsEmptyText() {
        let message = ActionProposalMessage(proposalID: "dup:abc", headline: " ", detail: "")
        XCTAssertThrowsError(
            try ActionProposalAgent.validate(message, candidates: [action], fallback: action)
        )
    }

    /// 没有候选就不该生成提议（也不该调用模型）。
    func testNoCandidatesReturnsNil() async throws {
        let gateway = MockLLMGateway()
        let agent = ActionProposalAgent(gateway: gateway)
        let result = try await agent.propose(candidates: [])
        XCTAssertNil(result)
    }

    // MARK: - 归类类提议

    private var classifyAction: ProposedAction {
        ProposedAction(
            id: "uncat:云海肴",
            kind: .classifyUncategorized,
            payload: .classifyUncategorized(transactions: [TransactionID()]),
            amountMinor: 18_600,
            currency: .cny,
            occurredAt: Date(timeIntervalSince1970: 1_780_000_000),
            label: "云海肴",
            evidence: ["「云海肴」有 3 笔支出没有分类，合计 ¥186"]
        )
    }

    func testClassifyAcceptsCategoryFromLocalList() throws {
        let message = ActionProposalMessage(
            proposalID: "uncat:云海肴",
            headline: "「云海肴」还有 3 笔没分类",
            detail: "合计 ¥186，要我记为「餐饮」吗？",
            categoryName: "餐饮"
        )
        XCTAssertNoThrow(try ActionProposalAgent.validate(
            message, candidates: [classifyAction], categories: ["餐饮", "交通", "日常"], fallback: classifyAction
        ))
    }

    /// 幻觉类目 → 拒绝（与 SmartCategorizer 同一道防线：类目是外键）。
    func testClassifyRejectsUnknownCategory() {
        let message = ActionProposalMessage(
            proposalID: "uncat:云海肴",
            headline: "「云海肴」还有 3 笔没分类",
            detail: "合计 ¥186。",
            categoryName: "美食"
        )
        XCTAssertThrowsError(try ActionProposalAgent.validate(
            message, candidates: [classifyAction], categories: ["餐饮", "交通"], fallback: classifyAction
        )) { error in
            guard case ActionProposalError.unknownCategory = error else {
                return XCTFail("应判为未知分类，实际：\(error)")
            }
        }
    }

    /// 没给分类也不许通过——否则按钮点了不知道写什么。
    func testClassifyRequiresCategory() {
        let message = ActionProposalMessage(
            proposalID: "uncat:云海肴", headline: "还有 3 笔没分类", detail: "合计 ¥186。",
            categoryName: nil
        )
        XCTAssertThrowsError(try ActionProposalAgent.validate(
            message, candidates: [classifyAction], categories: ["餐饮"], fallback: classifyAction
        ))
    }
}
