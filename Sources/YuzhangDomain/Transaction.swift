import Foundation

// TransactionType：金额恒正，经济方向由类型决定（docs/02 §2、§4）。
public enum TransactionType: String, Codable, Sendable, CaseIterable {
    case income
    case expense
    case transfer
    case refund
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
        self.createdAt = createdAt
        self.updatedAt = updatedAt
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

/// 交易关系（冲销链、转账关联）。审计与解释的载体。
public enum TransactionRelationType: String, Codable, Sendable {
    case reversal
    case transferLink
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
