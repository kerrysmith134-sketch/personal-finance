import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// Learning Runtime：候选挖掘 → 防火墙 → 记忆（编排层，判断在 Firewall、写账本被禁止）。
final class LearningRuntimeTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))! }
    private func tx(_ type: TransactionType, _ yuan: Int64, daysAgo: Double) -> Transaction {
        Transaction(accountID: AccountID(), type: type,
                    amount: Money(unchecked: yuan * 100, currency: cny),
                    occurredAt: reference.addingTimeInterval(-daysAgo * 86_400), source: .manual)
    }

    private func fullProfile() -> (PersonalProfile, IncomeModel) {
        var ledger: [Transaction] = []
        for offset in [5.0, 35.0, 65.0] { ledger.append(tx(.income, 15_000, daysAgo: offset)) }
        for day in 1...90 {
            let date = reference.addingTimeInterval(-Double(day) * 86_400)
            let weekday = calendar.component(.weekday, from: date)
            ledger.append(tx(.expense, weekday == 1 || weekday == 7 ? 600 : 200, daysAgo: Double(day)))
        }
        let income = IncomeModelEngine.model(transactions: ledger, currency: cny, reference: reference)
        let profile = PersonalProfileEngine.build(
            transactions: ledger, merchantNames: [:], recurring: [], incomeModel: income,
            lookbackDays: 90, reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        return (profile, income!)
    }

    func testMinesWeekendAndIncomeCandidates() {
        let (profile, income) = fullProfile()
        let candidates = LearningRuntime.mineCandidates(profile: profile, incomeModel: income, reference: reference)
        XCTAssertTrue(candidates.contains { $0.key == "pattern.spending.weekend" })
        XCTAssertTrue(candidates.contains { $0.key == "pattern.income.regular" })
    }

    func testThinDataMinesNothing() {
        // 几天数据：profile 不足、income 无规律 → 不编造候选
        let candidates = LearningRuntime.mineCandidates(profile: nil, incomeModel: nil, reference: reference)
        XCTAssertTrue(candidates.isEmpty)
    }

    func testEvaluationPassesFirewallAndProducesMemory() async {
        let (profile, income) = fullProfile()
        let candidates = LearningRuntime.mineCandidates(profile: profile, incomeModel: income, reference: reference)
        let evaluations = LearningRuntime.evaluate(
            candidates: candidates, existingActiveKeys: [], reference: reference, now: reference
        )
        XCTAssertFalse(evaluations.isEmpty)
        for evaluation in evaluations {
            XCTAssertEqual(evaluation.accepted, evaluation.decision.accepted)
            if evaluation.accepted {
                XCTAssertNotNil(evaluation.memory, "通过防火墙的候选必须产出记忆")
                XCTAssertEqual(evaluation.memory?.kind, .behavioralPattern)
            } else {
                XCTAssertNil(evaluation.memory)
                XCTAssertFalse(evaluation.decision.rejectedReasons.isEmpty, "被拒必须带可解释理由")
            }
        }
        // 至少一个通过（周末 3× 与收入规律都有充足证据）
        XCTAssertTrue(evaluations.contains { $0.accepted })
    }

    /// 幂等：已有同 key 生效记忆 → 不重复评估（避免每次刷新堆积重复记忆）。
    func testSkipsKeysAlreadyActive() async {
        let (profile, income) = fullProfile()
        let candidates = LearningRuntime.mineCandidates(profile: profile, incomeModel: income, reference: reference)
        let activeKeys = Set(candidates.map(\.key))
        let evaluations = LearningRuntime.evaluate(
            candidates: candidates, existingActiveKeys: activeKeys, reference: reference, now: reference
        )
        XCTAssertTrue(evaluations.isEmpty, "全部候选已有生效记忆时不重复产出")
    }

    /// 薄数据候选被防火墙拒绝（证据不足）——Runtime 不放水。
    func testThinCandidateRejectedByFirewall() {
        let thin = LearningCandidate(
            key: "pattern.spending.weekend", value: "周末 3 倍", kind: .behavioralPattern,
            evidenceCount: 1, observationCount: 1, materialityMinor: 100_000
        )
        let evaluations = LearningRuntime.evaluate(
            candidates: [thin], existingActiveKeys: [], reference: reference, now: reference
        )
        XCTAssertEqual(evaluations.count, 1)
        XCTAssertFalse(evaluations[0].accepted)
        XCTAssertNil(evaluations[0].memory)
    }
}
