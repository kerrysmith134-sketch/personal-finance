import Foundation
import YuzhangDomain
import YuzhangFinance
import YuzhangAI
import YuzhangShared

// Financial API（Product → 内核的统一入口，docs/01 §7 架构图；UI 永不直接碰 Repository，INV-04）。

/// 首页状态（Home = State，首卡 Safe-to-Spend）。
public struct HomeState: Sendable {
    public enum EstimateDisplay: Sendable, Equatable {
        case exact(Int64)         // ¥X（精确）
        case approximate(Int64)   // 约 ¥X
        case unavailable          // 暂无法可靠估算

        /// 数值（不可估算时为 nil）。用于把首页卡上这**同一个数**传给别的入口
        /// （如 Ask 回答"还能花多少"），避免同一件事两处各算一遍而口径漂移。
        public var minorValue: Int64? {
            switch self {
            case .exact(let value), .approximate(let value): return value
            case .unavailable: return nil
            }
        }
    }

    public let monthSpentMinor: Int64
    public let monthIncomeMinor: Int64
    public let safeToSpend: EstimateDisplay
    public let headline: String?      // AI Brief 第一行（「一切正常」可为 nil 摘要）
    public let ledgerVersion: Int64
    /// 额度被扣减项吃光的解释（结果 ≤0 时 UI 必须说明原因）
    public let explanation: SafeToSpendEngine.Explanation?

    public init(
        monthSpentMinor: Int64, monthIncomeMinor: Int64,
        safeToSpend: EstimateDisplay, headline: String?, ledgerVersion: Int64,
        explanation: SafeToSpendEngine.Explanation? = nil
    ) {
        self.monthSpentMinor = monthSpentMinor
        self.monthIncomeMinor = monthIncomeMinor
        self.safeToSpend = safeToSpend
        self.headline = headline
        self.ledgerVersion = ledgerVersion
        self.explanation = explanation
    }
}

/// Product 层统一门面：记账 / 首页状态 / Ask。
public final class FinancialAPI: Sendable {
    public let pipeline: RecordPipeline
    public let agent: TransactionAgent
    public let clock: YuzhangClock
    public let timeZone: TimeZone
    public let calendar: Calendar

    public init(
        pipeline: RecordPipeline, agent: TransactionAgent,
        clock: YuzhangClock, timeZone: TimeZone
    ) {
        self.pipeline = pipeline
        self.agent = agent
        self.clock = clock
        self.timeZone = timeZone
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        self.calendar = cal
    }

    // MARK: Tell（解析 → Draft）

    public func draft(from rawInput: String) async throws -> TransactionDraft {
        let extraction = await agent.extract(rawInput)
        return try await pipeline.draft(fromResolved: extraction, rawInput: rawInput)
    }

    public func confirm(
        _ draft: TransactionDraft,
        rawInput: String,
        source: TransactionSource,
        receiptPath: String? = nil
    ) async throws -> Transaction {
        try await pipeline.confirm(draft, rawInput: rawInput, source: source, receiptPath: receiptPath)
    }

    // MARK: Home（State + Safe-to-Spend）

    public func homeState(
        accounts: [Account],
        transactions: [Transaction],
        ledgerVersion: Int64,
        constitutionMinimumBufferMinor: Int64?
    ) -> HomeState {
        let now = clock.now()
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
        let period = DateInterval(start: monthStart, duration: now.timeIntervalSince(monthStart) + 1)
        let currency = accounts.first(where: { $0.isDefault })?.currency ?? accounts.first?.currency ?? .cny
        let flow = CashflowEngine.cashflow(transactions: transactions, period: period, currency: currency)

        // Safe-to-Spend 唯一公式（docs/01 §4）：本月剩余天数 × 日均可用 → 近似档
        let cashLike = accounts
            .filter { $0.type == .cash || $0.type == .bank || $0.type == .eWallet }
            .reduce(0) { $0 + $1.initialBalanceMinor }
        let daysLeft = max(1, (calendar.range(of: .day, in: .month, for: now)?.count ?? 30) - calendar.component(.day, from: now) + 1)
        let pace = Double(flow.expenseMinor) / Double(max(1, period.duration / 86_400))
        let projectedSpend = Int64((pace * Double(daysLeft)).rounded())

        var input = SafeToSpendInput(
            availableCashMinor: cashLike + flow.netMinor,
            minimumCashBufferMinor: constitutionMinimumBufferMinor
        )
        if flow.expenseMinor > 0 {
            input.riskAdjustmentMinor = projectedSpend
        }
        let estimate: HomeState.EstimateDisplay
        switch SafeToSpendEngine.compute(input) {
        case .exact(let v): estimate = .exact(max(0, v))
        case .approximate(let v): estimate = .approximate(max(0, v))
        case .insufficientData: estimate = .unavailable
        }

        return HomeState(
            monthSpentMinor: flow.expenseMinor,
            monthIncomeMinor: flow.incomeMinor,
            safeToSpend: estimate,
            headline: nil, // AI Brief Phase 3b 接入；「一切正常」= nil
            ledgerVersion: ledgerVersion
        )
    }

    // MARK: Ask（先计算再解释）

    public func ask(
        _ question: String,
        transactions: [Transaction],
        categories: [CategoryRecord],
        safeToSpendMinor: Int64? = nil
    ) -> FinancialAnswer {
        let context = AskContext(
            transactions: transactions, categories: categories,
            currency: .cny, timeZone: timeZone,
            // 首页「可放心使用」卡上的同一个数字：Ask 回答"还能花多少"必须与卡片一致，
            // 不允许在 Ask 里另算一遍（同一件事两处各算一遍迟早对不上）。
            safeToSpendMinor: safeToSpendMinor
        )
        return AskEngine.answer(question, context: context, reference: clock.now(), calendar: calendar)
    }
}
