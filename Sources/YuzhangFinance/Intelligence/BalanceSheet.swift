import Foundation
import YuzhangDomain
import YuzhangShared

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
    /// 外币账户按币种分组（不跨币种相加——INV-01/02：余额是原币真值，折算是统计层的事）。
    /// 空 = 全部 CNY 账户。海外消费场景：美元信用卡/日元现金账户在这里可见。
    public let foreignLines: [CurrencyCode: [Line]]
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
    /// 有账户拿不到重放余额（用了期初余额兜底）→ 这张报表**不完整**。
    /// 审计 B-23：静默回退到期初余额等于把"不知道"当成事实发布。
    public let hasMissingBalances: Bool
    /// 金额累计发生溢出（数据异常）→ 报表数字不可当作准确值。
    public let arithmeticOverflowed: Bool

    // MARK: 多币种净值（V10，opt-in）

    /// 外币资产折成本位币（仅正余额，已按传入汇率折算）。
    public let foreignConvertedAssetsMinor: Int64
    /// 外币负债折成本位币（仅负余额的绝对值）。
    public let foreignConvertedLiabilitiesMinor: Int64
    /// **含外币折算**的净值 = netWorth（本币）+ 外币资产 − 外币负债。
    /// 注意：`netWorthMinor` 仍是**纯本币**口径（既有调用方不受影响）。
    public let netWorthIncludingForeignMinor: Int64
    /// 没有汇率、因此**未计入折算**的币种（Fail Closed：不猜汇率，只如实列名）。
    public let foreignUnconvertedCurrencies: [CurrencyCode]
    /// 本次折算实际使用的汇率（审计：数字怎么来的要能复核）。
    public let foreignRatesUsed: [CurrencyCode: Decimal]

    /// 外币折算是否完整（无外币 / 每个外币币种都有汇率）。
    public var foreignConversionComplete: Bool { foreignUnconvertedCurrencies.isEmpty }

    public var isComplete: Bool { !hasMissingBalances && !arithmeticOverflowed }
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

    public init(level: Level, reasons: [String]) {
        self.level = level
        self.reasons = reasons
    }
}

