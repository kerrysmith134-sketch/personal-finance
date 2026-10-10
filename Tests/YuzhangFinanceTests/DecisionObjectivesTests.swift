import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// Decision 的 O0-O9 目标层级（INV-12 编码）与分解置信度（规格 186990）。
final class DecisionObjectivesTests: XCTestCase {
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

    // MARK: 硬门（INV-12：硬约束不可被 Utility 抵消）

    func testHardGateBlocksOnO2Failure() {
        let checks = [
            ObjectiveCheck(level: .o2HardConstraint, passed: false, reason: "击穿最低现金缓冲"),
            ObjectiveCheck(level: .o8Optimization, passed: true, reason: "有优惠"),
            ObjectiveCheck(level: .o9Convenience, passed: true, reason: "现在买省事"),
        ]
        let gate = ObjectiveGate.evaluate(checks)
        XCTAssertTrue(gate.blocked, "O2 硬约束失败必须阻断")
        XCTAssertEqual(gate.blockingLevel, .o2HardConstraint)
        XCTAssertTrue(gate.reason?.contains("不可被其他收益抵消") == true)
    }

    func testSoftObjectiveFailureAloneDoesNotBlock() {
        // 仅 O8（优化）失败：不阻断，作为权衡因素
        let checks = [
            ObjectiveCheck(level: .o8Optimization, passed: false, reason: "超出预算但可承受"),
        ]
        let gate = ObjectiveGate.evaluate(checks)
        XCTAssertFalse(gate.blocked, "O5-O9 是可权衡层级，单独失败不阻断")
        XCTAssertNil(gate.blockingLevel)
    }

    func testHighestPriorityFailureWins() {
        let checks = [
            ObjectiveCheck(level: .o3Liquidity, passed: false, reason: "现金耗尽"),
            ObjectiveCheck(level: .o2HardConstraint, passed: false, reason: "击穿缓冲"),
        ]
        let gate = ObjectiveGate.evaluate(checks)
        XCTAssertEqual(gate.blockingLevel, .o2HardConstraint, "O2 优先级高于 O3，报告 O2")
    }

    func testDebtIsHardGateButGoalsAreNot() {
        XCTAssertTrue(ObjectiveLevel.o4Debt.isHardGate, "O4 债务义务是硬门")
        XCTAssertFalse(ObjectiveLevel.o5CoreGoals.isHardGate, "O5 核心目标可权衡（逾期≠不可行）")
    }

    // MARK: 分解置信度

    func testConfidenceDecomposesIntoFourComponents() {
        var ledger: [Transaction] = []
        for day in 1...100 { ledger.append(tx(.expense, 100, daysAgo: Double(day))) }
        ledger.append(tx(.income, 30_000, daysAgo: 5))
        let confidence = DecisionConfidenceBuilder.build(
            sufficiency: .d4Strong, transactions: ledger,
            recurringCount: 3, dailyPace: 10_000, dailySigma: 2_000,
            currency: cny, reference: reference
        )
        XCTAssertEqual(confidence.components.count, 4, "数据充分度/历史覆盖/预测稳定度/义务可见度")
        XCTAssertTrue(confidence.components.contains { $0.name == "数据充分度" && $0.value == 0.9 })
        XCTAssertTrue(confidence.components.contains { $0.name == "历史覆盖" && $0.value == 1.0 },
                      "100 天历史 → 覆盖满分")
        XCTAssertTrue(confidence.components.contains { $0.name == "义务可见度" && $0.value == 0.9 },
                      "3 项周期义务 → 高可见度")
        // 波动小（σ/均值 = 0.2）→ 稳定度高
        let stability = confidence.components.first { $0.name == "预测稳定度" }
        XCTAssertGreaterThan(stability?.value ?? 0, 0.8)
    }

    func testLimitingFactorIsTheWeakestComponent() {
        let confidence = DecisionConfidenceBuilder.build(
            sufficiency: .d1Minimal, transactions: [],
            recurringCount: 0, dailyPace: 10_000, dailySigma: 9_000,
            currency: cny, reference: reference
        )
        let limiting = try! XCTUnwrap(confidence.limitingFactor)
        // 空账本：历史覆盖 = 0 才是最短板（数据充分度 0.3 不是最小值）
        XCTAssertEqual(limiting.name, "历史覆盖")
        XCTAssertEqual(limiting.value, 0.0, accuracy: 0.001)
        XCTAssertTrue(confidence.components.allSatisfy { limiting.value <= $0.value },
                      "最短板必须是全部分量中的最小值")
    }

    // MARK: 集成：DecisionEngine 答案带上检查与置信

    func testEvaluateAttachesObjectivesAndConfidence() {
        var ledger: [Transaction] = []
        for day in 1...100 { ledger.append(tx(.expense, 100, daysAgo: Double(day))) }
        ledger.append(tx(.income, 30_000, daysAgo: 5))
        let accounts = [Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 5_000_000)]

        let answer = DecisionEngine.evaluate(
            question: "能不能买 ¥3,000 的电脑", transactions: ledger, accounts: accounts,
            recurring: [], constitutionBufferMinor: 1_000_000,
            reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let hardGate = try! XCTUnwrap(answer.hardGate)
        XCTAssertFalse(hardGate.blocked, "余量充足时不应阻断")
        let buyNow = try! XCTUnwrap(answer.options.first { !$0.isNoAction && $0.verdict != .infeasible })
        XCTAssertTrue(buyNow.objectiveChecks.contains {
            $0.level == .o2HardConstraint && $0.passed
        }, "可行选项的 O2 检查应为通过")
        let confidence = try! XCTUnwrap(answer.confidence)
        XCTAssertEqual(confidence.components.count, 4)
    }

    /// O2 失败 → infeasible 且硬门阻断，与 INV-12 测试互补（这里是引擎集成路径）。
    func testEvaluateBlocksWhenBufferBreached() {
        var ledger: [Transaction] = []
        for day in 1...100 { ledger.append(tx(.expense, 100, daysAgo: Double(day))) }
        let accounts = [Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 400_000)]

        let answer = DecisionEngine.evaluate(
            question: "能不能买 ¥3,000 的电脑", transactions: ledger, accounts: accounts,
            recurring: [], constitutionBufferMinor: 200_000,
            reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let hardGate = try! XCTUnwrap(answer.hardGate)
        XCTAssertTrue(hardGate.blocked, "现金 4,000 买 3,000 且缓冲 2,000 → 必然击穿")
        XCTAssertEqual(hardGate.blockingLevel, .o2HardConstraint)
        XCTAssertTrue(answer.options.contains { $0.verdict == .infeasible })
    }
}
