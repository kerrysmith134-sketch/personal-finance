import XCTest
import Foundation
import YuzhangData
import YuzhangDomain
import YuzhangFinance
import YuzhangShared
@testable import YuzhangProduct

/// P1-5：跨引擎一致性——**同一份财务事实，所有派生引擎必须得到同一个"当前现金"**。
///
/// 审计点名的病根：余额表/净值历史/当前现金/现金流预测/情景引擎各算一套。
/// 修完后它们都必须消费 `FinancialSnapshot`；这条测试用同一份账本证明
/// 首页（Safe-to-Spend）、决策（能不能买）、情景（如果…）看到的是同一个数。
final class CrossEngineConsistencyTests: XCTestCase {
    private var store: LedgerStore!
    private var snapshot: FinancialSnapshot!
    private var account: Account!
    private let tz = TimeZone(identifier: "Asia/Shanghai")!

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000, isDefault: true
        )
        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        let lastMonth = calendar.date(byAdding: .month, value: -1, to: now) ?? now.addingTimeInterval(-40 * 86_400)

        // 上月收入 ¥500（旧口径会把它丢掉 → 这就是引擎之间"现金不一致"的来源）
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("x-income"), type: .income,
            amount: Money(unchecked: 50_000, currency: .cny), accountID: account.id,
            occurredAt: lastMonth, source: .manual
        ))
        // 本月消费 ¥120
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("x-expense"), type: .expense,
            amount: Money(unchecked: 12_000, currency: .cny), accountID: account.id,
            occurredAt: now, source: .manual
        ))

        snapshot = try FinancialSnapshotBuilder.build(
            accounts: try await store.fetchAccounts(),
            events: try await store.fetchEvents(),
            ledgerVersion: try await store.currentLedgerVersion()
        )
    }

    /// 快照余额 = 期初 + 上月收入 − 本月消费 = ¥1,380（138,000 minor）。
    func testSnapshotBalanceIncludesHistoryLegacyWouldMiss() {
        XCTAssertEqual(snapshot.cashTotalMinor, 138_000)
        // 旧口径（期初 + 本月净流）会得到 88,000 —— 差的就是上月结转
        let legacy: Int64 = 100_000 - 12_000
        XCTAssertNotEqual(legacy, snapshot.cashTotalMinor, "这正是各引擎口径分叉的原因")
    }

    /// 首页 Safe-to-Spend 的可用现金 == 快照现金。
    func testSafeToSpendUsesSnapshotCash() async throws {
        let accounts = try await store.fetchAccounts()
        let input = SafeToSpendInputBuilder.build(
            transactions: [], accounts: accounts, categories: [],
            recurring: [], incomeModel: nil, goals: [],
            bufferMinor: nil, reference: Date(), currency: .cny,
            snapshot: snapshot
        )
        XCTAssertEqual(input.availableCashMinor, snapshot.cashTotalMinor)
        XCTAssertEqual(input.balanceCompleteness, .complete)
    }

    /// 决策引擎的"可用现金"行必须等于快照现金（并且标明来自快照，不是旧口径）。
    func testDecisionUsesSnapshotCashAndSaysIt() async throws {
        let transactions = try await store.fetchTransactions()
        let accounts = try await store.fetchAccounts()
        let answer = DecisionEngine.evaluate(
            question: "能不能买 300 的耳机",
            transactions: transactions, accounts: accounts,
            recurring: [], constitutionBufferMinor: nil,
            reference: Date(), currency: .cny, timeZone: tz,
            availableCashMinor: snapshot.cashTotalMinor,
            dataCompleteness: snapshot.completeness
        )
        let expected = MoneyText.format(minor: snapshot.cashTotalMinor)
        XCTAssertTrue(
            answer.calculations.contains { $0.contains("账本重放快照") && $0.contains(expected) },
            "决策引擎必须用快照现金并诚实标注口径，实际：\(answer.calculations)"
        )
    }

    /// 情景引擎：把同一个快照现金传进去，结果必须正好相差"上月结转"那部分，
    /// 说明它消费的是同一个数、而不是自己重算。
    func testScenarioShiftsByExactlyTheHistoryDifference() {
        let question = ScenarioQuestion(monthlyExpenseDeltaMinor: 0, horizonDays: 30)
        let legacy = ScenarioEngine.simulate(
            question: question, transactions: [], accounts: [account],
            goals: [], bufferMinor: 0, reference: Date(), currency: .cny
        )
        let withSnapshot = ScenarioEngine.simulate(
            question: question, transactions: [], accounts: [account],
            goals: [], bufferMinor: 0, reference: Date(), currency: .cny,
            availableCashMinor: snapshot.cashTotalMinor
        )
        let difference = (withSnapshot?.scenarioEndCashMinor ?? 0) - (legacy?.scenarioEndCashMinor ?? 0)
        // 旧路径只看到期初余额；快照多出来的正好是"上月收入 − 本月消费"那段历史
        XCTAssertEqual(difference, snapshot.cashTotalMinor - account.initialBalanceMinor,
                       "情景的起点现金必须就是快照现金（差额=历史净额）")
    }

    /// 三个引擎对"可花多少"的排序必须一致：快照现金越高，三者给出的空间都更大。
    func testAllThreeMoveInTheSameDirection() async throws {
        let accounts = try await store.fetchAccounts()
        let transactions = try await store.fetchTransactions()
        let lowSnapshot = try FinancialSnapshotBuilder.build(
            accounts: accounts, events: [], ledgerVersion: 1
        )
        // 只给构建器一段"历史"，让 C-08 的义务可见度判定认为历史足够（不影响快照与 MTD 现金流）
        let historyOnly = [Transaction(
            accountID: accounts[0].id, type: .expense,
            amount: Money(unchecked: 100, currency: .cny),
            occurredAt: Date().addingTimeInterval(-100 * 86_400), source: .manual
        )]
        func safeToSpend(_ snapshot: FinancialSnapshot) -> Int64 {
            let input = SafeToSpendInputBuilder.build(
                transactions: historyOnly, accounts: accounts, categories: [],
                recurring: [], incomeModel: nil, goals: [],
                bufferMinor: nil, reference: Date(), currency: .cny, snapshot: snapshot
            )
            if case .exact(let value) = SafeToSpendEngine.compute(input) { return value }
            if case .approximate(let value) = SafeToSpendEngine.compute(input) { return value }
            return 0
        }
        func decisionResidue(_ snapshot: FinancialSnapshot) -> String {
            DecisionEngine.evaluate(
                question: "能不能买 300 的耳机", transactions: transactions, accounts: accounts,
                recurring: [], constitutionBufferMinor: nil, reference: Date(),
                currency: .cny, timeZone: tz,
                availableCashMinor: snapshot.cashTotalMinor,
                dataCompleteness: snapshot.completeness
            ).calculations.joined()
        }
        func scenarioEnd(_ snapshot: FinancialSnapshot) -> Int64 {
            ScenarioEngine.simulate(
                question: ScenarioQuestion(monthlyExpenseDeltaMinor: 0, horizonDays: 30),
                transactions: [], accounts: accounts, goals: [], bufferMinor: 0,
                reference: Date(), currency: .cny, availableCashMinor: snapshot.cashTotalMinor
            )?.scenarioEndCashMinor ?? 0
        }
        // 快照现金低（期初 100_000）vs 高（含上月结转 138_000）
        XCTAssertLessThan(safeToSpend(lowSnapshot), safeToSpend(snapshot))
        XCTAssertLessThan(scenarioEnd(lowSnapshot), scenarioEnd(snapshot))
        XCTAssertNotEqual(decisionResidue(lowSnapshot), decisionResidue(snapshot))
    }

}
