import Foundation
import YuzhangDomain

// L2 财务状态补全（docs/13 §1.03 缺口）：
// 规格要求的状态量 Balance / Cashflow / Spending / Savings / Net Worth / Liquidity / Debt
// / Recurring / Financial Events / Safe-to-Spend / Financial Health —— 本文件补齐
// Savings、Net Worth、Liquidity、Debt、Financial Health 五项。
//
// 全部为 Ledger 派生（INV-05），确定性、可解释、不推测。
// 信用卡语义（EconomicEventFactory）：卡内消费 → 该账户 balance decrease，
// 因此余额天然为负 = 负债，无需另立 Liability 表；净值 = Σ 账户 balance。

// MARK: - 资产负债表

public struct BalanceSheet: Hashable, Sendable {
    public struct Line: Hashable, Sendable {
        public let accountID: AccountID
        public let name: String
        public let type: AccountType
        public let balanceMinor: Int64
    }

    public let assets: [Line]
    public let liabilities: [Line]
    public let totalAssetsMinor: Int64
    public let totalLiabilitiesMinor: Int64
    /// 净值 = 资产 − 负债（信用卡负余额自然计入负债）。
    public let netWorthMinor: Int64
    /// 流动性资产：现金 / 银行 / 电子钱包（不含信用卡额度）。
    public let liquidAssetsMinor: Int64
    /// 流动性覆盖天数 = 流动性资产 / 日均支出（无消费数据时 nil）。
    public let liquidityDays: Int?
    /// 负债率 = 负债 / 资产（无资产时 nil）。
    public let debtRatioPercent: Double?
    public let health: FinancialHealth
}

/// 财务健康度（确定性分级 + 逐条理由，禁止单一黑箱分数）。
public struct FinancialHealth: Hashable, Sendable {
    public enum Level: String, Sendable {
        case strong = "稳健"
        case healthy = "健康"
        case attention = "需关注"
        case atRisk = "有风险"
        case unknownLevel = "数据不足"
    }

    public let level: Level
    public let reasons: [String]
}

public enum BalanceSheetEngine {
    /// 从重放后的余额构建资产负债表。`balances` 来自 FinancialStateEngine（唯一事实源）。
    public static func sheet(
        accounts: [Account],
        balances: [AccountID: SignedAmount],
        monthlyAverageExpenseMinor: Int64?,
        bufferMinor: Int64?
    ) -> BalanceSheet {
        var assets: [BalanceSheet.Line] = []
        var liabilities: [BalanceSheet.Line] = []
        var totalAssets: Int64 = 0
        var totalLiabilities: Int64 = 0
        var liquid: Int64 = 0

        for account in accounts where account.status == .active {
            // 非主币种账户不并入同一净值口径（避免把日元当人民币相加）
            guard account.currency == .cny else { continue }
            let balance = balances[account.id]?.minorUnits ?? account.initialBalanceMinor
            let line = BalanceSheet.Line(
                accountID: account.id, name: account.name, type: account.type, balanceMinor: balance
            )
            if account.type == .creditCard {
                if balance < 0 {
                    liabilities.append(line)
                    totalLiabilities += -balance
                } else if balance > 0 {
                    // 卡内正余额 = 溢缴款，计入资产
                    assets.append(line)
                    totalAssets += balance
                }
            } else {
                if balance >= 0 {
                    assets.append(line)
                    totalAssets += balance
                } else {
                    liabilities.append(line)
                    totalLiabilities += -balance
                }
                // 负余额已经计入负债（上面分支），这里再加一遍等于**同一笔钱扣两次**：
                // 既算欠款、又把流动性资产拉低。流动性只累计为正的可用余额。
                liquid += max(0, balance)
            }
        }

        let netWorth = totalAssets - totalLiabilities
        let liquidityDays: Int? = {
            guard let pace = monthlyAverageExpenseMinor, pace > 0 else { return nil }
            return Int(Double(liquid) / (Double(pace) / 30.0))
        }()
        let debtRatio: Double? = totalAssets > 0 ? Double(totalLiabilities) / Double(totalAssets) * 100 : nil

        let health = assess(
            netWorthMinor: netWorth, liquidMinor: liquid, liabilitiesMinor: totalLiabilities,
            liquidityDays: liquidityDays, debtRatioPercent: debtRatio, bufferMinor: bufferMinor
        )

        return BalanceSheet(
            assets: assets.sorted { $0.balanceMinor > $1.balanceMinor },
            liabilities: liabilities.sorted { $0.balanceMinor > $1.balanceMinor },
            totalAssetsMinor: totalAssets,
            totalLiabilitiesMinor: totalLiabilities,
            netWorthMinor: netWorth,
            liquidAssetsMinor: liquid,
            liquidityDays: liquidityDays,
            debtRatioPercent: debtRatio,
            health: health
        )
    }

