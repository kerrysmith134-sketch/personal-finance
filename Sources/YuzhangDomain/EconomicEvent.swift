import Foundation

// L1 Economic World（docs/01 §2）：这笔钱在经济上到底发生了什么。
// Transaction → EconomicEvent → EconomicEffects → Account Effects。
// 例：信用卡消费 $100 = Expense + Liability +100，而不是 Cash -100。

public enum EconomicEventType: String, Codable, Sendable, CaseIterable {
    case expense
    case income
    case transfer
    case refund
    case adjustment
}

public enum EffectDirection: String, Codable, Sendable, CaseIterable {
    case increase
    case decrease
}

public struct EconomicEffect: Hashable, Codable, Sendable {
    public let id: EconomicEffectID
    public let accountID: AccountID
    public let direction: EffectDirection
    public let amount: Money

    public init(
        id: EconomicEffectID = EconomicEffectID(),
        accountID: AccountID,
        direction: EffectDirection,
        amount: Money
    ) {
        self.id = id
        self.accountID = accountID
        self.direction = direction
        self.amount = amount
    }
}

public struct EconomicEvent: Hashable, Codable, Sendable {
    public let id: EconomicEventID
    public let transactionID: TransactionID
    public let type: EconomicEventType
    public let effects: [EconomicEffect]
    public let occurredAt: Date
    /// 作废标记：记录被删除或冲销后，其经济事件不再参与派生状态计算。
    /// **事件行仍然保留**（审计痕迹不可抹除）——派生状态排除它，历史不重写。
    public let isVoided: Bool

    public init(
        id: EconomicEventID = EconomicEventID(),
        transactionID: TransactionID,
        type: EconomicEventType,
        effects: [EconomicEffect],
        occurredAt: Date,
        isVoided: Bool = false
    ) {
        self.id = id
        self.transactionID = transactionID
        self.type = type
        self.effects = effects
        self.occurredAt = occurredAt
        self.isVoided = isVoided
    }
}

// 三层记账边界（docs/02 §3）：Raw Input → Extraction → Draft → Transaction。
// Extraction/Draft 属于 inference，只有 Transaction 属于 Truth。

public struct FieldConfidence: Hashable, Codable, Sendable {
    /// 0...1，只用于推断元数据，绝不参与权限判断（INV-07：Confidence ≠ Permission）。
    public let value: Double

    public init(_ value: Double) { self.value = max(0, min(1, value)) }
}

public struct MoneyCandidate: Hashable, Codable, Sendable {
    public let minorUnits: Int64
    public let currency: CurrencyCode?
    public let confidence: FieldConfidence

    public init(minorUnits: Int64, currency: CurrencyCode?, confidence: FieldConfidence) {
        self.minorUnits = minorUnits
        self.currency = currency
        self.confidence = confidence
    }
}

/// AI/LLM 的语义抽取输出。日期只保留 dateExpression 原始语义（「昨天晚上」），
/// 由确定性 DateResolver 解析 —— 时间必须可 Replay（INV-17）。
public struct TransactionExtraction: Hashable, Codable, Sendable {
    public var amount: MoneyCandidate?
    public var dateExpression: String?
    public var merchant: String?
    public var category: String?
    public var accountHint: String?
    /// 转账对方线索（「给妈妈转了」→ 妈妈），由管线解析为占位对方账户。
    public var destinationHint: String?
    public var type: TransactionType?
    public var note: String?
    public var confidence: FieldConfidence

    /// **为什么要这么分类**（来自 AI 语义判断，一句话、**不含金额**）。
    ///
    /// 存在的理由：分类由模型判定后，「为什么是教育而不是购物」必须答得出来。
    /// 用户会质疑分类，一句依据比一个分类名有用得多，也让 AI 的判断可被审阅。
    public var categoryReason: String?
    /// 该分类是**新建议的**（原清单里没有）→ 界面用不同措辞标注，
    /// 确认后成为正式分类（即"没有的分类，模型自动建"）。
    public var categoryIsNew: Bool

    public init(
        amount: MoneyCandidate? = nil,
        dateExpression: String? = nil,
        merchant: String? = nil,
        category: String? = nil,
        accountHint: String? = nil,
        destinationHint: String? = nil,
        type: TransactionType? = nil,
        note: String? = nil,
        confidence: FieldConfidence = FieldConfidence(0),
        categoryReason: String? = nil,
        categoryIsNew: Bool = false
    ) {
        self.amount = amount
        self.dateExpression = dateExpression
        self.merchant = merchant
        self.category = category
        self.accountHint = accountHint
        self.destinationHint = destinationHint
        self.type = type
        self.note = note
        self.confidence = confidence
        self.categoryReason = categoryReason
        self.categoryIsNew = categoryIsNew
    }
}

