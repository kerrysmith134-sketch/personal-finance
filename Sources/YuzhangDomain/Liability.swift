import Foundation

// C12-B（docs/42，用户拍板方案 B）：**负债是一等实体**，不是"账户余额为负"的副作用。
//
// 为什么需要：
//   · 信用卡有额度/账单日/还款日/最低还款/免息期，这些都不是余额能表达的；
//   · 负债管理的核心问题是"先还哪笔、按什么节奏、利息多少"——需要条款与规划；
//   · 但**账本仍是现金流的唯一真相**：这里只存"条款与解释"，不改历史交易、不造利息凭证，
//     利息/最低还款都是**估算**并如实标注。

public enum LiabilityKind: String, Codable, Sendable, CaseIterable {
    case creditCard
    case consumerLoan
    case mortgage
    case other

    public var displayName: String {
        switch self {
        case .creditCard: return "信用卡"
        case .consumerLoan: return "消费贷"
        case .mortgage: return "房贷"
        case .other: return "其他负债"
        }
    }
}

/// 一笔负债的条款（用户维护的事实；与账本交易分开存）。
public struct LiabilityTerms: Hashable, Codable, Sendable {
    public let accountID: AccountID
    public let kind: LiabilityKind
    /// 信用额度（信用卡/循环额度；贷款可为 nil）。
    public let creditLimitMinor: Int64?
    /// 年化利率（基点：18.24% = 1824）。0 = 免息（如免息分期）。
    public let aprBps: Int
    /// 账单日（1…31；当月无此日时引擎夹取到当月最后一天）。
    public let statementDay: Int?
    /// 还款日（1…31；同上）。
    public let dueDay: Int?
    /// 最低还款比例（基点：10% = 1000）。
    public let minimumPaymentBps: Int?
    /// 最低还款下限（元→分）。
    public let minimumPaymentMinor: Int64?
    /// 贷款原始本金（可选，用于展示已还进度）。
    public let originalPrincipalMinor: Int64?
    /// 贷款月供（可选）。
    public let monthlyInstallmentMinor: Int64?
    /// 年费（信用卡常见；按月摊入"持有成本"估算）。
    public let annualFeeMinor: Int64?
    /// 一次性手续费/开办费（贷款常见；展示用，不摊入月成本）。
    public let originationFeeMinor: Int64?
    public let createdAt: Date

    public init(
        accountID: AccountID, kind: LiabilityKind,
        creditLimitMinor: Int64? = nil, aprBps: Int = 0,
        statementDay: Int? = nil, dueDay: Int? = nil,
        minimumPaymentBps: Int? = nil, minimumPaymentMinor: Int64? = nil,
        originalPrincipalMinor: Int64? = nil, monthlyInstallmentMinor: Int64? = nil,
        annualFeeMinor: Int64? = nil, originationFeeMinor: Int64? = nil,
        createdAt: Date
    ) {
        self.accountID = accountID
        self.kind = kind
        self.creditLimitMinor = creditLimitMinor
        self.aprBps = max(0, aprBps)
        // 1…31 全放行：月末账单日（29/30/31）是用户的**事实**，不得录入时篡改。
        // "当月无此日则夹取到月末"在引擎计算时处理（LiabilityEngine 的夹取构造），
        // 不在这里提前砍掉——否则 31 日的卡被静默存成 28，账单周期每月偏 2-3 天。
        self.statementDay = statementDay.map { min(31, max(1, $0)) }
        self.dueDay = dueDay.map { min(31, max(1, $0)) }
        self.minimumPaymentBps = minimumPaymentBps.map { min(10_000, max(0, $0)) }
        self.minimumPaymentMinor = minimumPaymentMinor
        self.originalPrincipalMinor = originalPrincipalMinor
        self.monthlyInstallmentMinor = monthlyInstallmentMinor
        self.annualFeeMinor = annualFeeMinor
        self.originationFeeMinor = originationFeeMinor
        self.createdAt = createdAt
    }
}

/// 单笔负债的当期快照（全部从条款 + 账本余额确定性推出）。
public struct LiabilitySnapshot: Hashable, Sendable {
    public let accountID: AccountID
    public let kind: LiabilityKind
    /// 账户币种（负债条款金额都以该币种计）。
    public let currency: CurrencyCode
    /// 未还本金（分；余额为负时取绝对值，正余额视为 0）。
    public let outstandingMinor: Int64
    public let creditLimitMinor: Int64?
    /// 可用额度（额度 − 未还；无额度时为 nil）。
    public let availableCreditMinor: Int64?
    /// 额度使用率（0…1；无额度或额度为 0 时 nil）。
    public let utilization: Double?
    /// 当前账单周期（statementDay 推出的自然月区间）。
    public let statementPeriod: DateInterval?
    /// 还款日（下一次）。
    public let paymentDueDate: Date?
    /// 最低还款（估算；0 表示未配置）。
    public let minimumPaymentDueMinor: Int64
    /// 本月利息估算（未还 × 年利率 / 12；0 表示免息）。
    public let estimatedMonthlyInterestMinor: Int64
    /// 月费估算（年费 / 12；0 表示无年费）。
    public let estimatedMonthlyFeeMinor: Int64

