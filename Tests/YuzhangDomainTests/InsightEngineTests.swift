import XCTest
@testable import YuzhangDomain

/// **自学习/自进化**的可靠性口径（TDD）。
///
/// 这套测试盯的不是"能不能挖出规律"，而是**什么时候必须不下结论**。
/// 一个会自学习的系统，最大的风险不是学得慢，是**自信地学错**，
/// 所以断言的重心全在门槛与反例上。
final class InsightEngineTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// 造一次观察：AI 猜了 `field`，结果是 `after`。
    private func event(
        modality: LearningEvent.Modality,
        field: String = "amount",
        aiSaid: String?,
        userSaid: String?,
        origin: FieldChange.Origin = .aiPrediction,
        at offset: TimeInterval = 0
    ) -> LearningEvent {
        LearningEvent(
            occurredAt: now.addingTimeInterval(offset),
            subject: .utterance,
            changes: [FieldChange(field: field, before: aiSaid, after: userSaid, origin: origin)],
            provenance: .observation,
            modality: modality
        )
    }

    // MARK: 传感器（事件）口径

    /// **只有 AI 猜的字段被改动**才算监督信号。
    ///
    /// 把"规则给的"或"用户自己给的"也算进来，学到的东西会与 AI 无关——
    /// 那是最隐蔽的一类脏数据：报表上看不出来，但会让路由/提示越调越偏。
    func testOnlyAI预测被改动才算修正() {
        let aiWrong = event(modality: .voice, aiSaid: "35", userSaid: "53")
        XCTAssertTrue(aiWrong.isCorrection)

        let ruleGiven = event(modality: .voice, aiSaid: "35", userSaid: "53", origin: .rule)
        XCTAssertFalse(ruleGiven.isCorrection, "规则给的字段被改，不构成 AI 的监督信号")

        let userGiven = event(modality: .text, aiSaid: "35", userSaid: "53", origin: .user)
        XCTAssertFalse(userGiven.isCorrection)
    }

    /// AI 猜对了（前后一致）不算修正——否则"出错率"会被正确样本稀释成无意义。
    func testUnchangedPredictionIsNotACorrection() {
        let agreed = event(modality: .text, aiSaid: "35", userSaid: "35")
        XCTAssertFalse(agreed.isCorrection)
        XCTAssertTrue(agreed.correctedFields.isEmpty)
    }

    /// 一次观察可以同时错多个字段，每个都要数到（否则会低估问题范围）。
    func testMultipleFieldsAreAllRecorded() {
        let event = LearningEvent(
            occurredAt: now, subject: .utterance,
            changes: [
                FieldChange(field: "amount", before: "35", after: "53", origin: .aiPrediction),
                FieldChange(field: "category", before: "餐饮", after: "交通", origin: .aiPrediction),
                FieldChange(field: "merchant", before: "x", after: "x", origin: .aiPrediction),
            ],
            provenance: .observation, modality: .voice
        )
        XCTAssertEqual(Set(event.correctedFields), ["amount", "category"])
    }

    // MARK: 门槛（**核心**：什么时候必须不下结论）

    /// 样本太少**不下结论**。8 次是下限，7 次即使 100% 出错也不说。
    func testTooFewObservationsProducesNoInsight() {
        let few = (0..<7).map { _ in event(modality: .voice, aiSaid: "35", userSaid: "53") }
        XCTAssertTrue(InsightEngine.mine(events: few).isEmpty,
                      "7 次观察不该下结论（小样本上最容易自信地学错）")
    }

    /// 达到样本量、且出错率高于门槛 → 给出洞见，并**带上反例数**。
    func testEnoughObservationsAndHighRateProducesInsightWithCounterexamples() {
        // 10 次里 5 次出错（50%）
        var events = (0..<5).map { _ in event(modality: .voice, aiSaid: "35", userSaid: "53") }
        events += (0..<5).map { _ in event(modality: .voice, aiSaid: "35", userSaid: "35") }
        let insights = InsightEngine.mine(events: events)

        let modality = try? XCTUnwrap(insights.first { $0.kind == .modalityWeakness })
        XCTAssertNotNil(modality, "8+ 次观察、50% 出错率应当给出洞见")
        XCTAssertEqual(modality?.observations, 10, "必须报样本量")
        XCTAssertEqual(modality?.occurrences, 5, "必须报出错次数")
        XCTAssertEqual(modality?.counterexamples, 5, "必须报反例数——只给比例无法判断可信度")
    }

    /// 出错率低（用户很少改）→ 不打扰用户。
    func testLowRateProducesNoInsight() {
        // 20 次里只有 2 次出错（10%）
        var events = (0..<2).map { _ in event(modality: .text, aiSaid: "35", userSaid: "53") }
        events += (0..<18).map { _ in event(modality: .text, aiSaid: "35", userSaid: "35") }
        let insights = InsightEngine.mine(events: events)
        XCTAssertTrue(insights.filter { $0.kind == .modalityWeakness }.isEmpty,
                      "10% 出错率不值得改行为")
    }

    /// **反例压过正例时不下结论**：说明这条"规律"不稳，多半是噪声。
    func testInsightIsSuppressedWhenCounterexamplesRivalOccurrences() {
        // 8 次里 3 次出错、5 次没出错 → 反例 62.5% > 50% 上限
        var events = (0..<3).map { _ in event(modality: .siri, aiSaid: "35", userSaid: "53") }
        events += (0..<5).map { _ in event(modality: .siri, aiSaid: "35", userSaid: "35") }
        let insights = InsightEngine.mine(events: events)
        XCTAssertTrue(insights.filter { $0.kind == .modalityWeakness }.isEmpty,
                      "反例多于正例时不该下结论：\(insights.map(\.statement))")
    }

    /// 置信度必须**随样本量增长**——否则"8 次观察"与"800 次观察"会被同等对待。
    func testConfidenceGrowsWithSampleSize() {
        let small = InsightEngine.confidence(observations: 8, occurrences: 6)
        let large = InsightEngine.confidence(observations: 800, occurrences: 600)
        XCTAssertGreaterThan(large, small, "样本越大越可信")
        XCTAssertLessThanOrEqual(large, 0.95, "永远不该给出 100% 的自信")
        XCTAssertEqual(InsightEngine.confidence(observations: 0, occurrences: 0), 0)
    }

    // MARK: 洞见必须是给用户看的人话

    /// 结论里**不许出现内部字段名**（`amount`/`amountMinor` 这种词用户看不懂）。
    func testStatementsUseHumanFieldNamesNotInternalOnes() {
        var events = (0..<6).map { _ in event(modality: .voice, field: "amount", aiSaid: "35", userSaid: "53") }
        events += (0..<4).map { _ in event(modality: .voice, field: "amount", aiSaid: "35", userSaid: "35") }
        let insights = InsightEngine.mine(events: events)
        XCTAssertFalse(insights.isEmpty)
        for insight in insights {
            XCTAssertFalse(insight.statement.contains("amount"), "不能出现内部字段名：\(insight.statement)")
            XCTAssertTrue(insight.statement.contains("金额") || insight.statement.contains("分类"),
                          "要用人话：\(insight.statement)")
        }
    }

    /// 字段级弱点与输入方式级弱点**都要能挖出来**（两个不同视角，不互相替代）。
    func testBothModalityAndFieldWeaknessesAreMined() {
        var events = (0..<10).map { _ in
            event(modality: .voice, field: "category", aiSaid: "餐饮", userSaid: "交通")
        }
        events += (0..<10).map { _ in
            event(modality: .text, field: "amount", aiSaid: "35", userSaid: "53")
        }
        let insights = InsightEngine.mine(events: events)
        XCTAssertTrue(insights.contains { $0.kind == .modalityWeakness })
        XCTAssertTrue(insights.contains { $0.kind == .fieldWeakness })
    }

    // MARK: 提案（洞见必须能变成行为改变）

    /// **不变量 2**：洞见必须带可执行的提案——只统计不改变行为的不叫学习。
    func testEveryActionableInsightCarriesAReversibleProposal() throws {
        var events = (0..<10).map { _ in event(modality: .voice, aiSaid: "35", userSaid: "53") }
        events += (0..<5).map { _ in event(modality: .voice, aiSaid: "35", userSaid: "35") }
        let insights = InsightEngine.mine(events: events)
        let weakness = try XCTUnwrap(insights.first { $0.kind == .modalityWeakness })
        let proposal = try XCTUnwrap(weakness.proposal, "弱点类洞见必须带提案")
        XCTAssertTrue(proposal.isReversible, "不可撤销的提案不接受为「学习」")
        XCTAssertGreaterThan(proposal.target, 0, "必须给量化目标，否则无法回测")
    }

    /// **不变量 3 / INV-15**：提案**不可能**指向账本真值。
    ///
    /// 这条是硬边界：学习可以改分类映射、路由、提示、记忆，
    /// 但**永远不能改账本/宪法/权限**。
    func testNoProposalCanEverTargetTheLedger() {
        var events = (0..<30).map { _ in event(modality: .voice, aiSaid: "35", userSaid: "53") }
        events += (0..<30).map { _ in event(modality: .text, field: "category", aiSaid: "餐饮", userSaid: "交通") }
        for insight in InsightEngine.mine(events: events) {
            guard let proposal = insight.proposal else { continue }
            switch proposal.action {
            case .adjustRouting(let field, _):
                XCTAssertFalse(field.hasPrefix("ledger."), "学习不得改账本字段")
            case .proposeMemory(let key):
                XCTAssertFalse(key.hasPrefix("ledger."), "学习不得写账本记忆键")
                XCTAssertFalse(key.hasPrefix("constitution."))
                XCTAssertFalse(key.hasPrefix("permission."))
            case .narrowLearnedMapping, .adjustCapture, .inform:
                break
            }
        }
    }

    /// 挖矿是**纯函数**：同样输入永远同样输出（可复现、可回归）。
    func testMiningIsDeterministic() {
        var events = (0..<12).map { _ in event(modality: .voice, aiSaid: "35", userSaid: "53") }
        events += (0..<6).map { _ in event(modality: .text, field: "category", aiSaid: "餐饮", userSaid: "交通") }
        let first = InsightEngine.mine(events: events).map(\.id)
        let second = InsightEngine.mine(events: events).map(\.id)
        XCTAssertEqual(first, second, "同样的观察必须得到同样的结论")
    }

    /// 排序：证据多的排前面（用户先看到最可信的）。
    func testInsightsAreOrderedByEvidenceStrength() {
        var strong = (0..<40).map { _ in event(modality: .voice, aiSaid: "35", userSaid: "53") }
        strong += (0..<10).map { _ in event(modality: .siri, field: "category", aiSaid: "餐饮", userSaid: "交通") }
        let insights = InsightEngine.mine(events: strong)
        guard insights.count >= 2 else { return XCTFail("应当至少两条洞见") }
        XCTAssertGreaterThanOrEqual(insights[0].observations, insights[1].observations)
    }
}
