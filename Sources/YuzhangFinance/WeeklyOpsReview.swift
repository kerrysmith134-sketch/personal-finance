import Foundation
import YuzhangDomain
import YuzhangShared

// S3（PRD v3 D3）：**本周运营结算**。
//
// 普通记账 App 每周给你一张"花了多少"的报表；代理产品应该回答的是：
// "这周我**替你办了**什么、**省了多少**、**错在哪**。"
// 这是"结果导向"的展示面：数字全部来自动作信封与账本（可复核），不是模型编的。
//
// 纪律：**没做的事不吹**（executed=0 就明说）；失败与撤销如实列出；
// 金额只在币种匹配时给数字，不拼接币种代码（项目卫生规则）。

public struct WeeklyOpsReview: Sendable, Equatable {
    public let period: DateInterval
    /// 已完成（verified）并仍在周期内的动作数。
    public let executedCount: Int
    /// 被用户撤销的动作数（撤销率是质量指标，要展示而不是藏起来）。
    public let revokedCount: Int
    public let failedCount: Int
    /// 用户选择"不做"的数量。
    public let dismissedCount: Int
    /// 经账本验证的订阅取消年化省下（只算 verified 的取消记录）。
    public let verifiedCancellationSavingsAnnualMinor: Int64
    /// 一句话结论（首页/周报用）。
    public let headline: String
    /// 明细行（含失败/撤销原因，最多几行）。
    public let details: [String]

    public init(
        period: DateInterval, executedCount: Int, revokedCount: Int, failedCount: Int,
        dismissedCount: Int, verifiedCancellationSavingsAnnualMinor: Int64,
        headline: String, details: [String]
    ) {
        self.period = period
        self.executedCount = executedCount
        self.revokedCount = revokedCount
        self.failedCount = failedCount
        self.dismissedCount = dismissedCount
        self.verifiedCancellationSavingsAnnualMinor = verifiedCancellationSavingsAnnualMinor
        self.headline = headline
        self.details = details
    }

    /// 组装本期结算（纯函数，可重放）。
    ///
    /// - `envelopes`: 全部动作信封（内部按 `updatedAt` 归属本期）。
    /// - `cancellations`: 订阅取消记录（用账本重新判定 verified）。
    public static func compose(
        period: DateInterval,
        envelopes: [ActionEnvelope],
        cancellations: [SubscriptionCancellation],
        transactions: [Transaction],
        currency: CurrencyCode,
        now: Date,
        calendar: Calendar = .current
    ) -> WeeklyOpsReview {
        let inPeriod = envelopes.filter { period.contains($0.updatedAt) }
        let executed = inPeriod.filter { $0.state == .verified }
        let revoked = inPeriod.filter { $0.state == .revoked }
        let failed = inPeriod.filter { $0.state == .failed }
        let dismissed = inPeriod.filter { $0.state == .expired }

        var savings: Int64 = 0
        for record in cancellations {
            let outcome = SubscriptionCancellationEngine.evaluate(
                record, transactions: transactions, now: now
            )
            if outcome.state == .verified, let annual = outcome.annualSavingMinor {
                savings = SafeInt64.adding(savings, annual)
            }
        }

        var detailLines: [String] = []
        // 失败与撤销如实列出（最多各 2 条，避免结算页变日志）
        for envelope in failed.prefix(2) {
            let reason = envelope.failureReason ?? "原因未知"
            detailLines.append("没办成：\(envelope.previewText)（\(reason)）")
        }
        for envelope in revoked.prefix(2) {
            detailLines.append("已撤销：\(envelope.previewText)")
        }
        if dismissed.count > 2 {
            detailLines.append("另有 \(dismissed.count - 2) 件你选择了不做")
        }
        if savings > 0, currency == .cny {
            detailLines.append("订阅取消已由账本验证：一年少花约 \(MoneyText.format(minor: savings))")
        } else if savings > 0 {
            detailLines.append("订阅取消已由账本验证（币种非本币，金额略）")
        }

        let headline: String
        if executed.isEmpty, revoked.isEmpty, failed.isEmpty, dismissed.isEmpty, savings == 0 {
            headline = "这周没有需要我办的事。"
        } else if executed.isEmpty, savings == 0 {
            headline = "这周没有办成的事" + (failed.isEmpty ? "。" : "，有 \(failed.count) 件没办成。")
        } else {
            var text = "这周我替你办了 \(executed.count) 件事"
            if currency == .cny, savings > 0 {
                text += "，并验证少花约 \(MoneyText.format(minor: savings))/年"
            }
            if failed.count > 0 { text += "；\(failed.count) 件没办成" }
            if revoked.count > 0 { text += "；\(revoked.count) 件被你撤销" }
            headline = text + "。"
        }

        return WeeklyOpsReview(
            period: period, executedCount: executed.count,
            revokedCount: revoked.count, failedCount: failed.count,
            dismissedCount: dismissed.count,
            verifiedCancellationSavingsAnnualMinor: savings,
            headline: headline, details: detailLines
        )
    }

    /// 本周（按注入日历，周一到周日）的区间。
    public static func currentWeekInterval(reference: Date, calendar: Calendar) -> DateInterval {
        let startOfDay = calendar.startOfDay(for: reference)
        // weekday: 1=周日 … 7=周六。回退到最近的周一。
        let weekday = calendar.component(.weekday, from: startOfDay)
        let daysBack = (weekday + 5) % 7
        let weekStart = calendar.date(byAdding: .day, value: -daysBack, to: startOfDay) ?? startOfDay
        let end = calendar.date(byAdding: .day, value: 7, to: weekStart) ?? weekStart
        return DateInterval(start: weekStart, end: end)
    }
}
