import Foundation

// 重复记账（订阅、房贷、房租、话费这类"每月都要发生一次"的支出）。
//
// 定位（与架构不变量一致）：
//   RecurringPlan 是**用户声明的计划**，不是账本事实。计划只描述"什么时候该记一笔什么"，
//   它本身不进 Ledger，也不影响任何余额/统计。
//   到期时生成的是**待确认草稿**（Draft ≠ Transaction），用户确认后才写入账本。
//   这样既不违背"Ledger 唯一事实源"，也让"自动重复"永远不会悄悄写脏账本。
//
// 与 RecurringEngine 的区别：那个是从既有交易里**推断**周期（≥3 次、金额稳定）；
// 这个是用户**主动声明**的（一次即可建立），两者互补。

public struct RecurringPlanID: Hashable, Codable, Sendable {
    public let rawValue: String
    public init(rawValue: String = UUID().uuidString) { self.rawValue = rawValue }
}

/// 重复节奏。
public enum RecurrenceCadence: Codable, Hashable, Sendable {
    case daily(every: Int)
    case weekly(weekday: Int?)          // 1=周日 … 7=周六；nil = 从起始日推算
    case monthly(day: Int)              // 1…31；当月不足该日时取当月最后一天
    case quarterly(day: Int)            // 每季度，同样是"某月某日不够就取月末"
    case yearly(month: Int, day: Int)

    /// 给用户看的一句话（也用于草稿上的说明）。
    public var summary: String {
        switch self {
        case .daily(let every): return every == 1 ? "每天" : "每 \(every) 天"
        case .weekly(let weekday):
            guard let weekday else { return "每周" }
            let names = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
            return "每\(names[max(1, min(7, weekday))])"
        case .monthly(let day): return "每月 \(day) 号"
        case .quarterly(let day): return "每季度（\(day) 号）"
        case .yearly(let month, let day): return "每年 \(month) 月 \(day) 日"
        }
    }

    public var isSubscriptionLike: Bool {
        switch self {
        case .monthly, .quarterly, .yearly: return true
        case .daily, .weekly: return false
        }
    }
}

public struct RecurringPlan: Identifiable, Hashable, Sendable {
    public let id: RecurringPlanID
    /// 展示名（"房贷还款"）。作为生成草稿的商户名。
    public var name: String
    public var amountMinor: Int64
    public var currency: CurrencyCode
    public var categoryID: CategoryID?
    public var accountID: AccountID?
    public var cadence: RecurrenceCadence
    /// 下一次应记日期（当天零点）。
    public var nextDueAt: Date
    public var isPaused: Bool
    public var note: String?
    public var createdAt: Date
    /// 累计已生成期数（纯展示，审计用）。
    public var generatedCount: Int
    /// **这个计划是给谁的**（身份标签）。生成的新一期会继承它。
    ///
    /// 为什么必须存在计划上：重复计划恰恰是**最该带归属**的那类支出
    /// （每月学费、每月生活费——高度固定，标一次就够）。
    /// 而生成路径不走 `draft()`（金额/分类/账户都来自计划），
    /// 没有这个字段就没有地方记住"这笔是给谁的"，
    /// 于是**第二期开始静默丢掉标签**——而这笔最可预测，用户根本不会去检查。
    public var beneficiaryTagID: BeneficiaryTagID?

    public init(
        id: RecurringPlanID = RecurringPlanID(),
        name: String,
        amountMinor: Int64,
        currency: CurrencyCode,
        categoryID: CategoryID? = nil,
        accountID: AccountID? = nil,
        cadence: RecurrenceCadence,
        nextDueAt: Date,
        isPaused: Bool = false,
        note: String? = nil,
        createdAt: Date,
        generatedCount: Int = 0,
        beneficiaryTagID: BeneficiaryTagID? = nil
    ) {
        self.id = id
        self.name = name
        self.amountMinor = amountMinor
        self.currency = currency
        self.categoryID = categoryID
        self.accountID = accountID
        self.cadence = cadence
        self.nextDueAt = nextDueAt
        self.isPaused = isPaused
        self.note = note
        self.createdAt = createdAt
        self.generatedCount = generatedCount
        self.beneficiaryTagID = beneficiaryTagID
    }

    /// 这个计划是否已经结束（年付计划跨过下一个周年也不算结束——用户可随时停）。
    public var isActive: Bool { !isPaused }
}

/// 到期清单里的一条：要生成哪一期的草稿。
public struct RecurringOccurrence: Hashable, Sendable {
    public let planID: RecurringPlanID
    public let name: String
    public let amountMinor: Int64
    public let currency: CurrencyCode
    public let categoryID: CategoryID?
    public let accountID: AccountID?
    /// 这一期的账期日（生成的交易日期）。
    public let dueDate: Date
    /// 幂等键：同一计划同一期只生成一次（形如 planID@2026-08-15）。
    ///
    /// 由引擎按**同一个日历**算出并传入，而不是在这里用 DateFormatter 自己格式化——
    /// 本地零点用 UTC 格式化会因时区差一天，导致"同一期被判定成两期"而重复记账。
    public let periodKey: String
    /// 记下这一期之后，计划的下次日期该是多少。
    ///
    /// 为什么要逐期带着：补记多期时若只在最后统一推进一次，
    /// 中间的期次就**不会**被写进 `recurring_occurrences`——审计链缺期，
    /// 而且"按 period_key 幂等"这道防线对那些期次就失效了。
    public let nextDueAfter: Date

    public init(planID: RecurringPlanID, name: String, amountMinor: Int64, currency: CurrencyCode,
                categoryID: CategoryID?, accountID: AccountID?, dueDate: Date, periodKey: String,
                nextDueAfter: Date) {
        self.planID = planID
        self.name = name
        self.amountMinor = amountMinor
        self.currency = currency
        self.categoryID = categoryID
        self.accountID = accountID
        self.dueDate = dueDate
        self.periodKey = periodKey
        self.nextDueAfter = nextDueAfter
    }
}
