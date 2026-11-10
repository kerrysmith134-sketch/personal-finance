import XCTest
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangAI

/// 第 61-65 轮：把占位符范式铺满 AI 面——洞察卡与提议卡的数字同样不过模型的手。
///
/// v1 的防火墙只验"数字在事实里"：「外卖比上周多 ¥300」（¥300 其实是打车的）
/// 能通过。与 ExplanationAgent v2 同一根治：模型只给模板，App 替换事实行原文。
final class PlaceholderRolloutTests: XCTestCase {
    private let facts = InsightFacts(facts: [
        InsightFact(id: "S1", text: "本月至今支出 ¥38.21，基线 ¥100，差额 -62%"),
        InsightFact(id: "S2", text: "构成前三：打车 ¥30（79%）"),
        InsightFact(id: "S7", text: "账本覆盖 3 天（样本偏少）"),
    ])

    // MARK: - 每日洞察

    // 第 61 轮：合法模板 → 槽位替换为**被引用事实行**的原文。
    func testInsightTemplateSubstitutesCitedFacts() throws {
        let template = DailyInsight(
            topic: "spending",
            headline: "打车是本月最大头",
            detail: "{{S2}}；{{S1}}。",
            evidenceIDs: ["S1", "S2"]
        )
        let rendered = try DailyInsightAgent.renderTemplates(template, facts: facts)
        XCTAssertEqual(rendered.detail, "构成前三：打车 ¥30（79%）；本月至今支出 ¥38.21，基线 ¥100，差额 -62%。")
        XCTAssertEqual(rendered.headline, "打车是本月最大头")
    }

    // 第 62 轮：三类坏模板全拒——裸数字、没引用却使用、不存在的槽位。
    func testBadInsightTemplatesAreRejected() {
        // 裸数字（数字还在模型手里 = 归属错的可能回来了）
        let rawDigit = DailyInsight(
            topic: "spending", headline: "支出 ¥38.21 比基线低", detail: "",
            evidenceIDs: ["S1"]
        )
        XCTAssertThrowsError(try DailyInsightAgent.renderTemplates(rawDigit, facts: facts))
        // 用了没引用的事实（引用列表是模型自己声明的"我看了什么"，不一致就不可信）
        let uncited = DailyInsight(
            topic: "spending", headline: "打车占大头", detail: "{{S2}}", evidenceIDs: ["S1"]
        )
        XCTAssertThrowsError(try DailyInsightAgent.renderTemplates(uncited, facts: facts))
        // 不存在的槽位
        let ghost = DailyInsight(
            topic: "spending", headline: "x", detail: "{{S9}}", evidenceIDs: ["S1", "S9"]
        )
        XCTAssertThrowsError(try DailyInsightAgent.renderTemplates(ghost, facts: facts))
    }

    // 第 63 轮：topic=none 仍合法（"今天没什么值得说"），空模板不替换。
    func testNoneTopicStaysValid() throws {
        let nothing = DailyInsight(topic: "none", headline: "", detail: "", evidenceIDs: [])
        let rendered = try DailyInsightAgent.renderTemplates(nothing, facts: facts)
        XCTAssertTrue(rendered.isNothing)
    }

    // MARK: - 可执行提议

    private var candidate: ProposedAction {
        ProposedAction(
            id: "dup:x", kind: .reverseDuplicate,
            payload: .reverseDuplicate(target: TransactionID(), keep: TransactionID()),
            amountMinor: 3_800, currency: .cny,
            occurredAt: Date(timeIntervalSince1970: 1_780_000_000),
            label: "咖啡店",
            evidence: ["同一金额 ¥38、同一标签「咖啡店」", "两笔相隔 1 分钟录入"]
        )
    }

    // 第 64 轮：提议模板 {{E0}} → 证据行原文；裸数字拒绝。
    func testProposalTemplateSubstitutesEvidence() throws {
        let good = ActionProposalMessage(
            proposalID: "dup:x",
            headline: "「咖啡店」可能有重复记账",
            detail: "{{E0}}，{{E1}}。要冲销后一笔吗？",
            categoryName: nil
        )
        let rendered = try ActionProposalAgent.renderTemplates(good, candidate: candidate)
        XCTAssertEqual(
            rendered.detail,
            "同一金额 ¥38、同一标签「咖啡店」，两笔相隔 1 分钟录入。要冲销后一笔吗？"
        )
        let rawDigit = ActionProposalMessage(
            proposalID: "dup:x",
            headline: "两笔 ¥38 相隔 1 分钟，建议冲销",
            detail: "",
            categoryName: nil
        )
        XCTAssertThrowsError(try ActionProposalAgent.renderTemplates(rawDigit, candidate: candidate))
    }

    // 第 65 轮：归类提议的 categoryName 校验在渲染之后仍然生效（分类是外键，单独一道闸）。
    func testCategoryValidationSurvivesRendering() {
        let classify = ProposedAction(
            id: "uncat:x", kind: .classifyUncategorized,
            payload: .classifyUncategorized(transactions: [TransactionID()]),
            amountMinor: 1_000, currency: .cny,
            occurredAt: Date(timeIntervalSince1970: 1_780_000_000),
            label: "便利店", evidence: ["有 3 笔未分类，合计 ¥30"]
        )
        let good = ActionProposalMessage(
            proposalID: "uncat:x", headline: "便利店还没分类", detail: "{{E0}}，要我记为「餐饮」吗？",
            categoryName: "餐饮"
        )
        XCTAssertNoThrow(try ActionProposalAgent.renderTemplates(good, candidate: classify))
        // 幻觉类目照样拒（渲染不改变这道闸）。
        let hallucinated = ActionProposalMessage(
            proposalID: "uncat:x", headline: "便利店还没分类", detail: "{{E0}}",
            categoryName: "美食"
        )
        XCTAssertThrowsError(try ActionProposalAgent.validate(
            hallucinated, candidates: [classify], categories: ["餐饮"], fallback: classify
        ))
    }
}