    public init(
        accountID: AccountID, kind: LiabilityKind, outstandingMinor: Int64,
        creditLimitMinor: Int64?, availableCreditMinor: Int64?, utilization: Double?,
        statementPeriod: DateInterval?, paymentDueDate: Date?,
        minimumPaymentDueMinor: Int64, estimatedMonthlyInterestMinor: Int64,
        estimatedMonthlyFeeMinor: Int64 = 0, currency: CurrencyCode = .cny
    ) {
        self.accountID = accountID
        self.kind = kind
        self.currency = currency
        self.outstandingMinor = outstandingMinor
        self.creditLimitMinor = creditLimitMinor
        self.availableCreditMinor = availableCreditMinor
        self.utilization = utilization
        self.statementPeriod = statementPeriod
        self.paymentDueDate = paymentDueDate
        self.minimumPaymentDueMinor = minimumPaymentDueMinor
        self.estimatedMonthlyInterestMinor = estimatedMonthlyInterestMinor
        self.estimatedMonthlyFeeMinor = estimatedMonthlyFeeMinor
    }
}

public struct LiabilityPortfolioSnapshot: Hashable, Sendable {
    public let liabilities: [LiabilitySnapshot]
    /// 只统计参考币种（CNY）的负债；外币单独列出、不并入合计（避免混币相加）。
    public let totalOutstandingMinor: Int64
    public let totalCreditLimitMinor: Int64?
    public let weightedAPRBps: Int?
    public let totalMinimumPaymentMinor: Int64
    public let totalEstimatedMonthlyInterestMinor: Int64
    /// 合计月费估算（年费摊月）。
    public let totalEstimatedMonthlyFeeMinor: Int64
    /// 未并入合计的外币负债（币种 → 未还合计）。
    public let foreignOutstanding: [CurrencyCode: Int64]
    public let nextDueDate: Date?
    public let headline: String

    public init(
        liabilities: [LiabilitySnapshot], totalOutstandingMinor: Int64,
        totalCreditLimitMinor: Int64?, weightedAPRBps: Int?, totalMinimumPaymentMinor: Int64,
        totalEstimatedMonthlyInterestMinor: Int64, totalEstimatedMonthlyFeeMinor: Int64 = 0,
        foreignOutstanding: [CurrencyCode: Int64] = [:],
        nextDueDate: Date?, headline: String
    ) {
        self.liabilities = liabilities
        self.totalOutstandingMinor = totalOutstandingMinor
        self.totalCreditLimitMinor = totalCreditLimitMinor
        self.weightedAPRBps = weightedAPRBps
        self.totalMinimumPaymentMinor = totalMinimumPaymentMinor
        self.totalEstimatedMonthlyInterestMinor = totalEstimatedMonthlyInterestMinor
        self.totalEstimatedMonthlyFeeMinor = totalEstimatedMonthlyFeeMinor
        self.foreignOutstanding = foreignOutstanding
        self.nextDueDate = nextDueDate
        self.headline = headline
    }
}

/// 负债条款的存储端口（Data 实现）。
public protocol LiabilityTermsStoring: Sendable {
    func saveLiabilityTerms(_ terms: LiabilityTerms) async throws
    func fetchLiabilityTerms() async throws -> [LiabilityTerms]
    func fetchLiabilityTerms(accountID: AccountID) async throws -> LiabilityTerms?
    func deleteLiabilityTerms(accountID: AccountID) async throws
}


/// 一期已归档的账单（账单周期视图的留档版本；只存派生摘要，不存交易）。
public struct LiabilityStatement: Hashable, Sendable {
    public let accountID: AccountID
    public let periodStart: Date
    public let periodEnd: Date
    public let spendMinor: Int64
    public let refundsMinor: Int64
    public let paymentsMinor: Int64
    public let netIncreaseMinor: Int64
    public let createdAt: Date

    public init(
        accountID: AccountID, periodStart: Date, periodEnd: Date,
        spendMinor: Int64, refundsMinor: Int64, paymentsMinor: Int64,
        netIncreaseMinor: Int64, createdAt: Date
    ) {
        self.accountID = accountID
        self.periodStart = periodStart
        self.periodEnd = periodEnd
        self.spendMinor = spendMinor
        self.refundsMinor = refundsMinor
        self.paymentsMinor = paymentsMinor
        self.netIncreaseMinor = netIncreaseMinor
        self.createdAt = createdAt
    }
}

public protocol LiabilityStatementStoring: Sendable {
    /// 幂等：同账户同周期只保留一行（重算覆盖）。
    func saveLiabilityStatement(_ statement: LiabilityStatement) async throws
    func fetchLiabilityStatements(accountID: AccountID, limit: Int) async throws -> [LiabilityStatement]
}


/// 已归档账单的还款判断（启发式，明确标注"可能"）。
public enum StatementRepaymentAssessment: String, Sendable {
    /// 本期还款 ≥ 本期净增 → 大概率已还。
    case likelyPaid
    /// 有还款但不足净增。
    case partial
    /// 本期没有还款记录。
    case noPayment

    public var displayName: String {
        switch self {
        case .likelyPaid: return "大概率已还"
        case .partial: return "部分已还"
        case .noPayment: return "无还款记录"
        }
    }

    public static func assess(_ statement: LiabilityStatement) -> StatementRepaymentAssessment {
        if statement.netIncreaseMinor <= 0 { return .likelyPaid }
        if statement.paymentsMinor <= 0 { return .noPayment }
        return statement.paymentsMinor >= statement.netIncreaseMinor ? .likelyPaid : .partial
    }
}
