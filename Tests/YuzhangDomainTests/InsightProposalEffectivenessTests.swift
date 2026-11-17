import XCTest
@testable import YuzhangDomain

/// **提案是否真的改变了行为**（TDD，最后一轮）。
///
/// ## 为什么必须有这个区分
///
/// 用户选择了"先攒数据、不接自动应用"。于是当下的真实情况是：
/// 用户点「采纳」只是**记下这次改动**，而"改路由/改提示"这些动作**还没接线**。
///
/// 如果不把这件事说清楚，回测会给出**误导性结论**：
/// 它问的是"采纳之后出错率有没有下降"，而行为根本没变 → 永远报"没看到改进"。
/// 用户会以为自己采纳的东西无效，而实际是**还没生效**。
///
/// 所以提案要能自述"我现在真的能改变行为吗"。这既是诚实，也是后续接线的清单。

final class InsightProposalEffectivenessTests: XCTestCase {

    /// `inform` 是唯一**天然生效**的动作：它只是把发现告诉用户，不依赖任何接线。
    func testInformIsNaturallyEffective() {
        XCTAssertTrue(Insight.Proposal.Action.inform.isWiredUp,
                      "「只提示」不需要任何接线，它本身就是行为")
    }

    /// 其余动作**都还没接线**（这就是"先攒数据"阶段的真实状态）。
    ///
    /// 这条断言在接线之后应当被**故意改掉**——它是一份"待办清单"，不是永恒真理。
    /// 写在测试里而不是注释里，就是为了接线时会被提醒到。
    func testUnwiredActionsAreExplicitlyMarkedAsPending() {
        let unwired: [Insight.Proposal.Action] = [
            .adjustRouting(field: "amount", tier: "on-device"),
            .adjustCapture(method: "voice"),
            .proposeMemory(key: "k"),
        ]
        for action in unwired {
            XCTAssertFalse(action.isWiredUp, "\(action) 目前还没接线——界面必须如实说明")
        }
        // 2026-11-17：收窄已学映射已经接线（采纳会真的删除该映射），
        // 所以它从"待办清单"里移出——这份清单本就会随接线而缩短。
        XCTAssertTrue(Insight.Proposal.Action.narrowLearnedMapping(keyword: "x").isWiredUp)
    }

    /// 用户能看懂"采纳了但还没生效"，而不是以为它无效。
    func testProposalExplainsWhetherItTakesEffectNow() {
        let pending = Insight.Proposal(
            action: .adjustRouting(field: "amount", tier: "on-device"),
            expectedEffect: .fieldCorrectionRate, target: 0.3, measuredField: "amount"
        )
        let text = pending.effectivenessNote
        XCTAssertTrue(text.contains("还没") || text.contains("记录"),
                      "要说清'目前只记录、还没生效'：\(text)")

        let live = Insight.Proposal(
            action: .inform, expectedEffect: .fieldCorrectionRate, target: 0.3
        )
        XCTAssertFalse(live.effectivenessNote.contains("还没"),
                       "天然生效的动作不该说'还没生效'：\(live.effectivenessNote)")
    }

    /// 回测结论要能区分"没改进"与"还没生效"——
    /// 否则用户看到"没看到改进"会以为自己的采纳白费了。
    func testBacktestVerdictDistinguishesNotImprovedFromNotYetWired() {
        // 两侧窗口都要有足够样本，否则只会得到 `insufficientEvidence`，测不到这条
        // （实测踩到：把事件全放在分界线之后就变成"证据不足"）。
        let appliedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let events = (0..<8).map { index in
            LearningEvent(
                occurredAt: appliedAt.addingTimeInterval(-Double(index + 1) * 60),
                subject: .utterance,
                changes: [FieldChange(field: "amount", before: "1", after: "2", origin: .aiPrediction)],
                provenance: .observation, modality: .voice
            )
        } + (0..<8).map { index in
            LearningEvent(
                occurredAt: appliedAt.addingTimeInterval(Double(index + 1) * 60),
                subject: .utterance,
                // 改动后仍是同样的出错率（行为没变）→ 达不到 target
                changes: [FieldChange(field: "amount", before: "1", after: "2", origin: .aiPrediction)],
                provenance: .observation, modality: .voice
            )
        }
        // 改动后没变差、也没达标 → notImproved（但这不是"白费"，是"还没生效"）
        let result = Backtester.evaluate(
            insightID: "field.amount", events: events, appliedAt: appliedAt,
            measuredField: "amount", target: 0.01
        )
        XCTAssertEqual(result.verdict, .notImproved)
        // 结论本身不该撒谎；由**提案**的 effectivenessNote 承担"还没生效"的说明
        XCTAssertFalse(result.shouldRevert)
    }
}
