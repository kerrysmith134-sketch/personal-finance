import Foundation

// Ledger 写入契约（docs/02 §6）：TransactionService 是唯一 Ledger Write Gateway。
// 访问链固定：Agent → Tool → Service → Repository → SQLite。
// LLM → Repository 是最严重违例（INV-02/03）。

public struct IdempotencyKey: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

public struct PrincipalID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

public enum LedgerError: Error, Equatable, Sendable {
    case accountNotFound(AccountID)
    case unknownTransaction(UUID)
    /// 已处于终态（deleted/reversed）的记录不可重复更正——明确拒绝而非静默成功
    case correctionNotAllowed(status: String)
    case categoryNameTaken(String)
    case accountArchived(AccountID)
    case invalidAmount
    case currencyMismatchWithAccount(expected: CurrencyCode, actual: CurrencyCode)
    case transferRequiresDestination
    case transferSourceEqualsDestination
    case idempotencyConflict(existingTransactionID: TransactionID)
}

/// 入账命令：确认卡片「右滑确认」最终编译成它。
public struct LedgerRecordCommand: Sendable {
    public let id: TransactionID
    public let idempotencyKey: IdempotencyKey
    public let principal: PrincipalID
    public let type: TransactionType
    /// 交易原币种金额（真值恒正）。跨境交易保留原币种（PRD §8.3）。
    public let amount: Money
    /// 效应侧金额（账户币种）。缺省 = amount；跨境交易由 FX 快照折算，保证余额可重放。
    public var effectAmount: Money?
    public let accountID: AccountID
    public let destinationAccountID: AccountID?
    public let occurredAt: Date
    public let merchantID: MerchantID?
    public let categoryID: CategoryID?
    public let note: String?
    /// 原始输入与来源（见 Transaction.rawInput 的说明）——落库后详情页可追溯。
    public let rawInput: String?
    public let receiptPath: String?
    public let source: TransactionSource

    public init(
        id: TransactionID = TransactionID(),
        idempotencyKey: IdempotencyKey,
        principal: PrincipalID = PrincipalID("user"),
        type: TransactionType,
        amount: Money,
        effectAmount: Money? = nil,
        accountID: AccountID,
        destinationAccountID: AccountID? = nil,
        occurredAt: Date,
        merchantID: MerchantID? = nil,
        categoryID: CategoryID? = nil,
        note: String? = nil,
        rawInput: String? = nil,
        receiptPath: String? = nil,
        source: TransactionSource
    ) {
        self.id = id
        self.idempotencyKey = idempotencyKey
        self.principal = principal
        self.type = type
        self.amount = amount
        self.effectAmount = effectAmount
        self.accountID = accountID
        self.destinationAccountID = destinationAccountID
        self.occurredAt = occurredAt
        self.merchantID = merchantID
        self.categoryID = categoryID
        self.note = note
        self.rawInput = rawInput
        self.receiptPath = receiptPath
        self.source = source
    }

    /// 效应金额（缺省等于原金额）。
    public var resolvedEffectAmount: Money { effectAmount ?? amount }
}

/// 审计事件：不是 debug log，长期可审计（docs/03 §3）。
public struct AuditEvent: Hashable, Codable, Sendable {
    public enum ActorType: String, Codable, Sendable { case user, system, agent, llm }
    public enum ActionType: String, Codable, Sendable { case recordTransaction, createAccount, reverseTransaction, amendTransaction }

    public let id: UUID
    public let actorType: ActorType
    public let actorID: String?
    public let actionType: ActionType
    public let targetType: String
    public let targetID: String?
    public let result: String
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        actorType: ActorType,
        actorID: String?,
        actionType: ActionType,
        targetType: String,
        targetID: String?,
        result: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.actorType = actorType
        self.actorID = actorID
        self.actionType = actionType
        self.targetType = targetType
        self.targetID = targetID
        self.result = result
        self.createdAt = createdAt
    }
}
