import XCTest
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangAI

/// 第 74-78 轮：auto-adopt 之后的**学习闭环污染**（真缺陷）。
///
/// 缺陷链：auto-adopt 只改 `resolvedCategoryID`，不改 `extraction.category`。
/// 学习事件的 before 取自 `extraction.category`——于是 AI 改判「其他→餐饮」、
/// 用户**确认同意**（一个字没改）时，事件记成「其他→餐饮」的一次纠正：
/// ① 用户同意被算成"用户改了"（修改率虚高，标定数据失真）；
/// ② 被归咎的预测是**规则**的，不是 AI 的——两条学习通道全被污染。
final class AutoAdoptLearningLoopTests: XCTestCase {
    private let dining = CategoryRecord(id: CategoryID(), name: "餐饮")
    private let other = CategoryRecord(id: CategoryID(), name: "其他")

    private func draft(ruleCategory: String?) -> TransactionDraft {
        TransactionDraft(
            extraction: TransactionExtraction(
                amount: MoneyCandidate(minorUnits: 3_500, currency: .cny, confidence: FieldConfidence(0.9)),
                category: ruleCategory,
                type: .expense,
                confidence: FieldConfidence(0.6)
            ),
            resolvedCategoryID: ruleCategory == nil ? nil : other.id,
            type: .expense
        )
    }

    private func adoption(top: String, confidence: Double) -> SmartCategorization {
        SmartCategorization(
            guesses: [CategoryGuess(name: top, confidence: confidence)],
            reason: "比规则更有把握"
        )
    }

    // 第 74 轮：auto-adopt 必须把**展示给用户的预测**（extraction.category）同步为 AI 分类——
    // 否则确认卡的"预测"与学习事件的"before"是两个东西。
    func testAutoAdoptUpdatesDisplayedPrediction() throws {
        var draft = draft(ruleCategory: "其他")
        draft = try SmartCategorizer.apply(
            adoption(top: "餐饮", confidence: 0.92), to: draft, categories: [dining, other]
        )
        XCTAssertEqual(draft.resolvedCategoryID, dining.id, "落库分类换成 AI 的")
        XCTAssertEqual(draft.presentedCategoryName, "餐饮",
                       "展示给用户的预测也要同步（学习 before 的唯一来源）")
        XCTAssertEqual(draft.extraction.category, "其他",
                       "原始抽取不可改写（审计不变量）")
        XCTAssertTrue(draft.notes.contains { $0.contains("AI 归为") }, "自动决定必须可见")
    }

    // 第 75 轮：**学习闭环一致性**——auto-adopt 后用户确认同意，不得记录为纠正。
    func testConfirmingAutoAdoptedCategoryIsNotACorrection() throws {
        var draft = draft(ruleCategory: "其他")
        draft = try SmartCategorizer.apply(
            adoption(top: "餐饮", confidence: 0.92), to: draft, categories: [dining, other]
        )
        let event = CorrectionSensor.observe(
            predicted: draft.extraction,
            confirmed: .init(
                amountMinor: 3_500, categoryName: "餐饮", merchantName: nil, type: .expense,
                aiProposedAmount: true, aiProposedCategory: true,
                aiProposedMerchant: false, aiProposedType: true, learnedKeyword: nil,
                displayedCategoryName: draft.presentedCategoryName
            ),
            occurredAt: Date(timeIntervalSince1970: 1_780_000_000), modality: .text
        )
        let categoryChanges = event.changes.filter { $0.field.contains("category") && $0.before != $0.after }
        XCTAssertTrue(categoryChanges.isEmpty,
                      "用户同意 AI 的判断不是纠正：\(event.changes)")
    }

    // 第 76 轮：auto-adopt 后用户**真的改了** → before 必须是 AI 的分类（不是规则的）。
    func testRealCorrectionAfterAutoAdoptRecordsAIPrediction() throws {
        var draft = draft(ruleCategory: "其他")
        draft = try SmartCategorizer.apply(
            adoption(top: "餐饮", confidence: 0.92), to: draft, categories: [dining, other]
        )
        let event = CorrectionSensor.observe(
            predicted: draft.extraction,
            confirmed: .init(
                amountMinor: 3_500, categoryName: "交通", merchantName: nil, type: .expense,
                aiProposedAmount: true, aiProposedCategory: true,
                aiProposedMerchant: false, aiProposedType: true, learnedKeyword: nil,
                displayedCategoryName: draft.presentedCategoryName
            ),
            occurredAt: Date(timeIntervalSince1970: 1_780_000_000), modality: .text
        )
        let change = event.changes.first { $0.field.contains("category") && $0.before != $0.after }
        XCTAssertEqual(change?.before, "餐饮", "被归咎的预测必须是 AI 的，不是规则的")
        XCTAssertEqual(change?.after, "交通")
    }

    // 第 77 轮：suggest 路径（点「采纳」那一刻）同样要同步预测值——
    // 采纳前用户改分类 = 对规则的纠正；采纳后改 = 对 AI 的纠正。两者语义不同。
    func testSuggestAdoptionUpdatesDisplayedPrediction() throws {
        var draft = draft(ruleCategory: "其他")
        draft = try SmartCategorizer.apply(
            adoption(top: "餐饮", confidence: 0.8), to: draft, categories: [dining, other]
        )
        // suggest：落库分类**不变**（等人点头），但 pendingAIRecommendation 挂上。
        XCTAssertEqual(draft.resolvedCategoryID, other.id)
        XCTAssertEqual(draft.pendingAIRecommendation, dining.id)
        // 关键差异：采纳动作本身由 updatePendingDraft 完成，届时调用
        // `adoptSuggestedCategory`（见 App 层接线）同步预测值——这里验证纯函数部分。
        let adopted = SmartCategorizer.adoptSuggested(draft, categoryName: "餐饮")
        XCTAssertEqual(adopted.resolvedCategoryID, dining.id)
        XCTAssertEqual(adopted.presentedCategoryName, "餐饮")
        XCTAssertEqual(adopted.pendingAIRecommendation, nil, "采纳后建议清空")
    }

    // 第 78 轮：措辞纪律——note 里的把握百分比取整后不该出现 ".0"。
    func testAdoptionNoteFormatting() throws {
        var draft = draft(ruleCategory: nil)
        draft = try SmartCategorizer.apply(
            adoption(top: "餐饮", confidence: 0.9), to: draft, categories: [dining, other]
        )
        let note = draft.notes.first { $0.contains("AI 归为") } ?? ""
        XCTAssertTrue(note.contains("90%"), note)
        XCTAssertFalse(note.contains("90.0%"), note)
    }
}
