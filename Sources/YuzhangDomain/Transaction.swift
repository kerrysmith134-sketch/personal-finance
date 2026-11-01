import Foundation

// TransactionType：金额恒正，经济方向由类型决定（docs/02 §2、§4）。
public enum TransactionType: String, Codable, Sendable, CaseIterable {
    case income
    case expense
    case transfer
    case refund
    /// **余额校准**（对账）：用户说"支付宝实际余额是 X"，系统算的是 Y——差额用这笔记录。
    /// 它改**余额**，但**不算消费也不算收入**（统计引擎全部排除），否则校准一次、
    /// 本月支出就虚增一次。方向（increase/decrease）由 `LedgerRecordCommand.adjustmentDirection` 承载——
    /// 金额恒正的领域规则不变（INV：金额恒正）。
    case adjustment
}

public enum TransactionSource: String, Codable, Sendable, CaseIterable {
    case voice
    case text
    case manual
    case siri
    /// 小票识别记的账。与 text 区分开，详情页才能说清"这笔是怎么来的"。
    case receipt
    /// 按重复计划自动生成的一期。用户看到"这笔是系统生成的"才能正确归因。
    case recurring
    case importing = "import"
}

// 双状态机（docs/02 §4）：财务状态 × 工作流状态相互独立，"Confirmed + Reversed" 合法。
public enum FinancialStatus: String, Codable, Sendable, CaseIterable {
    case active
    case deleted
    case reversed
}

public enum WorkflowStatus: String, Codable, Sendable, CaseIterable {
    case draft
    case pendingConfirmation
    case confirmed
    case rejected
}

// Transaction = Financial Truth 的唯一入口形态。
// 注意：不存 AI confidence —— confidence 属于 inference（ai_runs/memory），不属于 fact（docs/02 §4）。
public struct Transaction: Hashable, Codable, Sendable {
    public let id: TransactionID
    public var accountID: AccountID
    // 转账目标账户（type == .transfer 时必填，双边金额相等）。
    public var destinationAccountID: AccountID?
    public var type: TransactionType
    public var amount: Money
    public var occurredAt: Date
    public var merchantID: MerchantID?
    public var categoryID: CategoryID?
    public var note: String?
    /// 这笔账的**原始输入**（用户说的那句话 / 小票的识别文本 / 导入行的原文）。
    ///
    /// 为什么要存：不存就无法追溯——用户看到金额不对时，需要知道"我当时说的是什么"
    /// 才能判断是识别错了还是自己说错了，也才谈得上手动修正。
    public var rawInput: String?
    /// 小票图片在沙盒里的相对路径（仅 image 来源有）。存路径不存二进制，
    /// 避免把几 MB 的图片塞进账本数据库。
    public var receiptPath: String?
    public var source: TransactionSource
    public var financialStatus: FinancialStatus
    public var workflowStatus: WorkflowStatus

    /// **报销状态**（用户场景：买显示器要报销，先记下来免得忘，报销下来再冲抵）。
    ///
    /// 为什么必须是一等字段而不是写在备注里：备注是自由文本、用户随时会改，
    /// 而"这笔还等着报销"是**结构性事实**——它要支撑"待报销合计"这种数字与提醒。
    /// 写在备注里等于把状态藏在字符串里，迟早漂移。
    ///
    /// 只对 **支出** 有意义（`.expense` / `.refund`）；收入/转账恒为 `.notApplicable`。
    public var reimbursement: ReimbursementStatus

    // MARK: 多币种 fx 快照（U2/U3，迁移 028）

    /// 写入时快照的折算汇率（"1 原币 minor → N 账户币 minor"）。nil = 同币种或旧库无快照。
    public var fxRate: Decimal?
    /// 折算后的账户币效应金额。nil = 同币种或旧库无快照。
    public var effectAmountMinor: Int64?
    /// 效应币种（= 账户币种）。nil = 同币种或旧库无快照。
    public var effectCurrency: CurrencyCode?

    // MARK: 单笔汇率校正（U5，迁移 029）

    /// 银行实际入账 ≠ 中间价折算时，用户校正过的效应金额（含货币转换费）。
    /// nil = 未校正（用 effectAmountMinor）；非 nil = 已校正（统计与余额都用它）。
    public var correctedEffectAmountMinor: Int64?

