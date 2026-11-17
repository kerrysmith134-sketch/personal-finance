import Foundation
import YuzhangDomain
import YuzhangShared

// S5（YuZhang 2.0 §9）：**财务改善指标**——成功不该用 DAU/记账笔数衡量。
//
// 但必须诚实：净资产上涨可能来自收入变化或市场波动，**不能把一切都归功于语账**。
// 所以每条改善都同时给出"可能原因"的免责说明，不做虚假归因。

public struct FinancialImprovementSignals: Sendable, Equatable {
    public let currentSavingsRatePercent: Double?
    public let previousSavingsRatePercent: Double?
    /// 应急缓冲覆盖月数（可动用现金 / 月均支出）。
    public let bufferCoverageMonths: Double?
    public let netWorthDeltaMinor: Int64?
    public let currency: CurrencyCode

    public init(
        currentSavingsRatePercent: Double?, previousSavingsRatePercent: Double?,
        bufferCoverageMonths: Double?, netWorthDeltaMinor: Int64?,
        currency: CurrencyCode
    ) {
        self.currentSavingsRatePercent = currentSavingsRatePercent
        self.previousSavingsRatePercent = previousSavingsRatePercent
        self.bufferCoverageMonths = bufferCoverageMonths
        self.netWorthDeltaMinor = netWorthDeltaMinor
        self.currency = currency
    }
}

public struct FinancialImprovementReport: Sendable, Equatable {
    public let lines: [String]
    /// 免责声明（必须展示：改善不全是产品的功劳）。
    public let disclaimer: String
    public let hasMeasurableImprovement: Bool

    public static let defaultDisclaimer =
        "这些变化也可能来自收入变化或市场波动，不代表全部归功于语账。"
}

public enum FinancialImprovementEngine {
    public static func assess(_ signals: FinancialImprovementSignals) -> FinancialImprovementReport {
        var lines: [String] = []
        var improved = false

        if let current = signals.currentSavingsRatePercent,
           let previous = signals.previousSavingsRatePercent {
            let delta = current - previous
            if delta >= 1 {
                improved = true
                lines.append("储蓄率从 \(percent(previous)) 提升到 \(percent(current))。")
            } else if delta <= -1 {
                lines.append("储蓄率从 \(percent(previous)) 降到 \(percent(current))，可能是临时支出。")
            } else {
                lines.append("储蓄率基本稳定（\(percent(current))）。")
            }
        }
        if let coverage = signals.bufferCoverageMonths {
            if coverage >= 3 {
                // 这是"健康水平"而不是"改善幅度"：只有相对上一期的变化才算改善
                lines.append("应急储备已覆盖约 \(String(format: "%.1f", coverage)) 个月支出。")
            } else if coverage > 0 {
                lines.append("应急储备约 \(String(format: "%.1f", coverage)) 个月支出（目标 3 个月）。")
            }
        }
        if let delta = signals.netWorthDeltaMinor, delta != 0 {
            let sign = delta > 0 ? "增加" : "减少"
            // 金额格式只在币种为 CNY 时给具体数字（币种呈现唯一口径）
            if signals.currency == .cny {
                // abs(Int64.min) 会 trap：负向饱和差必须走安全幅值（与 SafeInt64 同一口径）
                let magnitude = delta == Int64.min ? Int64.max : abs(delta)
                lines.append("净资产较上期\(sign) \(MoneyText.format(minor: magnitude))。")
            } else {
                lines.append("净资产较上期\(sign)（非本币，金额略）。")
            }
            if delta > 0 { improved = true }
        }
        if lines.isEmpty {
            lines.append("目前还看不出可衡量的改善（继续记录，下个周期再看）。")
        }
        return FinancialImprovementReport(
            lines: lines,
            disclaimer: FinancialImprovementReport.defaultDisclaimer,
            hasMeasurableImprovement: improved
        )
    }

    private static func percent(_ value: Double) -> String {
        String(format: "%.0f%%", value)
    }
}