    /// 健康度分级：先判硬风险（净资产为负 / 流动性不足缓冲），再判稳健。
    static func assess(
        netWorthMinor: Int64,
        liquidMinor: Int64,
        liabilitiesMinor: Int64,
        liquidityDays: Int?,
        debtRatioPercent: Double?,
        bufferMinor: Int64?
    ) -> FinancialHealth {
        var reasons: [String] = []
        var level: FinancialHealth.Level = .unknownLevel

        if netWorthMinor < 0 {
            reasons.append("净资产为负（负债高于资产）")
            level = .atRisk
        }
        if let buffer = bufferMinor, buffer > 0, liquidMinor < buffer {
            reasons.append("流动性资产低于安全底线")
            if level != .atRisk { level = .attention }
        }
        if let debtRatio = debtRatioPercent, debtRatio >= 50 {
            reasons.append(String(format: "负债率 %.0f%% 偏高", debtRatio))
            if level == .unknownLevel || level == .healthy || level == .strong { level = .attention }
        }
        if level == .unknownLevel {
            if let days = liquidityDays {
                if days >= 180 {
                    level = .strong
                    reasons.append("流动性覆盖约 \(days) 天，缓冲充足")
                } else if days >= 90 {
                    level = .healthy
                    reasons.append("流动性覆盖约 \(days) 天")
                } else if days >= 30 {
                    level = .attention
                    reasons.append("流动性覆盖约 \(days) 天，偏紧")
                } else {
                    level = .atRisk
                    reasons.append("流动性覆盖不足 \(days) 天")
                }
            } else {
                reasons.append("消费数据还在积累，暂无法评估流动性覆盖")
            }
        }
        return FinancialHealth(level: level, reasons: reasons)
    }
}

// MARK: - 储蓄（独立状态量，规格要求与 Spending 并列）

public struct SavingsSummary: Hashable, Sendable {
    public let incomeMinor: Int64
    public let expenseMinor: Int64
    /// 结余 = 收入 − 支出（可为负，负号表示净流出）。
    public let savedMinor: Int64
    /// 储蓄率 = 结余 / 收入（收入为 0 时 nil）。
    public let ratePercent: Double?
    /// 实际覆盖天数（用于诚实标注：不足一个月不当作「月储蓄」）。
    public let observedDays: Int
}

public enum SavingsEngine {
    /// 指定周期内的储蓄。`observedDays` 用于提示样本是否足以代表「每月」。
    public static func summary(
        transactions: [Transaction],
        period: DateInterval,
        currency: CurrencyCode,
        calendar: Calendar = .current
    ) -> SavingsSummary {
        var income: Int64 = 0
        var expense: Int64 = 0
        for t in transactions where t.countsTowardTotals {
            guard t.amount.currency == currency, containsHalfOpen(t.occurredAt, period) else { continue }
            switch t.type {
            case .income: income += t.amount.minorUnits
            case .expense: expense += t.amount.minorUnits
            case .refund: expense -= t.amount.minorUnits   // 退款冲减支出（与 CashflowEngine 同口径）
            case .transfer: break                          // 转账中性（INV）
            case .adjustment: break                        // 余额校准改余额，不改收支（INV-02：校准不是消费）
            }
        }
        // 支出可能被退款压到负数（当月退的比花的多）——储蓄口径不许出现负支出
        let netExpense = max(0, expense)
        let saved = income - netExpense
        let rate: Double? = income > 0 ? Double(saved) / Double(income) * 100 : nil
        let days = max(0, Int((period.duration / 86_400).rounded()))
        return SavingsSummary(
            incomeMinor: income, expenseMinor: netExpense, savedMinor: saved,
            ratePercent: rate, observedDays: days
        )
    }
}
