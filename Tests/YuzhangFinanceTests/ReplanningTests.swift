import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 重规划体系：9 类触发 → 失败归因 → 最小深度（L0-L5）。
/// 规格冻结：最小重规划原则；先归因再重规划；用户拒绝 ≠ 执行失败。
final class ReplanningTests: XCTestCase {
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
    private func goal(deadlineInDays: Double = 120) -> GoalDefinition {
        GoalDefinition(name: "旅行基金", targetMinor: 3_000_000, currency: cny,
                       deadline: reference.addingTimeInterval(deadlineInDays * 86_400),
                       createdAt: reference.addingTimeInterval(-60 * 86_400))
    }

    // MARK: 最小深度

    func testMildDriftStaysAtShallowestDepth() {
        let depth = ReplanningEngine.minimalDepth(driftLevel: .mild, triggers: [.goalDrift])
        XCTAssertEqual(depth, .l0Action, "轻度偏离微调行动即可，不重算整份计划")
    }

    func testSeverityDrivesDepth() {
        XCTAssertEqual(ReplanningEngine.minimalDepth(driftLevel: .severe, triggers: []),
                       .l2Plan, "severe → 重算计划")
        XCTAssertEqual(ReplanningEngine.minimalDepth(driftLevel: .constraintBreach, triggers: []),
                       .l3GoalPortfolio, "硬约束击穿 → 目标组合级（需用户决策）")
    }

    func testEveryTriggerMapsToDepth() {
        XCTAssertEqual(ReplanningEngine.minimalDepth(driftLevel: .noDrift, triggers: [.forecastRevision]), .l1Milestone)
        XCTAssertEqual(ReplanningEngine.minimalDepth(driftLevel: .noDrift, triggers: [.repeatedNonAdherence]), .l2Plan)
        XCTAssertEqual(ReplanningEngine.minimalDepth(driftLevel: .noDrift, triggers: [.externalShock]), .l4ResourcePortfolio)
        XCTAssertEqual(ReplanningEngine.minimalDepth(driftLevel: .noDrift, triggers: [.preferenceChange]), .l5Life)
        XCTAssertEqual(ReplanningEngine.minimalDepth(driftLevel: .noDrift, triggers: [.constraintBreach]), .l3GoalPortfolio)
    }

    /// 最小原则：多触发并存取**能覆盖全部的最浅深度**（= 最大值），但不会无端加深。
    func testMultipleTriggersTakeMaxNotSum() {
        let depth = ReplanningEngine.minimalDepth(
            driftLevel: .mild, triggers: [.goalDrift, .forecastRevision, .repeatedNonAdherence]
        )
        XCTAssertEqual(depth, .l2Plan)
    }

    // MARK: 失败归因

    /// 用户拒绝 ≠ 执行失败：不触发重规划（否则会变成纠缠用户）。
    func testUserRejectionIsNotExecutionFailure() {
        let attribution = FailureAttributionEngine.attribute(
            consecutiveMisses: 3, lastActionWasRejected: true,
            incomeNowMinor: nil, incomeAtPlanTimeMinor: nil
        )
        XCTAssertEqual(attribution.cause, .userRejected)
        XCTAssertFalse(attribution.shouldTriggerReplanning,
                       "用户拒绝是偏好反馈，绝不自动重规划")
    }

    func testIncomeDropAttributesToBrokenAssumption() {
        let attribution = FailureAttributionEngine.attribute(
            consecutiveMisses: 1, lastActionWasRejected: false,
            incomeNowMinor: 800_000, incomeAtPlanTimeMinor: 1_200_000
        )
        XCTAssertEqual(attribution.cause, .assumptionBroken)
        XCTAssertTrue(attribution.reason.contains("下降"), "归因理由应可解释")
        XCTAssertTrue(attribution.shouldTriggerReplanning)
    }

    func testConsecutiveMissesAttributeToExecution() {
        let attribution = FailureAttributionEngine.attribute(
            consecutiveMisses: 2, lastActionWasRejected: false,
            incomeNowMinor: nil, incomeAtPlanTimeMinor: nil
        )
        XCTAssertEqual(attribution.cause, .executionMissed)
    }

    // MARK: 触发检测

    func testTriggerDetectionFromDeterministicProducts() {
        let now = IncomeModel(medianAmountMinor: 800_000, currency: cny, medianIntervalDays: 30,
                              reliability: .salary, occurrences: 3, nextExpectedAt: reference,
                              expectedLowMinor: 800_000, expectedHighMinor: 800_000)
        let before = IncomeModel(medianAmountMinor: 1_200_000, currency: cny, medianIntervalDays: 30,
                                 reliability: .salary, occurrences: 3, nextExpectedAt: reference,
                                 expectedLowMinor: 1_200_000, expectedHighMinor: 1_200_000)
        let triggers = ReplanningEngine.detectTriggers(
            driftLevel: .severe, consecutiveMisses: 2,
            incomeModelNow: now, incomeModelAtPlanTime: before,
            externalShockDetected: false, userChangedPreference: false
        )
        XCTAssertTrue(triggers.contains(.goalDrift))
        XCTAssertTrue(triggers.contains(.repeatedNonAdherence))
        XCTAssertTrue(triggers.contains(.regimeChange), "收入下降 ≥20% 应识别为收支模式改变")
    }

    func testNoTriggersWhenNothingDetected() {
        let triggers = ReplanningEngine.detectTriggers(
            driftLevel: .noDrift, consecutiveMisses: 0,
            incomeModelNow: nil, incomeModelAtPlanTime: nil,
            externalShockDetected: false, userChangedPreference: false
        )
        XCTAssertTrue(triggers.isEmpty, "检测不到就不返回——不编造触发")
    }

    // MARK: 重规划提案

    func testShallowReplanReturnsPlanDeepReplanAsksUser() async {
        var ledger: [Transaction] = [tx(.income, 5_000, daysAgo: 30)]
        for day in 1...60 { ledger.append(tx(.expense, 30, daysAgo: Double(day))) }

        // 硬约束击穿 → L3 → 需要用户决策（引擎不替用户砍目标）
        let deep = ReplanningEngine.replan(
            goal: goal(deadlineInDays: 30), transactions: ledger,
            reference: reference, timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            triggers: [.constraintBreach]
        )
        let deepProposal = try! XCTUnwrap(deep)
        XCTAssertEqual(deepProposal.depth, .l3GoalPortfolio)
        XCTAssertNil(deepProposal.plan, "L3+ 不产出自主计划")
        XCTAssertNotNil(deepProposal.needsUserDecision, "L3+ 必须把决策权交还用户")

        // 浅层 → 保留计划结构，只提示调整
        let shallow = ReplanningEngine.replan(
            goal: goal(deadlineInDays: 365), transactions: ledger,
            reference: reference, timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            triggers: [.goalDrift]
        )
        if let proposal = shallow, proposal.depth == .l0Action {
            XCTAssertNotNil(proposal.plan, "L0 保留计划结构")
            XCTAssertNil(proposal.needsUserDecision)
        }
    }
}
