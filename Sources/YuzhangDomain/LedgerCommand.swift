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
    /// 校准笔缺方向，或多带了对账户——对账写错了方向等于把余额改反。
    case adjustmentNeedsDirectionWithoutDestination

    /// 分类拆分的合计与交易金额不等。
    ///
    /// 这是**拒绝写入**而不是警告：明细合计与交易金额一旦不等，
    /// 分类报表与账本总额就成了两套对不上的数字。宁可不拆（退回单一分类）。
    case splitTotalMismatch(expected: Int64, actual: Int64)

    /// 提交前的业务不变量被破坏（事务已回滚）。
    ///
    /// 为什么需要这个 case：有些错误**不会自己报错**——`UPDATE … WHERE id = 1`
    /// 影响 0 行、事件行写丢了、效应条数不对，都会"安静地成功"。
    /// 这类问题必须在 COMMIT 之前抓住，否则账本会以"看起来完整"的形态落库。
    case invariantViolation(String)

    /// 金额运算溢出（加减/取相反数）。**必须显式失败**，不能截断成"看起来正常"的数。
    case amountOverflow

    /// 写入方基于的账本版本已经过期（读→算→写期间有别的写入落库）。
    /// 典型场景：余额校准基于旧余额算出差额，若期间已有人记账，再写就会把差额算错。
    case concurrentModification(expectedVersion: Int64, actualVersion: Int64)

    /// 幂等键命中的记录**已被冲销/删除**：它不是"这次的成功"，
    /// 直接返回会让用户以为记上了（实际账本没动）。
    case idempotencyHitVoidedRecord(existingTransactionID: TransactionID)

    /// 外币交易编辑时缺少可用的汇率快照（原币种变了，或旧数据没存汇率）。
    /// 编辑不能凭空造一个汇率（那是第二个真相）：拒绝并让用户冲销后按新金额重记。
    case fxRateRequired(currency: CurrencyCode)
}

/// 用户编辑分类时的参数错误。
///
/// 为什么单独一个类型（而不是塞进 `LedgerError`）：它由**用户输入**直接触发，
/// 必须有话可说——界面用 `error.localizedDescription` 直接展示，
/// 所以实现 `LocalizedError` 并给出中文说明（`LedgerError` 是给程序分支用的，没有文案）。
public enum CategoryEditError: LocalizedError, Equatable, Sendable {
    case emptyName
    case duplicateName(String)
    /// 兜底分类「其他」缺失（预置数据被破坏）——删除分类要把账目迁到它那里，没有就不能动手。
    case fallbackCategoryMissing
    /// 分类不存在（多半已被删除）。用于拒绝对幽灵分类写设置。
    case unknownCategory

    public var errorDescription: String? {
        switch self {
        case .emptyName: return "分类名不能为空"
        case .duplicateName(let name): return "已经有「\(name)」这个分类了"
        case .fallbackCategoryMissing: return "缺少兜底分类「其他」，无法安全迁移该分类下的账目"
        case .unknownCategory: return "这个分类不存在（可能已经被删掉了）"
        }
    }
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
    /// 写入时使用的汇率（1 单位原币 = ? 账户币种）。
    ///
    /// 为什么必须随账留存：跨币种交易的原币金额与账户币种金额一旦分开存，
    /// **没有汇率就无法回溯"当时的换算是怎么来的"**，也无法在导出/审计时复核。
    /// 汇率是那一瞬间的事实，事后再查会变——所以它是快照，不是查询结果。
    public let fxRate: Decimal?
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
    /// **写入前置条件**（可选）：调用方基于哪个账本版本算出了这笔。
    /// 事务内会校验版本未变；变了就拒绝写入（而不是基于过期状态落一笔错的）。
    public var expectedLedgerVersion: Int64?

    /// 仅 `.adjustment` 使用：这笔校准是加钱（increase）还是扣钱（decrease）。
    /// 其它类型必须为 nil——方向的语义由类型决定（docs/02 §2），不允许多头定义。
    public let adjustmentDirection: EffectDirection?