public enum BalanceSheetEngine {
    /// 从重放后的余额构建资产负债表。`balances` 来自 FinancialStateEngine（唯一事实源）。
    /// - Parameter foreignRates: 可选的外币折算表（币种 → 1 主单位原币 = ? 主单位本币）。
    ///   空表 = 保持既有行为（外币只分组展示、不并入净值）。
    ///   汇率必须由调用方**预先取得**（引擎是同步纯函数，不自己发网络请求）；
    ///   拿不到汇率的外币**不折算**、只在 `foreignUnconvertedCurrencies` 里列名——
    ///   编一个汇率是第二个真相（INV-02）。
    public static func sheet(
        accounts: [Account],
        balances: [AccountID: SignedAmount],
        monthlyAverageExpenseMinor: Int64?,
        bufferMinor: Int64?,
        foreignRates: [CurrencyCode: Decimal] = [:]
    ) -> BalanceSheet {
        var assets: [BalanceSheet.Line] = []
        var liabilities: [BalanceSheet.Line] = []
        var foreignLines: [CurrencyCode: [BalanceSheet.Line]] = [:]
        var totalAssets: Int64 = 0
        var totalLiabilities: Int64 = 0
        var liquid: Int64 = 0
        var hasMissingBalances = false
        var arithmeticOverflowed = false
        var foreignAssets: Int64 = 0
        var foreignLiabilities: Int64 = 0
        var unconverted: [CurrencyCode] = []
        var ratesUsed: [CurrencyCode: Decimal] = [:]
        // 溢出不再静默回绕（B-22）：饱和到边界并**标记**，让上层能说"数字不可信"。
        func add(_ total: inout Int64, _ value: Int64) {
            let (next, overflow) = total.addingReportingOverflow(value)
            if overflow {
                arithmeticOverflowed = true
                total = value >= 0 ? Int64.max : Int64.min
            } else {
                total = next
            }
        }

        for account in accounts where account.status == .active {
            let replayed = balances[account.id]?.minorUnits
            // 外币账户：按币种分组，不并入净值口径（避免把日元当人民币相加）。
            // 但要在报表里可见——海外消费场景用户需要看到自己的外币账户。
            if account.currency != .cny {
                if replayed == nil { hasMissingBalances = true }
                let balance = replayed ?? account.initialBalanceMinor
                let line = BalanceSheet.Line(
                    accountID: account.id, name: account.name, type: account.type, balanceMinor: balance
                )
                foreignLines[account.currency, default: []].append(line)
                // 折算：有小数位的币种差异（JPY 0 位 → CNY 2 位）由 FXConversion 统一补。
                // **空汇率表 = 功能关闭**：保持旧行为（纯本币净值 + 外币分组展示），
                // 此时任何币种都不算"未折算"，否则旧调用方会被误标成不完整。
                if foreignRates.isEmpty { continue }
                if let rate = foreignRates[account.currency],
                   let converted = FXConversion.effectMinorForSigned(
                       amountMinor: balance, rate: rate,
                       from: account.currency, to: .cny
                   ) {
                    ratesUsed[account.currency] = rate
                    if converted >= 0 {
                        add(&foreignAssets, converted)
                    } else {
                        add(&foreignLiabilities, -converted)
                    }
                } else if !foreignRates.keys.contains(account.currency) {
                    if !unconverted.contains(account.currency) { unconverted.append(account.currency) }
                } else if !ratesUsed.keys.contains(account.currency),
                          !unconverted.contains(account.currency) {
                    // 有汇率但换算失败（溢出）→ 视为未折算，并标记溢出
                    arithmeticOverflowed = true
                    unconverted.append(account.currency)
                }
                continue
            }
            if replayed == nil { hasMissingBalances = true }
            // 保留期初兜底是为了界面不出现"账户消失"，但**必须标记不完整**。
            let balance = replayed ?? account.initialBalanceMinor
            let line = BalanceSheet.Line(
                accountID: account.id, name: account.name, type: account.type, balanceMinor: balance
            )
            if account.type == .creditCard {
                if balance < 0 {
                    liabilities.append(line)
                    add(&totalLiabilities, -balance)
                } else if balance > 0 {
                    // 卡内正余额 = 溢缴款，计入资产
                    assets.append(line)
                    add(&totalAssets, balance)
                }
            } else {
                if balance >= 0 {
                    assets.append(line)
                    add(&totalAssets, balance)
                } else {
                    liabilities.append(line)
                    add(&totalLiabilities, -balance)
                }
                // 负余额已经计入负债（上面分支），这里再加一遍等于**同一笔钱扣两次**：
                // 既算欠款、又把流动性资产拉低。流动性只累计为正的可用余额。
                add(&liquid, max(0, balance))
            }
        }

        let (netWorth, netOverflow) = totalAssets.subtractingReportingOverflow(totalLiabilities)
        if netOverflow { arithmeticOverflowed = true }
        // 含外币折算的净值：外币资产 − 外币负债，再与本币净值相加（饱和，绝不 trap）
        var netWorthIncludingForeign = netWorth
        netWorthIncludingForeign = SafeInt64.adding(netWorthIncludingForeign, foreignAssets)
        netWorthIncludingForeign = SafeInt64.subtracting(netWorthIncludingForeign, foreignLiabilities)
        let liquidityDays: Int? = {
            guard let pace = monthlyAverageExpenseMinor, pace > 0 else { return nil }
            return Int(Double(liquid) / (Double(pace) / 30.0))
        }()
        let debtRatio: Double? = totalAssets > 0 ? Double(totalLiabilities) / Double(totalAssets) * 100 : nil

        var health = assess(
            netWorthMinor: netOverflow ? 0 : netWorth, liquidMinor: liquid,
            liabilitiesMinor: totalLiabilities,
            liquidityDays: liquidityDays, debtRatioPercent: debtRatio, bufferMinor: bufferMinor
        )
        // 把"报表不完整"变成用户看得见的一条理由，而不是藏在内部字段里（B-23/B-22）。
        var reasons = health.reasons
        if hasMissingBalances { reasons.append("部分账户缺重放余额（显示的是期初余额）") }
        if arithmeticOverflowed { reasons.append("金额累计溢出（数据异常），数字不可当作准确值") }
        health = FinancialHealth(level: arithmeticOverflowed ? .unknownLevel : health.level, reasons: reasons)

        return BalanceSheet(
            assets: assets.sorted { $0.balanceMinor > $1.balanceMinor },
            liabilities: liabilities.sorted { $0.balanceMinor > $1.balanceMinor },
            foreignLines: foreignLines,
            totalAssetsMinor: totalAssets,
            totalLiabilitiesMinor: totalLiabilities,
            netWorthMinor: netWorth,
            liquidAssetsMinor: liquid,
            liquidityDays: liquidityDays,
            debtRatioPercent: debtRatio,
            health: health,
            hasMissingBalances: hasMissingBalances,
            arithmeticOverflowed: arithmeticOverflowed,
            foreignConvertedAssetsMinor: foreignAssets,
            foreignConvertedLiabilitiesMinor: foreignLiabilities,
            netWorthIncludingForeignMinor: netWorthIncludingForeign,
            foreignUnconvertedCurrencies: unconverted,
            foreignRatesUsed: ratesUsed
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
            guard containsHalfOpen(t.occurredAt, period),
                  let settled = settledMinor(for: t, base: currency) else { continue }
            switch t.type {
            case .income: income = SafeInt64.adding(income, settled)
            case .expense: expense = SafeInt64.adding(expense, settled)
            case .refund: expense = SafeInt64.subtracting(expense, settled)   // 退款冲减支出（与 CashflowEngine 同口径）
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
