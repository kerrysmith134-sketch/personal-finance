import XCTest
@testable import YuzhangDomain

/// **韧性与口径正确性**（TDD，第三轮）。
///
/// 前两轮覆盖了逻辑对不对。这一轮找的是"**数据不干净时会不会算错**"，
/// 以及几个纯函数口径上容易写歪的地方——它们不会崩，只会**悄悄算错**。
final class SelfEvolutionRobustnessTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func signal(
        _ modality: LearningEvent.Modality, field: String, wrong: Bool, offset: TimeInterval
    ) -> LearningEvent {
        LearningEvent(
            occurredAt: base.addingTimeInterval(offset), subject: .utterance,
            changes: [FieldChange(field: field, before: "a", after: wrong ? "b" : "a", origin: .aiPrediction)],
            provenance: .observation, modality: modality
        )
    }

    // MARK: 1 · 反例口径（"反例"应当是"出错"的反面，而不是"这条有变化"）

    /// 一条观察里**同一字段有两个 change**（例如金额既被模型补过、又被用户改过）时，
    /// 分子分母不能重复计数——否则出错率可以超过 100%。
    func testDuplicateFieldChangesDoNotDoubleCount() {
        let event = LearningEvent(
            occurredAt: base, subject: .utterance,
            changes: [
                FieldChange(field: "amount", before: "1", after: "2", origin: .aiPrediction),
                FieldChange(field: "amount", before: "2", after: "3", origin: .aiPrediction),
            ],
            provenance: .observation, modality: .voice
        )
        XCTAssertEqual(event.correctedFields, ["amount", "amount"], "原始口径保留两次变化")

        // 但对**字段级**统计，同一个字段在一次观察里只该算一次观察
        let hypotheses = LearningDataQuality.hypotheses(events: [event])
        let amount = hypotheses.first { $0.id == "field.amount" }
        XCTAssertEqual(amount?.observations, 1, "一次观察里的同一字段不该被算成多次观察")
    }

    // MARK: 2 · 空/退化输入

    func testDegenerateInputsProduceNoConclusions() {
        XCTAssertTrue(InsightEngine.mine(events: []).isEmpty)
        XCTAssertTrue(LearningDataQuality.hypotheses(events: []).isEmpty)
        let review = LearningDataQuality.review(events: [])
        XCTAssertEqual(review.totalEvents, 0)
        XCTAssertEqual(review.spanDays, 0)
        XCTAssertTrue(review.looksDisconnected)
    }

    /// 没有任何 AI 字段的事件（纯规则/纯用户）**不参与**任何统计。
    func testEventsWithoutAIInvolvementAreInvisibleToLearning() {
        let ruleOnly = LearningEvent(
            occurredAt: base, subject: .utterance,
            changes: [FieldChange(field: "amount", before: "1", after: "2", origin: .rule)],
            provenance: .observation, modality: .voice
        )
        let review = LearningDataQuality.review(events: [ruleOnly])
        XCTAssertEqual(review.totalEvents, 1)
        XCTAssertEqual(review.signalEvents, 0, "规则给的字段被改不是 AI 的监督信号")
        XCTAssertTrue(review.hypotheses.isEmpty)
        XCTAssertTrue(InsightEngine.mine(events: [ruleOnly]).isEmpty)
    }

    /// 同一条观察重复出现（幂等重放）不该让样本量翻倍。
    ///
    /// 存储层用主键去重，但**纯函数层**也会被直接喂数组（例如回测），
    /// 所以要确认去重不会改变结论方向。
    func testDuplicateEventsDoNotFlipAConclusion() {
        let single = (0..<10).map { index in signal(.voice, field: "amount", wrong: index < 6, offset: Double(index)) }
        let doubled = single + single
        let a = InsightEngine.mine(events: single).first { $0.id == "field.amount" }
        let b = InsightEngine.mine(events: doubled).first { $0.id == "field.amount" }
        XCTAssertEqual(a?.rate ?? 0, b?.rate ?? 0, accuracy: 0.0001, "重复不该改变出错率")
    }

    // MARK: 3 · 置信度的极端值

    func testConfidenceStaysWithinBoundsForExtremeInputs() {
        XCTAssertEqual(InsightEngine.confidence(observations: 0, occurrences: 0), 0)
        XCTAssertLessThanOrEqual(InsightEngine.confidence(observations: 1_000_000, occurrences: 1_000_000), 0.95)
        XCTAssertGreaterThanOrEqual(InsightEngine.confidence(observations: 1_000_000, occurrences: 0), 0)
        // 分母为 0 时不能是 NaN（NaN 会让所有比较为假，界面会显示怪东西）
        XCTAssertFalse(InsightEngine.confidence(observations: 0, occurrences: 5).isNaN)
    }

    // MARK: 4 · 报告口径

    /// `BeneficiarySummary` 的相等性必须包含**标签名字**。
    ///
    /// 之前只比金额：改名后两个 summary 会被判为相等，于是缓存/差分会漏掉界面更新。
    func testBeneficiarySummaryEqualityIncludesTagNames() {
        let id = BeneficiaryTagID()
        let before = BeneficiarySummary(
            perTag: [(tag: BeneficiaryTag(id: id, name: "儿子"), amountMinor: 100, count: 1)],
            unattributedMinor: 0, unattributedCount: 0, currency: .cny
        )
        let after = BeneficiarySummary(
            perTag: [(tag: BeneficiaryTag(id: id, name: "大宝"), amountMinor: 100, count: 1)],
            unattributedMinor: 0, unattributedCount: 0, currency: .cny
        )
        XCTAssertNotEqual(before, after, "改名后必须被判定为不同（金额相同但名字不同）")
    }

    /// `Backtester` 的目标值退化（≤0）时不能把一切都判成"没改进"。
    func testBacktesterHandlesDegenerateTarget() {
        let events = (0..<10).map { signal(.voice, field: "amount", wrong: true, offset: -Double($0) * 60 - 3_600) }
            + (0..<10).map { signal(.voice, field: "amount", wrong: false, offset: Double($0) * 60) }
        let result = Backtester.evaluate(
            insightID: "field.amount", events: events, appliedAt: base,
            measuredField: "amount", target: 0
        )
        // 改后全对 → 出错率 0 ≤ 目标 0 → 有效（不能因为目标是 0 就判"没改进"）
        XCTAssertEqual(result.verdict, .improved)
    }
}
