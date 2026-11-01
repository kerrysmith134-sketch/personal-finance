import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// P0-3 / C-08：不完整的输入不能被发布成"确定"的数字。
final class SafeToSpendCompletenessTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private func account(initial: Int64 = 1_000_000) -> Account {
        Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: initial)
    }

    private func fullInput() -> SafeToSpendInput {
        SafeToSpendInput(
            availableCashMinor: 1_000_000,
            reliableExpectedIncomeMinor: 100_000,
            expectedObligationsMinor: 50_000,
            requiredGoalContributionMinor: 20_000,
            minimumCashBufferMinor: 200_000,
            riskAdjustmentMinor: 30_000
        )
    }

    func testUnknownCompletenessRefusesToGiveNumber() {
        var input = fullInput()
        input.balanceCompleteness = .unknown
        XCTAssertEqual(SafeToSpendEngine.compute(input), .insufficientData,
                       "没有可信快照时不许给数字（宁可不答，也不给错数）")
    }

    func testDegradedNeverGivesExactEvenWithAllFields() {
        var input = fullInput()
        input.balanceCompleteness = .degraded
        guard case .approximate = SafeToSpendEngine.compute(input) else {
            return XCTFail("有坏行被隔离时最多给「约」，不能给确定值")
        }
    }

    func testCompleteWithAllFieldsGivesExact() {
        XCTAssertEqual(SafeToSpendEngine.compute(fullInput()), .exact(800_000))
    }

    /// 构建器不传快照 → 完整性 unknown（App/Siri 已都传快照；这条守住"忘了传"的默认行为）。
    func testBuilderWithoutSnapshotIsUnknown() {
        let input = SafeToSpendInputBuilder.build(
            transactions: [], accounts: [account()], categories: [],
            recurring: [], incomeModel: nil, goals: [],
            bufferMinor: nil, reference: now, currency: .cny
        )
        XCTAssertEqual(input.balanceCompleteness, .unknown)
        XCTAssertNil(input.availableCashMinor)
        XCTAssertEqual(SafeToSpendEngine.compute(input), .insufficientData)
    }

    /// 传了快照 → 可用现金来自重放（含上月结转），且完整性随快照传播。
    func testBuilderUsesSnapshotCashAndCompleteness() throws {
        let cash = account(initial: 100_000)
        let lastMonth = now.addingTimeInterval(-40 * 86_400)
        let events = [
            EconomicEvent(
                transactionID: TransactionID(), type: .income,
                effects: [EconomicEffect(accountID: cash.id, direction: .increase,
                                         amount: Money(unchecked: 50_000, currency: .cny))],
                occurredAt: lastMonth
            )
        ]
        let snapshot = try FinancialSnapshotBuilder.build(
            accounts: [cash], events: events, ledgerVersion: 3, now: now
        )
        let input = SafeToSpendInputBuilder.build(
            transactions: [], accounts: [cash], categories: [],
            recurring: [], incomeModel: nil, goals: [],
            bufferMinor: nil, reference: now, currency: .cny,
            snapshot: snapshot
        )
        XCTAssertEqual(input.availableCashMinor, 150_000,
                       "上月结转必须计入（修前的『期初 + 本月净流』会得到 100000）")
        XCTAssertEqual(input.balanceCompleteness, .complete)
    }
}