    /// **为谁花的**（身份标签）。`nil` = 「未归属」，**完全正常**，不是缺失。
    ///
    /// 加性模型：不打标签不影响任何总额；报表把「未归属」作为常驻一行显示。
    /// 详见 `Beneficiary.swift` 的模块注释（为什么不做成"划分"）。
    public var beneficiaryTagID: BeneficiaryTagID?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: TransactionID = TransactionID(),
        accountID: AccountID,
        destinationAccountID: AccountID? = nil,
        type: TransactionType,
        amount: Money,
        occurredAt: Date,
        merchantID: MerchantID? = nil,
        categoryID: CategoryID? = nil,
        note: String? = nil,
        rawInput: String? = nil,
        receiptPath: String? = nil,
        source: TransactionSource,
        financialStatus: FinancialStatus = .active,
        workflowStatus: WorkflowStatus = .confirmed,
        reimbursement: ReimbursementStatus = .notApplicable,
        beneficiaryTagID: BeneficiaryTagID? = nil,
        fxRate: Decimal? = nil,
        effectAmountMinor: Int64? = nil,
        effectCurrency: CurrencyCode? = nil,
        correctedEffectAmountMinor: Int64? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.accountID = accountID
        self.destinationAccountID = destinationAccountID
        self.type = type
        self.amount = amount
        self.occurredAt = occurredAt
        self.merchantID = merchantID
        self.categoryID = categoryID
        self.note = note
        self.rawInput = rawInput
        self.receiptPath = receiptPath
        self.source = source
        self.financialStatus = financialStatus
        self.workflowStatus = workflowStatus
        self.reimbursement = reimbursement
        self.beneficiaryTagID = beneficiaryTagID
        self.fxRate = fxRate
        self.effectAmountMinor = effectAmountMinor
        self.effectCurrency = effectCurrency
        self.correctedEffectAmountMinor = correctedEffectAmountMinor
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// 统计口径的效应金额（分）：已校正优先，未校正用快照值；同币种或旧库 → nil。
    public var settledEffectMinor: Int64? {
        correctedEffectAmountMinor ?? effectAmountMinor
    }
}

extension Transaction {
    /// 这笔账**算不算数**（参与统计 / 画像 / 预算 / 归因 / 结论）的唯一定义。
    ///
    /// 为什么要收敛成一处：这个判定原先在 13 个文件里各写了 25 遍，
    /// 还有两处只写了前半截（漏 `workflowStatus`）。任何一处漏条件，统计就会静默漂移——
    /// 这正是本轮扫荡反复遇到的"同一件事多份实现"。
    ///
    /// 注意：**展示**不要用它。已冲销/已删除的记录仍要在账本页显示并标注状态，
    /// 那是可见性问题，不是"算不算数"问题。
    public var countsTowardTotals: Bool {
        financialStatus == .active && workflowStatus == .confirmed
    }
}


// Account：P0 不做复杂资产负债表（docs/02，Sprint 74 §14）。
public enum AccountType: String, Codable, Sendable, CaseIterable {
    case cash
    case bank
    case eWallet
    case creditCard
}

public enum AccountStatus: String, Codable, Sendable, CaseIterable {
    case active
    case archived
}

public struct Account: Hashable, Codable, Sendable {
    public let id: AccountID
    public var name: String
    public var type: AccountType
    public var currency: CurrencyCode
    /// 期初余额（账户币种 minor units，可负，如信用卡欠款）。
    public var initialBalanceMinor: Int64
    public var isDefault: Bool
    public var status: AccountStatus
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: AccountID = AccountID(),
        name: String,
        type: AccountType,
        currency: CurrencyCode,
        initialBalanceMinor: Int64 = 0,
        isDefault: Bool = false,
        status: AccountStatus = .active,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.currency = currency
        self.initialBalanceMinor = initialBalanceMinor
        self.isDefault = isDefault
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// MARK: - 更正（Delete ≠ Reverse）

/// 用户发现记错时的两种更正方式，语义完全不同（**不可混用**）：
/// - `delete`：这笔记录是误记（这笔钱从未发生）→ 标记删除，账本不再统计
/// - `reverse`：这笔钱确实动过，但记错了（金额/方向/科目/账户）→ 标记冲销，
///   并要求用户重新记一笔正确的；冲销留下关系链，便于回溯"当时错在哪"
///
/// 两者都**不物理删除**记录，也不重写历史：派生状态排除它，审计痕迹保留（INV-05/INV-16）。
public enum CorrectionMode: String, Codable, Sendable, CaseIterable {
    case delete
    case reverse

    public var title: String {
        switch self {
        case .delete: return "删除（误记）"
        case .reverse: return "冲销（记错了）"
        }
    }