/// Resolver 解析完成、等待确认的中间态。Draft ≠ Transaction。
public struct TransactionDraft: Hashable, Codable, Sendable {
    public let extraction: TransactionExtraction
    public var resolvedAmount: Money?
    public var resolvedDate: Date?
    public var resolvedAccountID: AccountID?
    public var resolvedDestinationAccountID: AccountID?
    public var resolvedCategoryID: CategoryID?
    public var resolvedMerchantID: MerchantID?
    public var type: TransactionType
    /// 引擎的说明（例如"按你的自主授权设置，这次没替你自动分类"）。
    /// 存在的理由：自主授权把某项调低之后，行为会变，**必须能解释为什么**——
    /// 否则用户看到"这次没自动填"只会以为坏了。
    public var notes: [String]
    /// 分类若是**用户学到的词**判出来的，记下是哪个词。
    ///
    /// 存在理由：用户推翻这个分类时，要能回答"**是哪条学习错了**"，
    /// 才能把它收窄。只记"分类被改了"答不出这个问题。
    public var matchedLearnedKeyword: String?
    /// **待创建**的商户名（B-03）：草稿阶段不写库，确认时才建。
    ///
    /// 修前 `draft()` 直接 `upsertMerchant`：用户只是打了一句话、最后没确认，
    /// 商户表里就多了一行再也不会用到的"商户"。同样的道理适用于新分类。
    public var pendingMerchantName: String?
    /// **待创建**的分类名（见上）。
    public var pendingCategoryName: String?
    /// **待创建**的转账对方账户名（B-03 剩余）：草稿阶段不建占位账户，
    /// 只记名字与类型；确认时才真正创建（丢弃草稿 → 账户表零残留）。
    /// 确认卡仍可显示这个名字（UI 从 `pendingDestinationAccountName` 读）。
    public var pendingDestinationAccountName: String?

    /// 草稿上先带好的归属（重复计划生成时从计划继承；用户也可在确认卡上改）。
    ///
    /// 与 `TransactionExtraction` 里那条"从话里认出来"的路径**不冲突**：
    /// 话里认出来的填这里，计划继承的也填这里，最终由 `confirm` 落到交易上。
    public var beneficiaryTagID: BeneficiaryTagID?

    /// **待确认的 AI 新分类建议**（U2）：AI/云端给出的分类与该商户历史记法不同，
    /// 或该商户首次出现无历史可循时，挂在这里，由确认卡上的人点头才采纳。
    /// nil = 没有待确认的新建议。
    /// **仅用于确认卡展示与采纳，不参与账本真值、不参与余额/事件重放（INV-07）**。
    public var pendingAIRecommendation: CategoryID?
    /// **展示给用户的分类预测**（确认卡上写的那个名字）。
    ///
    /// 为什么单独存而不复用 `extraction.category`：extraction 是刻意 let 的
    /// "AI 原始抽取"（审计不变量，updatePendingDraft 注释）；但 auto-adopt /
    /// 建议采纳会把**展示值**换成 AI 分类——学习事件的 before 必须取展示值，
    /// 否则"AI 改判后用户同意"被记成一次纠正（修改率虚高 + 归咎对象错成规则值）。
    /// nil = 从未切换过（等于 extraction.category）。
    public var presentedCategoryName: String?

    public init(
        extraction: TransactionExtraction = TransactionExtraction(),
        resolvedAmount: Money? = nil,
        resolvedDate: Date? = nil,
        resolvedAccountID: AccountID? = nil,
        resolvedDestinationAccountID: AccountID? = nil,
        resolvedCategoryID: CategoryID? = nil,
        resolvedMerchantID: MerchantID? = nil,
        type: TransactionType = .expense,
        notes: [String] = [],
        matchedLearnedKeyword: String? = nil,
        beneficiaryTagID: BeneficiaryTagID? = nil,
        pendingMerchantName: String? = nil,
        pendingCategoryName: String? = nil,
        pendingDestinationAccountName: String? = nil,
        pendingAIRecommendation: CategoryID? = nil,
        presentedCategoryName: String? = nil
    ) {
        self.extraction = extraction
        self.resolvedAmount = resolvedAmount
        self.resolvedDate = resolvedDate
        self.resolvedAccountID = resolvedAccountID
        self.resolvedDestinationAccountID = resolvedDestinationAccountID
        self.resolvedCategoryID = resolvedCategoryID
        self.resolvedMerchantID = resolvedMerchantID
        self.type = type
        self.notes = notes
        self.matchedLearnedKeyword = matchedLearnedKeyword
        self.beneficiaryTagID = beneficiaryTagID
        self.pendingMerchantName = pendingMerchantName
        self.pendingCategoryName = pendingCategoryName
        self.pendingDestinationAccountName = pendingDestinationAccountName
        self.pendingAIRecommendation = pendingAIRecommendation
        self.presentedCategoryName = presentedCategoryName
    }
}
