import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// Personal Financial Model（六层）+ Learning Firewall（5 道 Gate）。
/// 规格：行为偏好需多次证据；一次性行为不得固化为偏好；学习不得改写账本/宪法/权限。
final class PersonalModelTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
    }
    private func tx(_ type: TransactionType, _ yuan: Int64, daysAgo: Double, merchant: MerchantID? = nil) -> Transaction {
        Transaction(accountID: AccountID(), type: type,
                    amount: Money(unchecked: yuan * 100, currency: cny),
                    occurredAt: reference.addingTimeInterval(-daysAgo * 86_400),
                    merchantID: merchant, source: .manual)
    }

    // MARK: L0-L5 组装

    func testModelAssemblesAllLayers() {
        let market = MerchantID()
        var txs: [Transaction] = []
        for offset in [5.0, 35.0, 65.0] { txs.append(tx(.income, 30_000, daysAgo: offset)) }
        for day in 1...95 {
            let date = reference.addingTimeInterval(-Double(day) * 86_400)
            let weekday = calendar.component(.weekday, from: date)
            let amount: Int64 = (weekday == 1 || weekday == 7) ? 600 : 200
            txs.append(tx(.expense, amount, daysAgo: Double(day), merchant: market))
        }
        let accounts = [Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 0)]
        let goal = GoalDefinition(name: "旅行基金", targetMinor: 1_000_000, currency: cny,
                                  deadline: nil, createdAt: reference.addingTimeInterval(-60 * 86_400))
        let income = IncomeModelEngine.model(transactions: txs, currency: cny, reference: reference)
        let recurring = RecurringEngine.detect(transactions: txs, categories: [], currency: cny, reference: reference)
        let forecast = ForecastEngine.expenseForecast(transactions: txs, reference: reference, lookbackDays: 30, days: 30, currency: cny)
        let profile = PersonalProfileEngine.build(
            transactions: txs, merchantNames: [market: "楼下超市"], recurring: recurring,
            incomeModel: income, lookbackDays: 90, reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )

        let model = PersonalModelEngine.build(
            transactions: txs, accounts: accounts, goals: [goal], recurring: recurring,
            incomeModel: income, forecast: forecast, profile: profile, memories: [],
            ledgerVersion: 12, reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )

        // L0
        XCTAssertEqual(model.facts.accountCount, 1)
        XCTAssertEqual(model.facts.goalsCount, 1)
        XCTAssertGreaterThanOrEqual(model.facts.observedDays, 90)
        XCTAssertEqual(model.maturityStage, "可用的个人模型")
        // L2 行为模式：每条都有证据数与置信度
        XCTAssertTrue(model.patterns.contains { $0.key == "pattern.spending.weekend" })
        XCTAssertTrue(model.patterns.allSatisfy { $0.evidenceCount >= 2 && $0.confidence > 0 && $0.scopeDays > 0 },
                      "模式必须带 Evidence + Confidence + Scope")
        // L4
        XCTAssertNotNil(model.decisionModel.tradeoffPattern)
        // L5
        XCTAssertEqual(model.predictive.incomeStability, 0.9, "发薪规律 → 高稳定性")
        XCTAssertNotNil(model.predictive.expenseVolatility)
        XCTAssertEqual(model.predictive.modelVersion, "personal-model-v1")
    }

    func testInsufficientDataYieldsNoPatterns() {
        let model = PersonalModelEngine.build(
            transactions: [tx(.expense, 35, daysAgo: 1)], accounts: [],
            goals: [], recurring: [], incomeModel: nil, forecast: nil, profile: nil,
            memories: [], ledgerVersion: 1, reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertTrue(model.patterns.isEmpty, "一天数据不产生行为模式（不编造）")
        XCTAssertEqual(model.maturityStage, "仅事实")
        XCTAssertNil(model.predictive.expenseVolatility)
    }

    func testExplicitPreferenceIsStrongestTier() {
        let explicit = MemoryItem(kind: .explicitPreference, key: "preference.spending.weekend",
                                 value: "周末不设消费上限", source: "user", confidence: 1,
                                 createdAt: reference)
        let inferred = MemoryItem(kind: .inferredPreference, key: "preference.coffee",
                                 value: "似乎常喝咖啡", source: "learning", confidence: 0.4,
                                 createdAt: reference)
        let model = PersonalModelEngine.build(
            transactions: [], accounts: [], goals: [], recurring: [], incomeModel: nil,
            forecast: nil, profile: nil, memories: [explicit, inferred],
            ledgerVersion: 1, reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertEqual(model.explicitPreferences.count, 1)
        XCTAssertEqual(model.explicitPreferences.first?.tier, .explicit)
        XCTAssertEqual(model.preferences.count, 2)
    }

    // MARK: Learning Firewall

    private func candidate(
        evidence: Int, observations: Int, userStated: Bool = false,
        materiality: Int64 = 500_000, conflicts: Bool = false,
        key: String = "pattern.spending.coffee"
    ) -> LearningCandidate {
        LearningCandidate(
            key: key, value: "每周约 5 次咖啡", kind: .behavioralPattern,
            evidenceCount: evidence, observationCount: observations,
            isUserStated: userStated, materialityMinor: materiality,
            conflictsWithExplicit: conflicts
        )
    }

    func testSingleOccurrenceIsRejectedByEvidenceGate() {
        let decision = LearningFirewall.evaluate(candidate(evidence: 1, observations: 1))
        XCTAssertFalse(decision.accepted, "一次性行为不得固化为偏好")
        XCTAssertEqual(decision.results.first(where: { $0.gate == .evidence })?.passed, false)
    }

    func testInconsistentBehaviourRejected() {
        // 10 次里只 3 次一致 → 30% < 80%
        let decision = LearningFirewall.evaluate(candidate(evidence: 3, observations: 10))
        XCTAssertFalse(decision.accepted)
        XCTAssertEqual(decision.results.first(where: { $0.gate == .consistency })?.passed, false)
    }

    func testConflictWithExplicitPreferenceLoses() {
        let decision = LearningFirewall.evaluate(candidate(evidence: 8, observations: 8, conflicts: true))
        XCTAssertFalse(decision.accepted, "显式设定优先（用户纠正 ≠ 模型真值）")
        XCTAssertEqual(decision.results.first(where: { $0.gate == .conflict })?.passed, false)
    }

    func testProtectedDomainsCannotBeLearned() {
        let decision = LearningFirewall.evaluate(candidate(evidence: 9, observations: 9, key: "ledger.balance"))
        XCTAssertFalse(decision.accepted, "学习不得反向修改账本真值（INV-15）")
        XCTAssertEqual(decision.results.first(where: { $0.gate == .risk })?.passed, false)
    }

    func testLowMaterialityRejected() {
        let decision = LearningFirewall.evaluate(candidate(evidence: 8, observations: 8, materiality: 10_000))
        XCTAssertFalse(decision.accepted, "影响过小不值得长期记忆")
        XCTAssertEqual(decision.results.first(where: { $0.gate == .evaluation })?.passed, false)
    }

    func testStrongCandidateAcceptedAndBecomesMemory() {
        let decision = LearningFirewall.evaluate(candidate(evidence: 8, observations: 8))
        XCTAssertTrue(decision.accepted)
        XCTAssertEqual(decision.results.count, 5, "五道 Gate 全部评估")
        XCTAssertGreaterThan(decision.confidence, 0.5)

        let (item, rejection) = LearningFirewall.toMemory(candidate(evidence: 8, observations: 8), createdAt: reference)
        XCTAssertNil(rejection)
        XCTAssertEqual(item?.kind, .behavioralPattern)
        XCTAssertEqual(item?.source, "learning")
        XCTAssertTrue(item?.isActive == true)
    }

    func testUserStatementBypassesCountGates() {
        // 用户明确说过 → 免证据/一致性/收益门槛（但受保护领域仍拦截）
        let decision = LearningFirewall.evaluate(
            candidate(evidence: 1, observations: 1, userStated: true, materiality: 0)
        )
        XCTAssertTrue(decision.accepted, "用户显式陈述不需要重复证据")
        let (item, _) = LearningFirewall.toMemory(
            candidate(evidence: 1, observations: 1, userStated: true, materiality: 0), createdAt: reference
        )
        XCTAssertEqual(item?.source, "user")
    }

    func testRejectionCarriesReasons() {
        let decision = LearningFirewall.evaluate(candidate(evidence: 1, observations: 1))
        XCTAssertFalse(decision.rejectedReasons.isEmpty, "拒绝必须给出可解释理由")
    }
}
