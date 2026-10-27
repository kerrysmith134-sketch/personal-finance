import Foundation
import YuzhangDomain
import YuzhangShared

// 净值历史（L2 状态量的时间维度）：从账本重放出「每周的净值」，
// 让「净值是怎么一步步变化的」可见，而不是只有当前截面值。
// 单次遍历（事件按时间排序 + 指针推进），复杂度 O(events + weeks)。

public struct NetWorthPoint: Hashable, Sendable {
    public let date: Date
    public let netWorthMinor: Int64
}

public enum NetWorthHistoryEngine {
    /// 近 `weeks` 周的每周净值（含当前）。外币账户不并入（与 BalanceSheet 同口径）。
    /// 事件在两个边界之间的按发生顺序应用；指针只前进（单遍）。
    public static func history(
        accounts: [Account],
        events: [EconomicEvent],
        weeks: Int = 12,
        reference: Date,
        currency: CurrencyCode = .cny
    ) -> [NetWorthPoint] {
        let tracked = accounts.filter { $0.currency == currency }
        guard !tracked.isEmpty else { return [] }
        var balances: [AccountID: Int64] = Dictionary(
            uniqueKeysWithValues: tracked.map { ($0.id, $0.initialBalanceMinor) }
        )

        // 周边界：从旧到新（reference 向前数 weeks 周，含当前）
        var boundaries: [Date] = []
        for week in stride(from: weeks, through: 0, by: -1) {
            boundaries.append(reference.addingTimeInterval(Double(-week * 7) * 86_400))
        }

        let sortedEvents = events
            .filter { event in
                // 只应用触及被追踪账户的事件（外币事件不影响本口径）
                event.effects.contains { effect in balances[effect.accountID] != nil }
            }
            .sorted { $0.occurredAt < $1.occurredAt }

        var points: [NetWorthPoint] = []
        var cursor = 0
        for boundary in boundaries {
            while cursor < sortedEvents.count, sortedEvents[cursor].occurredAt <= boundary {
                for effect in sortedEvents[cursor].effects {
                    if balances[effect.accountID] != nil {
                        let delta = effect.direction == .increase
                            ? effect.amount.minorUnits
                            : -effect.amount.minorUnits
                        // 溢出不静默回绕（B-22）：饱和到边界并留日志。
                        // 净值历史是展示数据，宁可显示"到顶了"也不要显示一个回绕后的负数。
                        let (next, overflow) = (balances[effect.accountID] ?? 0).addingReportingOverflow(delta)
                        if overflow {
                            YuzhangLog.warning("净值历史累加溢出（账户 \(effect.accountID)），已饱和到边界")
                            balances[effect.accountID] = delta >= 0 ? Int64.max : Int64.min
                        } else {
                            balances[effect.accountID] = next
                        }
                    }
                }
                cursor += 1
            }
            var netWorth: Int64 = 0
            var netOverflowed = false
            for value in balances.values {
                let (next, overflow) = netWorth.addingReportingOverflow(value)
                if overflow {
                    netOverflowed = true
                    netWorth = value >= 0 ? Int64.max : Int64.min
                } else {
                    netWorth = next
                }
            }
            if netOverflowed {
                YuzhangLog.warning("净值合计溢出（\(boundary)），已饱和到边界")
            }
            points.append(NetWorthPoint(date: boundary, netWorthMinor: netWorth))
        }
        return points
    }
}
