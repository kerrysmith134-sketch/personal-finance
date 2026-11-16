import Foundation
import YuzhangDomain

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
