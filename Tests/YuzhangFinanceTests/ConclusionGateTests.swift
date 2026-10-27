import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// P0-4：财务结论发布门。
///
/// 审计指出的缺口不是"某个公式错了"，而是**同一个不完整账本在不同入口
/// 得到互相矛盾的"确定性"结论**（Safe-to-Spend 照算、决策照样说买得起、Ask 照样回答）。
final class ConclusionGateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private let tz = TimeZone(identifier: "Asia/Shanghai")!

    // MARK: - 门控映射

    func testVerdictMapping() {
        XCTAssertEqual(FinancialConclusionGate.verdict(for: .complete), .verified)
        XCTAssertEqual(FinancialConclusionGate.verdict(for: .degraded), .provisional)
        XCTAssertEqual(FinancialConclusionGate.verdict(for: .unknown), .blocked)
    }

    func testOnlyVerifiedAllowsAssertiveNumbers() {
        XCTAssertTrue(FinancialConclusionGate.Verdict.verified.allowsAssertiveNumbers)
        XCTAssertFalse(FinancialConclusionGate.Verdict.estimated.allowsAssertiveNumbers)
        XCTAssertFalse(FinancialConclusionGate.Verdict.provisional.allowsAssertiveNumbers)
        XCTAssertFalse(FinancialConclusionGate.Verdict.blocked.allowsAssertiveNumbers)
        XCTAssertFalse(FinancialConclusionGate.Verdict.blocked.allowsAnyConclusion)
    }

    func testHardGateBlocksAnyVerdict() {
        XCTAssertEqual(FinancialConclusionGate.verdict(.verified, blockedByHardGate: true), .blocked)
        XCTAssertEqual(FinancialConclusionGate.verdict(.provisional, blockedByHardGate: false), .provisional)
    }

    // MARK: - 决策引擎

    private func account(initial: Int64 = 3_000_000) -> Account {
        Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: initial)
    }

    private func decision(completeness: FinancialSnapshot.Completeness,
                          cash: Int64?) -> DecisionAnswer {
        DecisionEngine.evaluate(
            question: "能不能买 3000 的电脑",
            transactions: [], accounts: [account()], recurring: [],
            constitutionBufferMinor: 500_000, reference: now, currency: .cny, timeZone: tz,
            availableCashMinor: cash, dataCompleteness: completeness
        )
    }

    /// unknown（没有可信快照）→ 不输出任何"买得起/买不起"，只解释为什么给不了。
    func testDecisionIsBlockedWhenDataIsUnknown() {
        let answer = decision(completeness: .unknown, cash: nil)
        XCTAssertTrue(answer.headline.contains("数据不足"), "实际：\(answer.headline)")
        XCTAssertFalse(
            answer.options.contains { $0.verdict == .feasible },
            "数据未知时绝不能给出 feasible"
        )
        XCTAssertTrue(answer.caveats.contains { $0.contains("不能给出确定结论") })
    }

    /// degraded（有坏行被隔离）→ 可以给暂定结论，但不能标 feasible、不能当确定值。
    func testDecisionIsProvisionalWhenDataIsDegraded() {
        let answer = decision(completeness: .degraded, cash: 3_000_000)
        XCTAssertTrue(answer.headline.contains("暂定"), "实际：\(answer.headline)")
        XCTAssertFalse(answer.options.contains { $0.verdict == .feasible })
        XCTAssertTrue(answer.caveats.contains { $0.contains("暂定结论") })
    }

    /// complete + 快照现金 → 正常给结论（门不能把好数据也挡了）。
    func testDecisionProceedsWhenDataIsComplete() {
        let answer = decision(completeness: .complete, cash: 3_000_000)
        XCTAssertFalse(answer.headline.contains("数据不足"))
        XCTAssertTrue(answer.options.contains { $0.verdict == .feasible }, "实际：\(answer.options.map(\.verdict))")
    }

    // MARK: - 情景引擎消费快照现金

    func testScenarioUsesSnapshotCashWhenProvided() {
        let question = ScenarioQuestion(monthlyExpenseDeltaMinor: 0, horizonDays: 30)
        let legacy = ScenarioEngine.simulate(
            question: question, transactions: [], accounts: [account(initial: 100_000)],
            goals: [], bufferMinor: 0, reference: now, currency: .cny
        )
        let withSnapshot = ScenarioEngine.simulate(
            question: question, transactions: [], accounts: [account(initial: 100_000)],
            goals: [], bufferMinor: 0, reference: now, currency: .cny,
            availableCashMinor: 1_000_000
        )
        // 旧口径用期初 100_000；传快照后必须用 1_000_000
        XCTAssertNotEqual(legacy?.scenarioEndCashMinor, withSnapshot?.scenarioEndCashMinor,
                          "情景必须消费快照现金，而不是自己用期初余额重算")
    }
}

/// B-19：**第 4 个引擎**（30 天现金流轨迹）也必须消费快照现金。
///
/// 前三个（Safe-to-Spend / 决策 / 情景）已改；这个此前仍用"期初 + 本月净流"，
/// 于是首页的现金流曲线与首卡数字会指向两份不同的"当前财务事实"。
final class CashTimelineSnapshotTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    func testTimelineStartsFromSnapshotCashWhenProvided() {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000)
        let legacy = CashFlowTimelineEngine.project(
            accounts: [account], transactions: [], recurring: [],
            expectedIncomeMinor: nil, incomeDueDate: nil, bufferMinor: nil,
            days: 30, reference: now, currency: .cny
        )
        let withSnapshot = CashFlowTimelineEngine.project(
            accounts: [account], transactions: [], recurring: [],
            expectedIncomeMinor: nil, incomeDueDate: nil, bufferMinor: nil,
            days: 30, reference: now, currency: .cny,
            availableCashMinor: 138_000
        )
        XCTAssertEqual(
            withSnapshot.endBalanceMinor - legacy.endBalanceMinor, 38_000,
            "轨迹起点必须就是快照现金（差额=上月结转）"
        )
        XCTAssertEqual(withSnapshot.points.first?.balanceMinor, 138_000)
    }
}
