import Foundation
import YuzhangDomain

/// **扫小票时的去重策略**。
///
/// ## 为什么需要它（真实缺陷）
///
/// 此前是 `pendingDrafts.contains(where: { $0.draft == draft })` ——
/// **内容相同就直接丢弃，且一声不吭**。
///
/// 两种情况都会踩到：
/// 1. **真的买了两份一样的东西**（两杯同款咖啡、两份同价套餐）：
///    第二张小票被静默丢掉 → **账少记一笔**，而用户不会知道；
/// 2. **同一张票拍两次**：第一笔还在待确认里，第二张被丢掉——这种情况结果是"对的"，
///    但用户看不出发生了什么。
///
/// 两条都指向同一个结论：**不能静默丢弃，也不能静默重复**。
/// 所以策略是——**照常入队，但明确提示"看起来和刚才那笔一样"**，
/// 由用户决定是"真的两份"还是"重复拍了"。
public enum ReceiptScanPolicy {

    public enum Decision: Equatable, Sendable {
        /// 正常入队。
        case enqueue
        /// 入队，但要提示可能重复（用户可自行删掉）。
        case enqueueButWarnPossibleDuplicate(inPending: Bool)
    }

    /// 判定是否"可能是重复"。
    ///
    /// 判据刻意保守（同日 + 同金额 + 同商户都相同才算）：
    /// 宁可多提示一次（提示很轻，只是确认卡上的一行字），
    /// 也不能把"真的第二份"丢掉——**少记账比多问一句严重得多**。
    public static func decide(
        draft: TransactionDraft,
        pendingDrafts: [RecordFlow.PendingDraft],
        transactions: [Transaction]
    ) -> Decision {
        let inPending = pendingDrafts.contains { sameCharge($0.draft, draft) }
        if inPending { return .enqueueButWarnPossibleDuplicate(inPending: true) }
        let recorded = transactions.contains { sameCharge($0, draft) }
        if recorded { return .enqueueButWarnPossibleDuplicate(inPending: false) }
        return .enqueue
    }

    /// 提示文案（`nil` = 无需提示）。
    public static func warning(for decision: Decision) -> String? {
        switch decision {
        case .enqueue:
            return nil
        case .enqueueButWarnPossibleDuplicate(let inPending):
            return inPending
                ? "这张票看起来和待确认里那笔一样（可能是重复拍了）。如果不是重复的，直接确认就行；如果是，删掉一张。"
                : "这张票看起来和**已经记过**的一笔一样（可能是重复拍了）。确认一下是不是同一张。"
        }
    }

    // MARK: 判据

    /// 同日 + 同金额 + 同商户 = 可能是同一笔。
    static func sameCharge(_ draft: TransactionDraft, _ other: TransactionDraft) -> Bool {
        guard let amount = draft.resolvedAmount, let otherAmount = other.resolvedAmount,
              amount == otherAmount else { return false }
        guard sameDay(draft.resolvedDate, other.resolvedDate) else { return false }
        let merchant = normalizedMerchant(draft.extraction.merchant)
        let otherMerchant = normalizedMerchant(other.extraction.merchant)
        // 两边都有商户时才比商户名；一方没有就只按"同日同额"判（保守地提示）
        if let merchant, let otherMerchant { return merchant == otherMerchant }
        return true
    }

    static func sameCharge(_ transaction: Transaction, _ draft: TransactionDraft) -> Bool {
        guard transaction.type == .expense,
              let amount = draft.resolvedAmount,
              transaction.amount == amount else { return false }
        guard sameDay(transaction.occurredAt, draft.resolvedDate) else { return false }
        return true
    }

    static func sameDay(_ lhs: Date?, _ rhs: Date?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case (let lhs?, let rhs?):
            let calendar = Calendar(identifier: .gregorian)
            return calendar.isDate(lhs, inSameDayAs: rhs)
        default: return false
        }
    }

    static func normalizedMerchant(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
