import Foundation
import YuzhangShared

// S2：订阅取消的**验证闭环**（PRD v3 D3「结果导向」）。
//
// 背景：现有 `RecurringEngine.verifiedSavings` 只是"事后观测"——看某个订阅是否
// 悄悄不再扣款。它回答不了用户最关心的一句："我说取消了，到底生效没有？"
//
// 闭环分三段：
//   1. 用户/代理记录「已取消」（cancelledAt + 预期下次扣款日）；
//   2. 等一个周期 + 宽限期，期间**没有任何该商户同额扣款** → verified（省下了）；
//      出现同额扣款 → chargedAgain（取消没生效，要提醒用户）；
//   3. verified 的年化金额进入"已验证节省"（有账本证据，不是估的）。
//
// 纯函数 + 值类型：状态可由账本重算（INV-05），不依赖网络/LLM（INV-02/18）。

public struct SubscriptionCancellationID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public var description: String { rawValue.uuidString }
}

public enum SubscriptionCancellationState: String, Codable, Sendable, CaseIterable {
    /// 用户说已取消，等下个周期验证。
    case awaitingVerification
    /// 到期后确实没有扣款 → 已验证省下。
    case verified
    /// 又扣款了 → 取消未生效。
    case chargedAgain
}

public struct SubscriptionCancellation: Hashable, Codable, Sendable {
    public let id: SubscriptionCancellationID
    public let merchantID: MerchantID
    /// 人话名称（审计/通知用；商户可能被改名，这里保留记录时的名字）。
    public let merchantName: String
    /// 取消前的周期扣款金额（分）。
    public let amountMinor: Int64
    public let currency: CurrencyCode
    /// 扣款周期（天）。
    public let intervalDays: Int
    /// 用户认为的取消时间（此后的扣款才算"取消没生效"）。
    public let cancelledAt: Date
    /// 下一个本应扣款日（等它过去 + 宽限期才能验证）。
    public let expectedNextChargeAt: Date
    public private(set) var state: SubscriptionCancellationState
    public private(set) var verifiedAt: Date?
    /// chargedAgain 时记录"又扣了哪一笔"。
    public private(set) var chargedAgainTransactionID: TransactionID?
    public let createdAt: Date

    public init(
        id: SubscriptionCancellationID = SubscriptionCancellationID(),
        merchantID: MerchantID,
        merchantName: String,
        amountMinor: Int64,
        currency: CurrencyCode,
        intervalDays: Int,
        cancelledAt: Date,
        expectedNextChargeAt: Date,
        state: SubscriptionCancellationState = .awaitingVerification,
        verifiedAt: Date? = nil,
        chargedAgainTransactionID: TransactionID? = nil,
        createdAt: Date
    ) {
        self.id = id
        self.merchantID = merchantID
        self.merchantName = merchantName
        self.amountMinor = amountMinor
        self.currency = currency
        self.intervalDays = intervalDays
        self.cancelledAt = cancelledAt
        self.expectedNextChargeAt = expectedNextChargeAt
        self.state = state
        self.verifiedAt = verifiedAt
        self.chargedAgainTransactionID = chargedAgainTransactionID
        self.createdAt = createdAt
    }

}

public enum SubscriptionCancellationEngine {
    /// 一条记录在给定账本与时间下的判定结果。
    public struct Outcome: Hashable, Sendable {
        public let record: SubscriptionCancellation
        public let state: SubscriptionCancellationState
        /// verified 时的年化省下金额（nil = 尚未验证）。
        public let annualSavingMinor: Int64?
        /// 人话说明（审计/汇报用）。
        public let note: String
    }

    /// 判定（纯函数，可重放）。
    ///
    /// - 期间出现的**同商户、同币种、金额接近（±25%）的支出** = 取消没生效；
    /// - 到 `expectedNextChargeAt + graceDays` 仍无此扣款 = verified；
    /// - 否则继续 awaiting。
    ///
    /// 为什么只认同额附近的扣款：同商户的其他消费（比如 Uber 打车 vs Uber One 月费）
    /// 不能算"取消失败"，否则会把正常消费误报成"取消未生效"。
    public static func evaluate(
        _ record: SubscriptionCancellation,
        transactions: [Transaction],
        now: Date,
        graceDays: Int = 7
    ) -> Outcome {
        guard record.state == .awaitingVerification else {
            return Outcome(
                record: record, state: record.state,
                annualSavingMinor: record.state == .verified ? annualSaving(of: record) : nil,
                note: record.state == .verified ? "已确认取消（账本无扣款）" : "取消未生效（账本出现扣款）"
            )
        }
        let tolerance = max(1, record.amountMinor / 4)
        let suspicious = transactions
            .filter {
                $0.countsTowardTotals
                    && $0.type == .expense
                    && $0.merchantID == record.merchantID
                    && $0.amount.currency == record.currency
                    && $0.occurredAt > record.cancelledAt
                    && abs($0.amount.minorUnits - record.amountMinor) <= tolerance
            }
            .sorted { $0.occurredAt < $1.occurredAt }
        if let charge = suspicious.first {
            return Outcome(
                record: record, state: .chargedAgain, annualSavingMinor: nil,
                // 金额不在这里拼（币种呈现只有一处口径）；UI 用 annualSaving/金额自行渲染
                note: "取消后仍出现一笔周期扣款，取消可能没有生效"
            )
        }
        let deadline = record.expectedNextChargeAt.addingTimeInterval(Double(graceDays) * 86_400)
        guard now >= deadline else {
            return Outcome(
                record: record, state: .awaitingVerification, annualSavingMinor: nil,
                note: "等待下一个周期（\(DateText.monthDay(deadline, timeZone: .current)) 之后可以确认）"
            )
        }
        return Outcome(
            record: record, state: .verified, annualSavingMinor: annualSaving(of: record),
            note: "已验证：取消后没有再扣款"
        )
    }

    public static func annualSaving(of record: SubscriptionCancellation) -> Int64 {
        let days = max(1, record.intervalDays)
        let annual = Double(record.amountMinor) * 365.0 / Double(days)
        return SafeInt64.convertingSaturating(annual.rounded())
    }

    /// 全部记录的已验证省下合计（用于"本周运营结算"）。
    public static func verifiedAnnualSavings(
        _ records: [SubscriptionCancellation],
        transactions: [Transaction],
        now: Date,
        graceDays: Int = 7
    ) -> Int64 {
        var total: Int64 = 0
        for record in records {
            let outcome = evaluate(record, transactions: transactions, now: now, graceDays: graceDays)
            if outcome.state == .verified, let annual = outcome.annualSavingMinor {
                total = SafeInt64.adding(total, annual)
            }
        }
        return total
    }
}


/// 订阅取消记录的存储端口（Data 实现；执行器/引擎只依赖它）。
public protocol SubscriptionCancellationPort: Sendable {
    func saveSubscriptionCancellation(_ record: SubscriptionCancellation) async throws
    func fetchSubscriptionCancellations() async throws -> [SubscriptionCancellation]
    func deleteSubscriptionCancellation(id: SubscriptionCancellationID) async throws
    /// 状态变化（verified / chargedAgain）写回。
    func updateSubscriptionCancellation(_ record: SubscriptionCancellation) async throws
}
