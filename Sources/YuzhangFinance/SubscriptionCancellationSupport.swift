import Foundation
import YuzhangDomain
import YuzhangShared

// 从"检测到的周期订阅"生成取消记录（Domain 不能依赖 Finance 的 RecurringSeries，
// 所以这段落在 Finance；纯函数，无副作用）。
extension SubscriptionCancellation {
    /// 取消时间取**最后一次实际扣款日**：那天之后还能正常扣款，说明取消没生效。
    public static func from(series: RecurringSeries, merchantName: String, now: Date) -> SubscriptionCancellation? {
        guard series.kind == .subscription, series.medianAmountMinor > 0,
              series.intervalDays > 0 else { return nil }
        return SubscriptionCancellation(
            merchantID: series.merchantID,
            merchantName: merchantName,
            amountMinor: series.medianAmountMinor,
            currency: series.currency,
            intervalDays: series.intervalDays,
            cancelledAt: series.lastOccurredAt,
            expectedNextChargeAt: series.nextExpectedAt,
            createdAt: now
        )
    }
}


/// 订阅取消状态的**重算**（前台刷新与后台任务共用同一口径）。
///
/// 为什么抽出来：此前这段逻辑只活在 AppModel 的 `refreshSubscriptionVerifications` 里，
/// 后台任务/事件处理器要复用就得抄一份；抄出来就会分叉（今天修好一处、明天另一处旧口径）。
public struct SubscriptionVerificationRefresh: Sendable, Equatable {
    /// 状态发生变化、需要写回存储的记录。
    public let updatedRecords: [SubscriptionCancellation]
    /// 已验证取消的年化节省合计（分）。
    public let verifiedAnnualMinor: Int64
    /// 取消后又扣款的记录（要提醒用户）。
    public let chargedAgain: [SubscriptionCancellation]

    public static func run(
        records: [SubscriptionCancellation], transactions: [Transaction], now: Date
    ) -> SubscriptionVerificationRefresh {
        var updated: [SubscriptionCancellation] = []
        var verifiedTotal: Int64 = 0
        var chargedAgain: [SubscriptionCancellation] = []
        for record in records {
            let outcome = SubscriptionCancellationEngine.evaluate(
                record, transactions: transactions, now: now
            )
            if outcome.state != record.state {
                updated.append(SubscriptionCancellation(
                    id: record.id, merchantID: record.merchantID, merchantName: record.merchantName,
                    amountMinor: record.amountMinor, currency: record.currency,
                    intervalDays: record.intervalDays, cancelledAt: record.cancelledAt,
                    expectedNextChargeAt: record.expectedNextChargeAt,
                    state: outcome.state,
                    verifiedAt: outcome.state == .verified ? now : record.verifiedAt,
                    chargedAgainTransactionID: record.chargedAgainTransactionID,
                    createdAt: record.createdAt
                ))
            }
            switch outcome.state {
            case .verified:
                verifiedTotal = SafeInt64.adding(verifiedTotal, outcome.annualSavingMinor ?? 0)
            case .chargedAgain:
                chargedAgain.append(record)
            case .awaitingVerification:
                break
            }
        }
        return SubscriptionVerificationRefresh(
            updatedRecords: updated, verifiedAnnualMinor: verifiedTotal,
            chargedAgain: chargedAgain
        )
    }
}
