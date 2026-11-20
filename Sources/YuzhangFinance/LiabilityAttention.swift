import Foundation
import YuzhangDomain
import YuzhangShared

// C12-B v5：**还款日提醒**——接入统一注意力入口（ControlTower），不另开第二通道。
//
// 规则（确定性）：
// - 只看有还款日的负债，且未还 > 0 或最低还款 > 0；
// - 到期前 7 天内（含已过期 3 天内）才产生候选；
// - 过期 → P1；3 天内 → P2；其余 → P3；
// - episodeKey = debt-due:<account>:<yyyy-MM-dd>，同一天同一卡只提醒一次（去重）。

public enum LiabilityAttention {
    public static let source = "debtDue"

    public static func dueCandidates(
        portfolio: LiabilityPortfolioSnapshot,
        accountNames: [AccountID: String],
        now: Date,
        calendar: Calendar = .current,
        windowDays: Int = 7,
        overdueGraceDays: Int = 3
    ) -> [IntelligenceCandidate] {
        let startOfToday = calendar.startOfDay(for: now)
        return portfolio.liabilities.compactMap { snapshot -> IntelligenceCandidate? in
            guard let due = snapshot.paymentDueDate else { return nil }
            guard snapshot.outstandingMinor > 0 || snapshot.minimumPaymentDueMinor > 0 else { return nil }
            let dueDay = calendar.startOfDay(for: due)
            guard let days = calendar.dateComponents([.day], from: startOfToday, to: dueDay).day else {
                return nil
            }
            guard days <= windowDays, days >= -overdueGraceDays else { return nil }
            let name = accountNames[snapshot.accountID] ?? "负债账户"
            let priority: PriorityLevel = days < 0 ? .p1 : (days <= 3 ? .p2 : .p3)
            let amountText: String
            if snapshot.minimumPaymentDueMinor > 0 {
                amountText = "最低还款约 \(MoneyText.format(minor: snapshot.minimumPaymentDueMinor))"
            } else {
                amountText = "未还约 \(MoneyText.format(minor: snapshot.outstandingMinor))"
            }
            let whenText: String
            if days < 0 {
                whenText = "已逾期 \(-days) 天"
            } else if days == 0 {
                whenText = "今天到期"
            } else {
                whenText = "\(days) 天后（\(due.formatted(.dateTime.month().day()))）到期"
            }
            let urgency: Double = days < 0 ? 1.0 : max(0.3, 1.0 - Double(max(0, days)) / 10.0)
            return IntelligenceCandidate(
                id: "debt-due:\(snapshot.accountID.rawValue.uuidString):\(Self.dayStamp(due, calendar: calendar))",
                source: source,
                title: "「\(name)」还款提醒",
                detail: "\(amountText)，\(whenText)。",
                priority: priority,
                materiality: min(1.0, 0.5 + urgency * 0.5),
                interventionValue: 0.9,
                requiresAction: true,
                evidenceCount: 1,
                expiresAt: calendar.date(byAdding: .day, value: 1, to: dueDay),
                episodeKey: "debt-due:\(snapshot.accountID.rawValue.uuidString):\(Self.dayStamp(due, calendar: calendar))"
            )
        }.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return false }
            return lhs.id < rhs.id
        }
    }

    private static func dayStamp(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