    public init(
        id: TransactionID = TransactionID(),
        idempotencyKey: IdempotencyKey,
        principal: PrincipalID = PrincipalID("user"),
        type: TransactionType,
        amount: Money,
        effectAmount: Money? = nil,
        fxRate: Decimal? = nil,
        accountID: AccountID,
        destinationAccountID: AccountID? = nil,
        occurredAt: Date,
        merchantID: MerchantID? = nil,
        categoryID: CategoryID? = nil,
        note: String? = nil,
        rawInput: String? = nil,
        receiptPath: String? = nil,
        source: TransactionSource,
        adjustmentDirection: EffectDirection? = nil,
        expectedLedgerVersion: Int64? = nil
    ) {
        self.id = id
        self.idempotencyKey = idempotencyKey
        self.principal = principal
        self.type = type
        self.amount = amount
        self.effectAmount = effectAmount
        self.fxRate = fxRate
        self.accountID = accountID
        self.destinationAccountID = destinationAccountID
        self.occurredAt = occurredAt
        self.merchantID = merchantID
        self.categoryID = categoryID
        self.note = note
        self.rawInput = rawInput
        self.receiptPath = receiptPath
        self.source = source
        self.adjustmentDirection = adjustmentDirection
        self.expectedLedgerVersion = expectedLedgerVersion
    }

    /// 效应金额（缺省等于原金额）。
    public var resolvedEffectAmount: Money { effectAmount ?? amount }
}

/// 审计事件：不是 debug log，长期可审计（docs/03 §3）。
public struct AuditEvent: Hashable, Codable, Sendable {
    public enum ActorType: String, Codable, Sendable { case user, system, agent, llm }
    public enum ActionType: String, Codable, Sendable { case recordTransaction, createAccount, reverseTransaction, amendTransaction, correctEffectAmount }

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

// MARK: - 用户可见文案（LedgerError 的每一个 case 都必须会说人话）

/// 为什么需要：App 的保存/删除/更正失败提示大量用 `"…失败：\(error)"` 或
/// `error.localizedDescription`——未实现 LocalizedError 时 Foundation 给的是
/// 桥接占位串（带模块名/类型名，英文），用户看到的是
/// 「保存失败：The operation couldn't be completed. (YuzhangDomain.LedgerError error 5.)」。
/// 项目已有明确教训「不许把枚举名漏给用户」，这里把 14 个 case 逐条翻成人话，
/// 且**每条都指向下一步该做什么**（重试 / 换账户 / 先冲销）。
extension LedgerError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .accountNotFound:
            return "找不到这个账户（可能已被删除）"
        case .unknownTransaction:
            return "找不到这笔记录（可能已被删除）"
        case .correctionNotAllowed(let status):
            return "这笔记录已经是「\(Self.financialStatusText(status))」状态，不能再更正"
        case .categoryNameTaken(let name):
            return "已经有「\(name)」这个分类了"
        case .accountArchived:
            return "这个账户已归档，不能用于记账"
        case .invalidAmount:
            return "金额必须大于 0"
        case .currencyMismatchWithAccount(let expected, let actual):
            return "币种和账户不一致（账户是 \(expected.rawValue)，这笔是 \(actual.rawValue)）"
        case .transferRequiresDestination:
            return "转账需要选择转入账户"
        case .transferSourceEqualsDestination:
            return "转出和转入不能是同一个账户"
        case .idempotencyConflict:
            return "这笔已经记过了（重复提交被拒绝）"
        case .adjustmentNeedsDirectionWithoutDestination:
            return "对账校准的方向或账户不对，已拒绝写入"
        case .splitTotalMismatch(let expected, let actual):
            return "分类明细合计和交易金额对不上（差 \(expected - actual) 分），已拒绝写入"
        case .invariantViolation(let detail):
            // detail 由本仓库自己拼，已是中文；保留它用户才看得懂"哪一步不变量没过"。
            return "账本一致性校验未通过：\(detail)"
        case .amountOverflow:
            return "金额超出可表示范围"
        case .concurrentModification:
            return "账本刚被别的操作改动过，请重试"
        case .idempotencyHitVoidedRecord:
            return "这条之前被冲销或删除了，不能当作本次成功；改一下内容、或稍后再记一笔新的"
        case .fxRateRequired:
            // 不拼币种代码：项目卫生规则要求"币种呈现只有 MoneyText 一处"
            // （否则会在别处写出「CNY 88」这类与「¥88」打架的串）。
            return "这笔外币缺少写入时的汇率快照，无法编辑；可以冲销后按新金额重记"
        }
    }

    /// 状态机里的终态名 → 人话（`reversed`/`deleted` 不能直接给用户看）。
    static func financialStatusText(_ raw: String) -> String {
        switch raw {
        case FinancialStatus.reversed.rawValue: return "已冲销"
        case FinancialStatus.deleted.rawValue: return "已删除"
        case FinancialStatus.active.rawValue: return "有效"
        default: return raw
        }
    }
}
