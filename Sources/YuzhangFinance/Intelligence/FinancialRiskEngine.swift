import Foundation
import YuzhangDomain
import YuzhangShared

// 审计 P1「Financial Risk Engine」。此前没有风险引擎：流动性只有一个"天数"，
// 压力测试、还款负担、额度使用率都没有统一口径。
//
// 纪律：
//   · 每条风险都带**数字证据**（金额 / 月数 / 日期），没有证据不出条目；
//   · **没事就不出声**——健康账本返回空数组，不为了"显得智能"凑条目；
//   · 收入不规律时不编收入，而是明说"按固定支出估算能撑多久"（信息级，不是风险）。
// 纯只读（INV-06），不改账本。

public struct FinancialRisk: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case liquidityRunway     // 现金能撑几个月的固定+日常支出
        case bufferBreach        // 基准情景下会击穿安全底线
        case stressBreach        // 压力情景下会透支
        case debtService         // 还款占收入比例过高
        case cardUtilization     // 单张信用卡额度使用率过高
        case incomeIrregular     // 收入不规律（信息级）
    }
    public enum Severity: Int, Hashable, Sendable, Comparable, CaseIterable {
        case info = 0, medium = 1, high = 2
        public static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
        public var displayName: String {
            switch self {
            case .info: return "提示"
            case .medium: return "留意"
            case .high: return "风险"
            }
        }
    }

    public var id: String { kind.rawValue }
    public let kind: Kind
    public let severity: Severity
    public let title: String
    public let detail: String
    /// 关键数字（分 / 月数×100 / 百分比×100——按 kind 解释，见 detail）。
    public let evidenceMinor: Int64?
    public let date: Date?
}

public enum FinancialRiskEngine {
    /// - `monthlyFixedMinor` / `monthlyVariableMinor`：月固定支出 / 月可变支出（来自 ExpenseStructure）；
    /// - `base` / `stress`：事件驱动现金流的基准 / 压力情景。
    public static func assess(
        liquidMinor: Int64,
        monthlyFixedMinor: Int64,
        monthlyVariableMinor: Int64,
        incomeModel: IncomeModel?,
        liabilities: [LiabilitySnapshot],
        bufferMinor: Int64?,
        base: CashflowSimulation?,
        stress: CashflowSimulation?,
        reference: Date = Date()
    ) -> [FinancialRisk] {
        var risks: [FinancialRisk] = []
        let monthlyNeed = SafeInt64.adding(max(0, monthlyFixedMinor), max(0, monthlyVariableMinor))

        // 1) 流动性：现金 ÷ 每月固定+日常 = 能撑几个月
        if monthlyNeed > 0 {
            let months = Double(max(0, liquidMinor)) / Double(monthlyNeed)
            // 口径：< 2 个月是风险（下个月都可能撑不完）；2–6 个月偏薄；≥ 6 个月不出声。
            if months < 2 {
                risks.append(FinancialRisk(
                    kind: .liquidityRunway, severity: .high,
                    title: "现金撑不了两个月",
                    detail: "手头 \(MoneyText.format(minor: max(0, liquidMinor)))，每月固定+日常要 \(MoneyText.format(minor: monthlyNeed))——\(months < 1 ? "不到 1 个月" : "只够 \(Int(months)) 个月")",
                    evidenceMinor: liquidMinor, date: nil
                ))
            } else if months < 6 {
                risks.append(FinancialRisk(
                    kind: .liquidityRunway, severity: .medium,
                    title: "现金缓冲偏薄",
                    detail: "手头的钱够 \(Int(months)) 个月的固定+日常支出（建议 ≥ 6 个月）",
                    evidenceMinor: liquidMinor, date: nil
                ))
            }
        }

        // 2) 缓冲线 / 透支（来自事件驱动推演）
        if let bufferMinor, let base, !base.riskDates.isEmpty {
            risks.append(FinancialRisk(
                kind: .bufferBreach, severity: .medium,
                title: "按现状会碰到安全底线",
                detail: "未来 \(base.points.count - 1) 天里有 \(base.riskDates.count) 天现金低于 \(MoneyText.format(minor: bufferMinor))，最低 \(MoneyText.format(minor: base.minimum.balanceMinor))（\(shortDate(base.minimum.date))）",
                evidenceMinor: base.minimum.balanceMinor, date: base.riskDates.first
            ))
        }
        if let stress, let breach = stress.firstBreachDate {
            risks.append(FinancialRisk(
                kind: .stressBreach, severity: .high,
                title: "压力情景下会透支",
                detail: "压力情景（\(stress.assumptions.explanation)）：\(shortDate(breach)) 现金会变成负数（最低 \(MoneyText.format(minor: stress.minimum.balanceMinor))）",
                evidenceMinor: stress.minimum.balanceMinor, date: breach
            ))
        }

        // 3) 收入与债务
        if let incomeModel, incomeModel.medianAmountMinor > 0, incomeModel.medianIntervalDays > 0 {
            let monthlyIncome = Double(incomeModel.medianAmountMinor) * 30.0 / Double(incomeModel.medianIntervalDays)
            let minimums = liabilities.filter { $0.currency == incomeModel.currency }
                .reduce(Int64(0)) { SafeInt64.adding($0, max(0, $1.minimumPaymentDueMinor)) }
            if minimums > 0, monthlyIncome > 0 {
                let ratio = Double(minimums) / monthlyIncome * 100
                if ratio >= 30 {
                    risks.append(FinancialRisk(
                        kind: .debtService, severity: ratio >= 50 ? .high : .medium,
                        title: ratio >= 50 ? "还款负担过重" : "还款负担偏重",
                        detail: "每月最低还款 \(MoneyText.format(minor: minimums))，占月收入 \(Int(ratio.rounded()))%（\(ratio >= 50 ? "超过" : "接近")50% 警戒线）",
                        evidenceMinor: minimums, date: nil
                    ))
                }
            }
        } else if monthlyNeed > 0 {
            // 没有可用的收入模型：不编收入，只说按固定支出能撑多久。
            let months = Double(max(0, liquidMinor)) / Double(monthlyNeed)
            risks.append(FinancialRisk(
                kind: .incomeIrregular, severity: .info,
                title: "收入没有稳定规律",
                detail: "没找到稳定的收入周期，没法算还款占比；手头的钱按每月 \(MoneyText.format(minor: monthlyNeed)) 能撑 \(Int(months)) 个月",
                evidenceMinor: liquidMinor, date: nil
            ))
        }
        for card in liabilities where card.creditLimitMinor.map({ $0 > 0 }) == true {
            guard let utilization = card.utilization else { continue }
            if utilization >= 0.8 {
                risks.append(FinancialRisk(
                    kind: .cardUtilization, severity: utilization >= 0.9 ? .high : .medium,
                    title: "信用卡额度快用满了",
                    detail: "已用 \(Int((utilization * 100).rounded()))%（\(MoneyText.format(minor: card.outstandingMinor)) / \(MoneyText.format(minor: card.creditLimitMinor ?? 0))）——会影响信用记录，也基本没有周转空间",
                    evidenceMinor: card.outstandingMinor, date: card.paymentDueDate
                ))
            }
        }

        return risks.sorted { $0.severity > $1.severity }
    }

    private static func shortDate(_ date: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "M 月 d 日"; return f.string(from: date)
    }
}