/// C-08 剩余部分：**"义务未知"不能当成"义务为零"**。
///
/// 审计原话：最该保守的用户（还没录房租/还款/保险）反而拿到偏高的"可放心花"，
/// 而且只标了一个"约"字。区分两件事：
///   · 用了 ≥30 天且没有周期项 → 确实没有固定支出（记 0，可给确定结论）；
///   · 新用户/历史太短 → 义务未知 → **拒绝给数字**。
///
/// 门槛从 60 天收紧到 30 天（2026-11-01）：60 天意味着**头两个月首页旗舰数字
/// 永远是"暂无法可靠估算"**（用户实测反馈）。30 天时周缴/双周缴已被识别，
/// 月缴型即使未识别、"一个月毫无周期痕迹"也足以判 known；结果仍被 A-04
/// 的估算项降级为「约」，不会冒充确定值。
final class SafeToSpendObligationsAvailabilityTests: XCTestCase {
    private let tz = TimeZone(identifier: "Asia/Shanghai")!
    private func account(initial: Int64 = 3_000_000) -> Account {
        Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: initial)
    }
    private func expense(daysAgo: Double, at now: Date) -> Transaction {
        Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 10_000, currency: .cny),
            occurredAt: now.addingTimeInterval(-daysAgo * 86_400), source: .manual
        )
    }
    private func snapshot(_ account: Account) throws -> FinancialSnapshot {
        try FinancialSnapshotBuilder.build(accounts: [account], events: [], ledgerVersion: 1)
    }

    /// 新用户（只有几天历史、没有周期项）→ 义务未知 → 不给数字。
    func testNewUserWithUnknownObligationsGetsNoNumber() throws {
        let now = Date()
        let cash = account()
        let input = SafeToSpendInputBuilder.build(
            transactions: [expense(daysAgo: 3, at: now)], accounts: [cash], categories: [],
            recurring: [], incomeModel: nil, goals: [],
            bufferMinor: nil, reference: now, currency: .cny, snapshot: try snapshot(cash)
        )
        XCTAssertEqual(input.obligationsAvailability, .unknown)
        XCTAssertNil(input.expectedObligationsMinor)
        XCTAssertEqual(SafeToSpendEngine.compute(input), .insufficientData,
                       "义务未知时不许给出可放心花（会把额度算高）")
    }

    /// 门槛边界：29 天仍拒给数字；30 天起视为已知零义务。
    /// （2026-11-01 从 60 天收紧到 30 天：60 天意味着头两个月旗舰数字永远不可估算。）
    func testObligationKnownThresholdIsThirtyDays() throws {
        let now = Date()
        let cash = account()
        let justUnder = SafeToSpendInputBuilder.build(
            transactions: [expense(daysAgo: 29, at: now), expense(daysAgo: 1, at: now)],
            accounts: [cash], categories: [],
            recurring: [], incomeModel: nil, goals: [],
            bufferMinor: nil, reference: now, currency: .cny, snapshot: try snapshot(cash)
        )
        XCTAssertEqual(justUnder.obligationsAvailability, .unknown, "29 天还差一点——样本不足")

        let justOver = SafeToSpendInputBuilder.build(
            transactions: [expense(daysAgo: 31, at: now), expense(daysAgo: 1, at: now)],
            accounts: [cash], categories: [],
            recurring: [], incomeModel: nil, goals: [],
            bufferMinor: nil, reference: now, currency: .cny, snapshot: try snapshot(cash)
        )
        XCTAssertEqual(justOver.obligationsAvailability, .known, "30 天起不再因义务未知拒绝给数")
        XCTAssertNotEqual(SafeToSpendEngine.compute(justOver), .insufficientData)
    }

    /// 用了 ≥30 天且没有周期项 → 认为确实没有固定支出 → 可以给确定结论。
    func testEstablishedUserWithNoRecurringIsTreatedAsKnownZero() throws {
        let now = Date()
        let cash = account()
        let input = SafeToSpendInputBuilder.build(
            transactions: [expense(daysAgo: 35, at: now), expense(daysAgo: 2, at: now)],
            accounts: [cash], categories: [],
            recurring: [], incomeModel: nil, goals: [],
            bufferMinor: nil, reference: now, currency: .cny, snapshot: try snapshot(cash)
        )
        XCTAssertEqual(input.obligationsAvailability, .known)
        XCTAssertEqual(input.expectedObligationsMinor, 0, "已知为零要记 0，而不是留 nil")
        // 这里收入/目标/缓冲仍是未知（nil），所以结果会是「约」——那是**其它项**缺，
        // 与义务无关；关键是不能因为义务而拒绝给数。
        XCTAssertNotEqual(SafeToSpendEngine.compute(input), .insufficientData)

        // 六项齐全 + 义务已知为零 → 才允许"确定值"
        var full = SafeToSpendInput(
            availableCashMinor: 3_000_000, reliableExpectedIncomeMinor: 0,
            expectedObligationsMinor: 0, requiredGoalContributionMinor: 0,
            minimumCashBufferMinor: 0, riskAdjustmentMinor: 0
        )
        XCTAssertEqual(SafeToSpendEngine.compute(full), .exact(3_000_000))
        // 同一份输入，只把义务改成"未知" → 必须拒绝给数
        full.obligationsAvailability = .unknown
        XCTAssertEqual(SafeToSpendEngine.compute(full), .insufficientData)
    }
}

/// A-04：含估算项的输入不能标"确定"。
final class SafeToSpendEstimateGradingTests: XCTestCase {
    func testInputWithEstimatedObligationsIsNotExact() {
        var input = SafeToSpendInput(
            availableCashMinor: 1_000_000,
            reliableExpectedIncomeMinor: 100_000,
            expectedObligationsMinor: 50_000,
            requiredGoalContributionMinor: 20_000,
            minimumCashBufferMinor: 200_000,
            riskAdjustmentMinor: 30_000
        )
        // 六项齐全、无估算 → 确定值
        XCTAssertEqual(SafeToSpendEngine.compute(input), .exact(800_000))
        // 标记为含估算 → 只能给"约"
        input.hasEstimatedInputs = true
        guard case .approximate = SafeToSpendEngine.compute(input) else {
            return XCTFail("含估算项时不能给确定值")
        }
    }
}
