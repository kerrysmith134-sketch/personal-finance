import Foundation
import YuzhangDomain
import YuzhangShared

// C1（PRD v3 S4）：**账单议价话术包**——只做"准备"，不假装修理成功。
//
// 纪律：
// - 不代打电话、不承诺结果（"能省多少"是用户与客服谈的结果，不是我们能保证的）；
// - 话术全部确定性生成（同输入同输出），可测试、可追溯；
// - 不出现投资/法律建议。

public struct BillNegotiationPlan: Hashable, Sendable {
    public let merchantName: String
    public let amountMinor: Int64
    public let currency: CurrencyCode
    /// 联系前的准备（查账单、对比报价、想好底线）。
    public let preparations: [String]
    /// 打通客服后可直接照着说的句子（每句独立，不依赖上下文）。
    public let scriptLines: [String]
    /// 对方常见说法与应对。
    public let objections: [(remark: String, response: String)]
    /// 结果不如预期时的退路。
    public let fallbacks: [String]
    public let disclaimer: String

    public static func == (lhs: BillNegotiationPlan, rhs: BillNegotiationPlan) -> Bool {
        lhs.merchantName == rhs.merchantName
            && lhs.amountMinor == rhs.amountMinor
            && lhs.currency == rhs.currency
            && lhs.preparations == rhs.preparations
            && lhs.scriptLines == rhs.scriptLines
            && lhs.objections.map(\.remark) == rhs.objections.map(\.remark)
            && lhs.objections.map(\.response) == rhs.objections.map(\.response)
            && lhs.fallbacks == rhs.fallbacks
            && lhs.disclaimer == rhs.disclaimer
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(merchantName)
        hasher.combine(amountMinor)
        hasher.combine(currency)
    }
}

public enum BillNegotiationPlanner {
    public static let disclaimer =
        "这是沟通准备，不保证对方降价；最终以对方政策与你自己的账本记录为准。"

    /// 为一项固定支出生成议价准备包（纯函数）。
    public static func plan(
        merchantName: String, amountMinor: Int64, currency: CurrencyCode,
        monthlyEquivalentMinor: Int64? = nil
    ) -> BillNegotiationPlan {
        let amountText = currency == .cny
            ? MoneyText.format(minor: amountMinor)
            : "该币种金额"
        let monthlyText = currency == .cny
            ? "（折合每月约 \(MoneyText.format(minor: monthlyEquivalentMinor ?? amountMinor))）"
            : ""

        return BillNegotiationPlan(
            merchantName: merchantName,
            amountMinor: amountMinor,
            currency: currency,
            preparations: [
                "翻出最近 3 个月的账单/扣款记录，确认金额与扣费日。",
                "查一下同类服务的当前公开报价，写下你愿意接受的心理价位。",
                "想好底线：如果一分不减，是换一家，还是先降级/暂停。",
            ],
            scriptLines: [
                "你好，我想咨询一下「\(merchantName)」的当前套餐与优惠。",
                "我目前每月付 \(amountText)\(monthlyText)，在别的渠道看到更低的报价，想确认有没有更划算的方案。",
                "如果长期使用的话，能不能给一个年度折扣或老用户优惠？",
                "如果暂时没有优惠，能不能先帮我降一档、或者改成按年付？",
                "麻烦把你们给的方案和生效时间用短信/邮件发我一份，我好核对。",
            ],
            objections: [
                ("我们目前没有优惠活动。",
                 "理解。那能不能看一下我账户是否符合老用户/长期客户折扣？或者有没有更低一档的套餐？"),
                ("这是系统定价，改不了。",
                 "没关系，那请帮我确认一下降级或暂停的具体操作和生效日期。"),
                ("取消要收违约金/手续费。",
                 "请告诉我具体金额和计算依据；如果是这样，我先保留，但请把当前套餐的详细条款发我。"),
            ],
            fallbacks: [
                "谈不下来就先降级或暂停，把每月固定支出压下来。",
                "如果对方坚持，记录下这次沟通的结论（日期、方案），下个周期再试。",
            ],
            disclaimer: disclaimer
        )
    }
}

// MARK: - 换汇成本归因

