import XCTest
import YuzhangDomain
import YuzhangFinance
import YuzhangProduct

/// 「待核对」卡片的文案与按钮（纯展示逻辑）。
///
/// 铁律：这张卡是数据完整性提示——每句话都要确定、可测，不能由模型生成；
/// 带/不带撤销数据必须给出不同的行动指引（没有撤销数据时不能出现"撤销"）。
final class ActionReviewPresentationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func envelope(
        state: EnvelopeState, undoJSON: String?, reason: String? = nil, preview: String = "把 3 笔改成「餐饮」"
    ) -> ActionEnvelope {
        ActionEnvelope(
            id: ActionEnvelopeID(), capability: .categorizeBatch, intent: "批量归类",
            evidence: [EvidenceRef(kind: .fact, id: "f", label: "事实")],
            impact: ActionImpact(affectedCount: 3, amountMinorDelta: 0, summary: "批量归类"),
            previewText: preview, autonomyLevel: "confirm", payloadJSON: "{}",
            undoJSON: undoJSON, state: state, idempotencyKey: "k",
            failureReason: reason, createdAt: now, updatedAt: now,
            authorizedAt: now, verifiedAt: nil, revokedAt: nil
        )
    }

    // 第 110 轮：只有待核对的信封出卡；其它状态一律 nil（首页不画）。
    func testOnlyNeedsReviewProducesACard() {
        XCTAssertNotNil(ActionReviewCardModel.make(from: envelope(state: .needsReview, undoJSON: "{}")))
        for other in [EnvelopeState.proposed, .authorized, .executing, .verified, .failed, .expired, .revoked] {
            XCTAssertNil(ActionReviewCardModel.make(from: envelope(state: other, undoJSON: "{}")), "\(other) 不该出核对卡")
        }
    }

    // 第 111 轮：带撤销数据 → 可撤销 + 指引说"可回到执行前"。
    func testWithUndoDataOffersUndo() {
        let card = ActionReviewCardModel.make(from: envelope(
            state: .needsReview, undoJSON: "{}", reason: "读回校验异常：结果未知"
        ))!
        XCTAssertTrue(card.canUndo)
        XCTAssertTrue(card.guidance.contains("回到执行前"), card.guidance)
        XCTAssertEqual(card.preview, "把 3 笔改成「餐饮」")
        XCTAssertEqual(card.reason, "读回校验异常：结果未知")
        XCTAssertTrue(card.title.contains("待核对"), card.title)
    }

    // 第 112 轮：无撤销数据 → 不得出现"撤销"，指引必须让人去手动核对。
    func testWithoutUndoDataNeverOffersUndo() {
        let card = ActionReviewCardModel.make(from: envelope(
            state: .needsReview, undoJSON: nil,
            reason: "执行被中断（进程退出）：结果未知且无撤销数据——请手动核对相关数据"
        ))!
        XCTAssertFalse(card.canUndo)
        XCTAssertTrue(card.guidance.contains("手动核对"), card.guidance)
        XCTAssertTrue(card.title.contains("被打断"), "进程中断要有专属标题：\(card.title)")
    }

    // 第 113 轮：没有原因也不能留空（卡片上出现空行 = 用户不知道发生了什么）。
    func testMissingReasonFallsBackToHonestText() {
        let card = ActionReviewCardModel.make(from: envelope(state: .needsReview, undoJSON: "{}", reason: nil))!
        XCTAssertEqual(card.reason, "结果未知")
    }
}


/// 审计特别要求的用户侧文案：附加意图没存上时，必须如实说"账已记下"。
final class SideWriteFailureCopyTests: XCTestCase {
    // 第 124 轮：文案要点：① 账已记下（事实）② 没存上的是什么 ③ 重试安全。
    func testCopyIsHonestAboutPartialSuccess() {
        let message = RecordErrorCopy.message(
            for: RecordPipelineError.sideWriteFailed("「要报销」标记没存上：模拟")
        )
        XCTAssertTrue(message.contains("账已经记下"), message)
        XCTAssertTrue(message.contains("要报销"), message)
        XCTAssertTrue(message.contains("不会重复记账"), message)
    }
}
