import Foundation

/// **退款分配**：这笔退款到底冲抵了哪笔支出、多少钱。
///
/// 审计 P0-6：此前"退款到账"只是一个增加余额的 inflow，**没有强制、可追溯的原始支出分配关系**；
/// 于是用户问"那台显示器我最后自己掏了多少"时，系统只能靠启发式猜，
/// 而且一笔退款可以被重复冲抵、可以跨币种冲抵、可以超过原支出金额——都不报错。
/// 本类型把这条关系变成**可校验的值**：金额、币种、状态都是事实，不是推断。
public struct RefundAllocation: Hashable, Sendable, Codable {
    public let originalTransactionID: TransactionID
    public let refundTransactionID: TransactionID
    public let amountMinor: Int64
    public let currency: CurrencyCode

    public init(
        originalTransactionID: TransactionID,
        refundTransactionID: TransactionID,
        amountMinor: Int64,
        currency: CurrencyCode
    ) {
        self.originalTransactionID = originalTransactionID
        self.refundTransactionID = refundTransactionID
        self.amountMinor = amountMinor
        self.currency = currency
    }
}

public enum RefundAllocationError: Error, Equatable, Sendable {
    case amountNotPositive
    case selfLink
    case originalNotExpense
    case originalNotSettleable(status: String)
    case currencyMismatch(original: CurrencyCode, refund: CurrencyCode)
    /// 分配额超过原始支出的剩余可冲抵金额。
    case overAllocation(remaining: Int64, requested: Int64)
}

/// 退款分配的**唯一校验/拆分规则**（纯函数）。
///
/// 为什么放在 Domain 且做成纯函数：匹配（`ReimbursementMatcher`）回答"最可能是哪笔"，
/// 分配回答"能不能冲、能冲多少"。两者混在一起时，错误会以"连错一笔"的形式静默落库——
/// 而那会让**两笔账同时错**。
public enum RefundAllocationPolicy {
    /// 校验「这笔退款能否按 amount 冲抵 original」。
    /// - Parameter alreadyAllocatedMinor: 该原始支出已被冲抵的金额（0 = 还没被冲过）
    public static func validate(
        refundAmountMinor: Int64,
        refundCurrency: CurrencyCode,
        refundTransactionID: TransactionID,
        original: Transaction,
        alreadyAllocatedMinor: Int64 = 0
    ) throws {
        guard refundAmountMinor > 0 else { throw RefundAllocationError.amountNotPositive }
        guard original.id != refundTransactionID else { throw RefundAllocationError.selfLink }
        guard original.type == .expense else { throw RefundAllocationError.originalNotExpense }
        guard original.financialStatus == .active, original.countsTowardTotals else {
            throw RefundAllocationError.originalNotSettleable(status: original.financialStatus.rawValue)
        }
        guard original.amount.currency == refundCurrency else {
            throw RefundAllocationError.currencyMismatch(
                original: original.amount.currency, refund: refundCurrency
            )
        }
        let remaining = original.amount.minorUnits - max(0, alreadyAllocatedMinor)
        guard refundAmountMinor <= remaining else {
            // 退款大于原支出 = 数据错了（或用户在记一笔"赔付"而不是退款）。
            // 宁可拒绝并让用户显式处理，也不要写出一条"冲抵超了"的关系链。
            throw RefundAllocationError.overAllocation(remaining: remaining, requested: refundAmountMinor)
        }
    }

    /// 把一笔退款按候选顺序拆成若干条分配（每笔原始支出最多被冲到它的剩余额）。
    ///
    /// 返回 `unallocatedMinor > 0` 时调用方必须**明确处理**（例如提示用户"有 ¥X 没有对应支出"），
    /// 不允许把它悄悄当成"没有退款"。
    public static func allocate(
        refundAmountMinor: Int64,
        refundCurrency: CurrencyCode,
        refundTransactionID: TransactionID,
        candidates: [(transaction: Transaction, alreadyAllocatedMinor: Int64)]
    ) throws -> (allocations: [RefundAllocation], unallocatedMinor: Int64) {
        guard refundAmountMinor > 0 else { throw RefundAllocationError.amountNotPositive }
        var remaining = refundAmountMinor
        var allocations: [RefundAllocation] = []
        for candidate in candidates {
            guard remaining > 0 else { break }
            let original = candidate.transaction
            // 币种/类型/状态不匹配的候选直接跳过（它们本来就不该被匹配到）
            guard original.amount.currency == refundCurrency,
                  original.type == .expense,
                  original.financialStatus == .active,
                  original.countsTowardTotals,
                  original.id != refundTransactionID else { continue }
            let available = original.amount.minorUnits - max(0, candidate.alreadyAllocatedMinor)
            guard available > 0 else { continue }
            let take = min(remaining, available)
            try validate(
                refundAmountMinor: take, refundCurrency: refundCurrency,
                refundTransactionID: refundTransactionID,
                original: original, alreadyAllocatedMinor: candidate.alreadyAllocatedMinor
            )
            allocations.append(RefundAllocation(
                originalTransactionID: original.id,
                refundTransactionID: refundTransactionID,
                amountMinor: take,
                currency: refundCurrency
            ))
            remaining -= take
        }
        return (allocations, remaining)
    }
}