/// 跨境/换汇有关的成本归因（C1）。
///
/// 能归因的部分：**银行实际入账 vs 参考汇率折算**的差额
/// （`correctedEffectAmountMinor - effectAmountMinor`，用户校正过银行实际入账时才有）。
/// 不能归因的部分如实标注：只有参考汇率、没有银行实际金额 → 不给成本数字，不给假精确。
public struct FXCostAttribution: Hashable, Sendable {
    public struct CurrencyLine: Hashable, Sendable {
        public let currency: CurrencyCode
        public let transactionCount: Int
        public let costMinor: Int64
    }

    public let lines: [CurrencyLine]
    public let totalCostMinor: Int64
    /// 有换汇但没银行实际金额、无法归因的笔数。
    public let unattributableCount: Int
    public let headline: String
    public let disclaimer: String

    public static let disclaimer =
        "换汇成本按你校正过的银行实际入账金额与参考汇率折算的差额估算；未校正的笔无法归因。"
}

public enum FXCostAttributionEngine {
    /// 只看"金额币种 ≠ 入账币种"的交易；成本 = 银行实际入账 − 参考汇率折算（正数才算成本）。
    public static func assess(
        transactions: [Transaction], referenceCurrency: CurrencyCode
    ) -> FXCostAttribution {
        var byCurrency: [CurrencyCode: (count: Int, cost: Int64)] = [:]
        var unattributable = 0
        for transaction in transactions where transaction.countsTowardTotals {
            let amount = transaction.amount
            guard amount.currency != referenceCurrency else { continue }
            let effectMinor = transaction.correctedEffectAmountMinor ?? transaction.effectAmountMinor
            let referenceEffect = transaction.effectAmountMinor
            guard let effectMinor, let referenceEffect else {
                // 没有入账折算值（旧数据）：如实计入"无法归因"
                unattributable += 1
                continue
            }
            guard transaction.correctedEffectAmountMinor != nil else {
                unattributable += 1
                continue
            }
            let cost = SafeInt64.subtracting(effectMinor, referenceEffect)
            guard cost > 0 else {
                byCurrency[amount.currency, default: (0, 0)].count += 1
                continue
            }
            var entry = byCurrency[amount.currency] ?? (0, 0)
            entry.count += 1
            entry.cost = SafeInt64.adding(entry.cost, cost)
            byCurrency[amount.currency] = entry
        }
        let lines = byCurrency
            .map { FXCostAttribution.CurrencyLine(currency: $0.key, transactionCount: $0.value.count, costMinor: $0.value.cost) }
            .sorted { $0.currency.rawValue < $1.currency.rawValue }
        let total = lines.reduce(Int64(0)) { SafeInt64.adding($0, $1.costMinor) }
        let headline: String
        if lines.isEmpty, unattributable == 0 {
            headline = "这个月没有换汇/跨境相关支出。"
        } else if total > 0 {
            headline = "换汇成本约 \(MoneyText.format(minor: total))（按你校正过的银行入账估算）。"
        } else if unattributable > 0 {
            headline = "有 \(unattributable) 笔换汇支出，但没有校正银行入账金额，暂无法归因成本。"
        } else {
            headline = "换汇支出都在参考汇率附近，没有可见成本。"
        }
        return FXCostAttribution(
            lines: lines, totalCostMinor: total,
            unattributableCount: unattributable, headline: headline,
            disclaimer: FXCostAttribution.disclaimer
        )
    }
}

// MARK: - 订阅取消的操作指引

public enum SubscriptionCancelGuidance {
    /// 我们**不能**替用户取消外部订阅（无授权/无协议），但可以把"怎么取消"说清楚。
    public static let steps: [String] = [
        "如果是通过 App Store 订阅：设置 → 你的名字 → 订阅 → 选择该服务 → 取消。",
        "如果是服务商自己扣款：打开该服务的 App 或官网账户页 → 订阅/账单 → 取消。",
        "取消后留意下一期扣款日；账本里不再出现该扣款，才算真的成功。",
    ]

    public static func summary(merchantName: String) -> String {
        "取消「\(merchantName)」：\(steps[0])"
    }
}