    /// 给用户看的区别说明——这是最容易混淆的一步，必须讲清楚。
    public var explanation: String {
        switch self {
        case .delete:
            return "这笔其实没发生（例如重复记了、试手时录的）。删除后不计入任何统计，记录仍留在账本里可回溯。"
        case .reverse:
            return "这笔钱确实动过，但记错了金额/分类/账户。冲销后不计入统计，请再记一笔正确的；账本会保留两者的关联。"
        }
    }
}

/// 交易关系（冲销链、转账关联、报销冲抵）。审计与解释的载体。
public enum TransactionRelationType: String, Codable, Sendable {
    case reversal
    case transferLink
    /// **报销冲抵**：`from` = 收到的报销（refund），`to` = 当初那笔可报销支出。
    /// 存下来的价值是"这笔钱是给哪笔花的"可追溯——用户会问"我那台显示器最后自己掏了多少"。
    case reimbursementLink
}

/// 报销状态（只对支出有意义）。
public enum ReimbursementStatus: String, Codable, Sendable, CaseIterable {
    /// 与报销无关（绝大多数账目，以及所有收入/转账）。
    case notApplicable = "notApplicable"
    /// **可报销、还没报下来**。这笔钱确实花出去了，但预期会回来。
    ///
    /// 刻意**不在记账时就冲减支出**：钱是真的先垫了，能不能报下来还不确定。
    /// 只有等报销真到账，才用一笔 refund 去冲抵（那才是事实）。
    case pending
    /// 已经报销到账（有对应的 refund 交易）。
    case received
    /// 报不下来 / 不报了 / 自认倒霉 —— 退出"待报销"，但**不收尾也不冲减**（它确实是你花的）。
    case writtenOff = "writtenOff"

    /// 还等着报销的（用于"待报销"合计与提醒）。
    public var isOutstanding: Bool { self == .pending }
}

/// 报销语境的判读：**「报销」出现在两种相反的语境里**，必须分开。
///
///   · 「买显示器 2000 **要报销**」→ 是**垫钱**：钱出去了，标 `.pending` 等报销；
///   · 「报销**到账** 2000」       → 是**冲抵**：钱回来了，记 `refund` 去减支出。
///
/// 只靠"含报销两个字"分不出来。放在 Domain：`NL`（Finance）与存储（Data）都要用，
/// 而 Data 不能依赖 Finance。纯函数、零依赖。
public enum ReimbursementContext {
    /// 明确表示**款项已回**的词。
    static let arrivalMarkers = ["到账", "到帐", "下来", "收到", "已报", "报了", "打款", "打过来", "返给我", "给我了"]
    /// 明确表示**未来语气**（还没报，只是打算报）的词。
    static let futureMarkers = ["要报销", "需报销", "待报销", "准备报销", "记得报销",
                                "申请报销", "可以报销", "可报销", "能报销", "要报账"]

    /// 这句话是"报销到账"（钱回来了）吗？
    ///
    /// 判据：有到账词 **且** 没有未来语气词。
    /// 反例保护：像「报销到账」自己同时含"到账"（无未来词）→ 判为到账，正确；
    /// 而「去报销」没有到账词 → 不判为到账，正确。
    public static func isArrival(_ text: String) -> Bool {
        guard arrivalMarkers.contains(where: { text.contains($0) }) else { return false }
        return !futureMarkers.contains { text.contains($0) }
    }

    /// 这句话是"这笔**要**报销"（垫钱，先记下来免得忘）吗？
    ///
    /// 只有带**未来语气**才算。刻意不把光秃秃的「报销」算进来——
    /// 「报销 300」更可能是"报下来 300"，误判成"要报销"会让一笔已到账的钱被标成待报销。
    public static func isReimbursable(_ text: String) -> Bool {
        futureMarkers.contains { text.contains($0) }
    }

    /// 提到"报销"了吗（两种语境都算）。
    public static func mentions(_ text: String) -> Bool {
        mentionMarkers.contains { text.contains($0) }
    }

    /// 这句话是**到账**还是**垫钱**？
    ///
    /// 三种情形，覆盖真实说法：
    ///   1. 有到账词且无未来语气 → **到账**（「报销到账 2000」「报销下来 640」）；
    ///   2. 有未来语气 → **垫钱**（「买显示器 2000 要报销」）；
    ///   3. 光秃秃的「报销 300」（既无到账词也无未来词）→ 按**到账**处理。
    ///
    /// 情形 3 的取舍写清楚：只提报销不提购买语境时，"报下来一笔钱"是绝大多数情况；
    /// 而把它当垫钱会**凭空多出一笔支出**（用户没买东西却记了消费），
    /// 当成到账最多只是冲减一笔不存在的支出（净额可能为 0）——后者危害小得多。
    /// 真要说垫钱，用户几乎一定会带上"买/花/付"这类词（那时走的是支出关键词，不受影响）。
    public static func arrivalOrIntent(_ text: String) -> ReimbursementIntent {
        if isReimbursable(text) { return .intent }
        if isArrival(text) { return .arrival }
        return .arrival   // 情形 3
    }

