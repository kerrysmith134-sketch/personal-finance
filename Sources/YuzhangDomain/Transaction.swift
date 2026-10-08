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
        self.source = source
        self.financialStatus = financialStatus
        self.workflowStatus = workflowStatus
        self.createdAt = createdAt
        self.updatedAt = updatedAt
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
