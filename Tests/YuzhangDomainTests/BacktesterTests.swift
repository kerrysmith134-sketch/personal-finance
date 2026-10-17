import XCTest
@testable import YuzhangDomain

/// **回测**（TDD）：自进化闭环里最容易省掉、也最不能省的一步。
///
/// 不验证的后果不是"学得慢"，而是**学错了永远不会被发现**。
/// 所以这里的断言重心是：它必须能说出"没改进"和"反而变差了"。
final class BacktesterTests: XCTestCase {
    private let appliedAt = Date(timeIntervalSince1970: 1_800_000_000)

    private func event(minutesFromApply offset: TimeInterval, wrong: Bool, field: String = "amount") -> LearningEvent {
        LearningEvent(
            occurredAt: appliedAt.addingTimeInterval(offset * 60),
            subject: .utterance,
            changes: [FieldChange(
                field: field, before: "35", after: wrong ? "53" : "35", origin: .aiPrediction
            )],
            provenance: .observation,
            modality: .voice
        )
    }

    /// 造 n 次观察，其中 bad 次出错；offset 为负=改动前，正=改动后。
    private func window(before n: Int, bad: Int, offset: TimeInterval, field: String = "amount") -> [LearningEvent] {
        (0..<n).map { index in
            event(minutesFromApply: offset + TimeInterval(index), wrong: index < bad, field: field)
        }
    }

    // 出错率 60% → 10%，目标 30% ⇒ 有效
    func testImprovedWhenAfterRateMeetsTarget() {
        let events = window(before: 10, bad: 6, offset: -100) + window(before: 10, bad: 1, offset: 100)
        let result = Backtester.evaluate(
            insightID: "field.amount", events: events, appliedAt: appliedAt,
            measuredField: "amount", target: 0.3
        )
        XCTAssertEqual(result.verdict, .improved)
        XCTAssertEqual(result.beforeRate, 0.6, accuracy: 0.001)
        XCTAssertEqual(result.afterRate, 0.1, accuracy: 0.001)
        XCTAssertFalse(result.shouldRevert)
    }

    /// **必须能说"没改进"**：出错率降了但没到目标，不许说成成功。
    func testNotImprovedWhenAfterRateMissesTarget() {
        let events = window(before: 10, bad: 8, offset: -100) + window(before: 10, bad: 5, offset: 100)
        let result = Backtester.evaluate(
            insightID: "field.amount", events: events, appliedAt: appliedAt,
            measuredField: "amount", target: 0.3
        )
        XCTAssertEqual(result.verdict, .notImproved, "降到 50% 但目标是 30%，就是没达到")
        XCTAssertFalse(result.shouldRevert, "没改进不等于要撤销（撤销会造成来回折腾）")
    }

    /// **必须能说"反而变差了"，并建议撤销**——这是"允许自己出错但必须发现"。
    func testRegressedSuggestsRevert() {
        let events = window(before: 10, bad: 2, offset: -100) + window(before: 10, bad: 7, offset: 100)
        let result = Backtester.evaluate(
            insightID: "field.amount", events: events, appliedAt: appliedAt,
            measuredField: "amount", target: 0.3
        )
        XCTAssertEqual(result.verdict, .regressed)
        XCTAssertTrue(result.shouldRevert, "确实变差就该撤销这次学习")
    }

    /// 小幅波动**不算变差**：否则系统会"改了撤、撤了改"地抖动，比不学更糟。
    ///
    /// 这条**余量**（`regressionMargin = 5%`）是刻意的：出错率本身有波动，
    /// 30% → 33% 这种差别是噪声。没有余量的话，每次自我回测都会触发一轮撤销。
    func testSmallFluctuationIsNotTreatedAsRegression() {
        // 改动前 3/10 = 30%；改动后 33/100 = 33%（+3%，在 5% 余量内）
        let events = window(before: 10, bad: 3, offset: -100)
            + window(before: 100, bad: 33, offset: 100)
        let result = Backtester.evaluate(
            insightID: "field.amount", events: events, appliedAt: appliedAt,
            measuredField: "amount", target: 0.3
        )
        XCTAssertEqual(result.beforeRate, 0.3, accuracy: 0.001)
        XCTAssertEqual(result.afterRate, 0.33, accuracy: 0.001)
        XCTAssertNotEqual(result.verdict, .regressed, "噪声级波动不该判为退步")
        XCTAssertFalse(result.shouldRevert)
    }

    /// 观测不足**不下结论**（与洞见门槛同一个精神）。
    func testInsufficientEvidenceWhenEitherWindowIsTooSmall() {
        let events = window(before: 2, bad: 2, offset: -100) + window(before: 20, bad: 1, offset: 100)
        let result = Backtester.evaluate(
            insightID: "field.amount", events: events, appliedAt: appliedAt,
            measuredField: "amount", target: 0.3
        )
        XCTAssertEqual(result.verdict, .insufficientEvidence, "改动前只有 2 次观察，不足以比较")
        XCTAssertEqual(result.beforeObservations, 2)
        XCTAssertEqual(result.afterObservations, 20)
        XCTAssertFalse(result.shouldRevert, "证据不足时不该撤销（那会误杀真正有效的改动）")
    }

    /// 按**字段**回测时，只看该字段——别的字段的改善不能算作这次改动的功劳。
    func testEvaluationIsScopedToTheMeasuredField() {
        let amountEvents = window(before: 10, bad: 8, offset: -100, field: "amount")
            + window(before: 10, bad: 1, offset: 100, field: "amount")
        // 同期 category 一直很差；它不该影响 amount 的结论
        let categoryEvents = window(before: 20, bad: 20, offset: -50, field: "category")
            + window(before: 20, bad: 20, offset: 150, field: "category")
        let result = Backtester.evaluate(
            insightID: "field.amount", events: amountEvents + categoryEvents,
            appliedAt: appliedAt, measuredField: "amount", target: 0.3
        )
        XCTAssertEqual(result.verdict, .improved, "只看 amount：category 一团糟不该拖累它")
        XCTAssertEqual(result.afterRate, 0.1, accuracy: 0.001)
    }

    /// 不限字段（整句口径）也要能用。
    func testFieldAgnosticEvaluationWorks() {
        let events = window(before: 10, bad: 7, offset: -100, field: "amount")
            + window(before: 10, bad: 1, offset: 100, field: "amount")
        let result = Backtester.evaluate(
            insightID: "modality.voice", events: events, appliedAt: appliedAt,
            measuredField: nil, target: 0.3
        )
        XCTAssertEqual(result.verdict, .improved)
    }
}