    public enum ReimbursementIntent: Sendable, Equatable {
        /// 钱回来了 → 记 `refund` 冲减支出。
        case arrival
        /// 这笔要报销 → 支出照记，标 `.pending`。
        case intent
    }

    static let mentionMarkers = ["报销", "报账"]

    /// 从"报销到账"的话里抽出**指的是什么东西**（用于找那笔被冲抵的支出）。
    ///
    /// 用户原话：*"之前**买显示器**的 1498 报销下来了"* —— 关键线索是「显示器」：
    /// 金额可能记不准，但"是什么东西"很少说错。
    ///
    /// 做法刻意朴素：剔除报销/到账/时间/数量这些**噪声词**，剩下的中文片段即候选。
    /// 不做花哨的语义切分——匹配是"命中与否"，朴素反而更可预期、更好排查。
    public static func subjectKeywords(in text: String) -> [String] {
        var cleaned = text
        for noise in noiseWords {
            cleaned = cleaned.replacingOccurrences(of: noise, with: " ")
        }
        // 数字（金额/日期）单独处理，不作为"是什么东西"的线索
        cleaned = cleaned.replacingOccurrences(
            of: "[0-9０-９]+(?:\\.[0-9]+)?", with: " ", options: .regularExpression
        )
        var keywords: [String] = []
        var current = ""
        func flush() {
            if current.count >= 2 { keywords.append(current) }
            current = ""
        }
        for character in cleaned {
            let isHan = character.unicodeScalars.first.map { (0x4E00...0x9FFF).contains($0.value) } ?? false
            if isHan { current.append(character) } else { flush() }
        }
        flush()
        return keywords
    }

    /// 噪声词：它们在"报销"句子里几乎不携带"是哪笔"的信息。
    static let noiseWords = [
        "报销", "报账", "到账", "到帐", "下来", "收到", "已报", "报了", "打款", "打过来",
        "之前", "上次", "以前", "刚才", "那个", "这个", "那笔", "这笔", "已经", "现在",
        "今天", "昨天", "前天", "给我", "块钱", "元钱", "元", "块", "的", "了", "是",
    ]
}

public struct TransactionRelation: Hashable, Codable, Sendable {
    public let id: UUID
    public let fromTransactionID: TransactionID
    public let toTransactionID: TransactionID
    public let type: TransactionRelationType
    public let reason: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        fromTransactionID: TransactionID,
        toTransactionID: TransactionID,
        type: TransactionRelationType,
        reason: String? = nil,
        createdAt: Date
    ) {
        self.id = id
        self.fromTransactionID = fromTransactionID
        self.toTransactionID = toTransactionID
        self.type = type
        self.reason = reason
        self.createdAt = createdAt
    }
}


/// 编辑一笔已录入交易的"新值"。
/// 语义（保持账本不变量）：编辑 = **冲销原记录 + 按新值重记一笔**（原子执行、带关联），
/// 而不是原地改写历史——历史可追溯，用户拿到的是正常的"编辑"体验。
public struct TransactionAmendment: Sendable, Hashable {
    public var type: TransactionType
    public var amountMinor: Int64
    public var currency: CurrencyCode
    public var accountID: AccountID
    public var destinationAccountID: AccountID?
    public var categoryID: CategoryID?
    public var merchantID: MerchantID?
    public var occurredAt: Date
    public var note: String?

    public init(
        type: TransactionType, amountMinor: Int64, currency: CurrencyCode,
        accountID: AccountID, destinationAccountID: AccountID? = nil,
        categoryID: CategoryID? = nil, merchantID: MerchantID? = nil,
        occurredAt: Date, note: String? = nil
    ) {
        self.type = type
        self.amountMinor = amountMinor
        self.currency = currency
        self.accountID = accountID
        self.destinationAccountID = destinationAccountID
        self.categoryID = categoryID
        self.merchantID = merchantID
        self.occurredAt = occurredAt
        self.note = note
    }

    /// 与现有交易是否有实际差异（UI 用于判断"保存"是否需要执行）。
    public func differs(from transaction: Transaction) -> Bool {
        type != transaction.type
            || amountMinor != transaction.amount.minorUnits
            || currency != transaction.amount.currency
            || accountID != transaction.accountID
            || destinationAccountID != transaction.destinationAccountID
            || categoryID != transaction.categoryID
            || merchantID != transaction.merchantID
            || Int(occurredAt.timeIntervalSince1970 / 60) != Int(transaction.occurredAt.timeIntervalSince1970 / 60)
            || (note ?? "") != (transaction.note ?? "")
    }
}
