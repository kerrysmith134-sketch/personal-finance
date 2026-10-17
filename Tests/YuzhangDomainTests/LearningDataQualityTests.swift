import XCTest
@testable import YuzhangDomain

/// **进料口本身的质量**（TDD）。
///
/// 处在"攒数据"阶段时，最该防的是两种**静默失败**：
/// 根本没记（依赖没接上）、记了但脏（把用户自己的操作算成 AI 的错）。
/// 两种都不报错、不崩、不影响账目，只会让系统"永远学不到东西"或"学出错规律"。
final class LearningDataQualityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func event(
        _ modality: LearningEvent.Modality,
        field: String = "amount",
        aiSaid: String? = "35",
        userSaid: String? = "53",
        origin: FieldChange.Origin = .aiPrediction,
        at offset: TimeInterval = 0
    ) -> LearningEvent {
        LearningEvent(
            occurredAt: now.addingTimeInterval(offset), subject: .utterance,
            changes: [FieldChange(field: field, before: aiSaid, after: userSaid, origin: origin)],
            provenance: .observation, modality: modality
        )
    }

    // MARK: 静默失败 1：根本没接上

    /// **零观察必须被显式识别为"不正常"**。
    ///
    /// 这是最危险的状态：界面一切正常，只是永远学不到东西。
    /// 如果这里只是显示"样本还不够"，用户（和开发者）会一直等一个永远不会来的结论。
    func testNoEventsIsFlaggedAsDisconnectedNotAsInsufficientSample() {
        let review = LearningDataQuality.review(events: [])
        XCTAssertTrue(review.looksDisconnected)
        let guidance = LearningDataQuality.guidance(for: review)
        XCTAssertTrue(guidance.contains("不正常"), "要说清这是异常，而不是'样本不够'：\(guidance)")
    }

    /// 只有"非 AI 参与"的事件也算没接上——它们不是监督信号。
    func testEventsWithoutAIFieldsAreNotCountedAsSignal() {
        let events = (0..<20).map { _ in
            event(.voice, origin: .rule)   // 规则给的字段被改，不构成 AI 的监督信号
        }
        let review = LearningDataQuality.review(events: events)
        XCTAssertEqual(review.totalEvents, 20)
        XCTAssertEqual(review.signalEvents, 0)
        XCTAssertTrue(review.looksDisconnected, "一条 AI 信号都没有 = 进料口没通")
    }

    // MARK: 静默失败 2：记了但脏

    /// 观察全挤在一瞬间 → 多半是导入/测试数据，不是真实习惯。
    func testBurstyDataIsFlagged() {
        let events = (0..<10).map { index in
            event(.voice, at: Double(index) * 0.1)   // 1 秒内 10 条
        }
        let review = LearningDataQuality.review(events: events)
        XCTAssertTrue(review.looksBursty)
        XCTAssertTrue(LearningDataQuality.guidance(for: review).contains("集中"),
                      "要说清这批数据不像真实习惯")
    }

    /// 跨天正常使用**不该**被判为突发。
    func testSpreadOverDaysIsNotBursty() {
        let events = (0..<10).map { index in
            event(.voice, at: Double(index) * 86_400)   // 每天一条
        }
        let review = LearningDataQuality.review(events: events)
        XCTAssertFalse(review.looksBursty)
        XCTAssertEqual(review.spanDays, 9, accuracy: 0.01)
    }

    /// 只有一种输入方式 → 提示用户换着用，否则比不出"哪种更容易错"。
    ///
    /// 数据刻意**跨天**（不是挤在一瞬间）：否则命中的是"数据集中"那条更严重的提示，
    /// 测不到这条。这两种问题必须能各自被单独触发，否则界面会给错建议。
    func testSingleModalityIsFlaggedWithAnActionableSuggestion() {
        let events = (0..<10).map { index in event(.voice, at: Double(index) * 86_400) }
        let review = LearningDataQuality.review(events: events)
        XCTAssertTrue(review.modalityCoverageIsNarrow)
        XCTAssertTrue(LearningDataQuality.guidance(for: review).contains("语音"),
                      "要给出可行动的建议：\(LearningDataQuality.guidance(for: review))")
    }

    /// 多种输入方式 → 不再提示。
    func testMultipleModalitiesClearTheNarrowCoverageWarning() {
        let events = (0..<5).map { index in event(.voice, at: Double(index) * 86_400) }
            + (0..<5).map { index in event(.text, at: Double(index) * 86_400 + 3_600) }
        let review = LearningDataQuality.review(events: events)
        XCTAssertFalse(review.modalityCoverageIsNarrow)
        XCTAssertEqual(review.byModality.count, 2)
    }

    // MARK: 假设进度（"还差几笔"）

    /// 假设进度必须**报出还差几次**，用户才知道要不要继续记。
    func testHypothesisReportsHowManyMoreObservationsAreNeeded() {
        let events = (0..<3).map { _ in event(.voice, field: "amount") }
        let review = LearningDataQuality.review(events: events)
        let hypothesis = try? XCTUnwrap(review.hypotheses.first { $0.id == "modality.voice.amount" })
        XCTAssertEqual(hypothesis?.observations, 3)
        XCTAssertEqual(hypothesis?.requiredObservations, InsightEngine.minObservations)
        XCTAssertEqual(hypothesis?.remaining, InsightEngine.minObservations - 3)
        XCTAssertFalse(hypothesis?.isReady ?? true)
    }

    /// 达到门槛后标记为"可以下结论"，且与 `InsightEngine` 真正给出的洞见**对得上**。
    ///
    /// 这条防的是"界面说够了、但挖矿仍然不出洞见"——两处口径漂移会让用户困惑。
    func testHypothesisReadyImpliesTheInsightEngineActuallyConcludes() {
        // 10 次全错：满足样本量与出错率
        let events = (0..<10).map { _ in event(.voice, field: "amount") }
        let review = LearningDataQuality.review(events: events)
        let ready = review.hypotheses.filter(\.isReady)
        XCTAssertFalse(ready.isEmpty, "10 次观察应当有假设可以下结论了")

        let insights = InsightEngine.mine(events: events)
        XCTAssertFalse(insights.isEmpty, "界面说够了，挖矿就必须真的给出结论")
        XCTAssertTrue(insights.contains { $0.kind == .fieldWeakness || $0.kind == .modalityWeakness })
    }

    /// 没有任何出错时，**不该列出一堆"目前一切正常"的假设**去占满界面。
    func testNoHypothesesWhenNothingWentWrong() {
        let events = (0..<10).map { index in
            event(.voice, aiSaid: "35", userSaid: "35", at: Double(index) * 86_400)
        }
        let review = LearningDataQuality.review(events: events)
        XCTAssertTrue(review.hypotheses.isEmpty, "没有出错就不该有假设：\(review.hypotheses.map(\.statement))")
        XCTAssertTrue(LearningDataQuality.guidance(for: review).contains("不需要学"),
                      "要如实说「没什么可学的」，而不是制造焦虑")
    }

    /// 假设按"离下结论最近"排序（用户最可能先看到结果的那条在前）。
    func testHypothesesAreOrderedByHowCloseTheyAre() {
        var events = (0..<7).map { _ in event(.voice, field: "amount") }        // 差 1
        events += (0..<2).map { _ in event(.text, field: "category") }          // 差 6
        let review = LearningDataQuality.review(events: events)
        guard review.hypotheses.count >= 2 else { return XCTFail("应当至少两条假设") }
        XCTAssertLessThanOrEqual(review.hypotheses[0].remaining, review.hypotheses[1].remaining)
    }

    /// 审查是**纯函数**：同样输入同样输出（可回归）。
    func testReviewIsDeterministic() {
        let events = (0..<10).map { index in event(.voice, at: Double(index)) }
        let first = LearningDataQuality.review(events: events)
        let second = LearningDataQuality.review(events: events)
        XCTAssertEqual(first.signalEvents, second.signalEvents)
        XCTAssertEqual(first.hypotheses.map(\.id), second.hypotheses.map(\.id))
    }
}
