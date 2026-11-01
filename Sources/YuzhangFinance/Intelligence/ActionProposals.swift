import Foundation
import YuzhangDomain
import YuzhangShared

// 可执行提议（ActionProposal）：AI 从"只能说"变成"能提议做事"。
//
// 设计红线（INV-02 / INV-08）：
//   · AI **不产生**提议，只**选择并措辞**一条已由确定性检测器命中的候选；
//   · 提议只是"一张单子"，用户点确认后仍走 **既有** 冲销/校正链路写账本；
//   · 每个候选带稳定 id 与证据文本，界面可复核，AI 无法凭空造一个动作。
//
// 本轮只接一类动作：**疑似重复记账 → 冲销多余的那笔**。
// 选它的理由：信号最强（同账户、同金额、同标签、录入时间相差几分钟），
// 误判代价可控（用户一眼能看出"这两笔是不是同一笔"），且冲销是可逆的（留痕不删）。

public struct ProposedAction: Hashable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        /// 冲销一笔疑似重复的记录（保留更早的那笔）。
        case reverseDuplicate
    }

    public let id: String
    public let kind: Kind
    /// 要冲销的那笔（较晚录入的）。
    public let targetTransactionID: TransactionID
    /// 保留的那笔（较早录入的）。
    public let keepTransactionID: TransactionID
    public let amountMinor: Int64
    public let currency: CurrencyCode
    public let occurredAt: Date
    /// 人类可读的"这是哪一笔"（商户/分类/备注）。
    public let label: String
    /// 供 AI 措辞与用户复核的事实行（数字必须已渲染好）。
    public let evidence: [String]

    public init(
        id: String, kind: Kind, targetTransactionID: TransactionID, keepTransactionID: TransactionID,
        amountMinor: Int64, currency: CurrencyCode, occurredAt: Date, label: String, evidence: [String]
    ) {
        self.id = id
        self.kind = kind
        self.targetTransactionID = targetTransactionID
        self.keepTransactionID = keepTransactionID
        self.amountMinor = amountMinor
        self.currency = currency
        self.occurredAt = occurredAt
        self.label = label
        self.evidence = evidence
    }
}

public enum ActionProposalEngine {
    /// 录入时间窗口：同一笔账被提交两次，通常间隔几秒到几分钟。
    /// 用 `createdAt`（写入账本的时间）而不是 `occurredAt`（消费时间）：
    /// 后者可能被用户改成"昨天"，那正是误报的来源。
    public static let duplicateWindow: TimeInterval = 10 * 60

    /// 找疑似重复：同账户、同金额、同标签，且**录入时间**相近。
    ///
    /// 只考虑仍计入统计的支出（`countsTowardTotals`）；收入/转账重复的语义不同，
    /// 不在这批候选里（宁可不提，也不能提错）。
    public static func duplicateCandidates(
        transactions: [Transaction],
        merchantNames: [MerchantID: String] = [:],
        categoryNames: [CategoryID: String] = [:],
        window: TimeInterval = duplicateWindow
    ) -> [ProposedAction] {
        struct Key: Hashable {
            let account: AccountID
            let amount: Int64
            let currency: CurrencyCode
            let label: String
        }

        let expenses = transactions.filter {
            $0.countsTowardTotals && $0.type == .expense
        }

        var groups: [Key: [Transaction]] = [:]
        for transaction in expenses {
            let key = Key(
                account: transaction.accountID,
                amount: transaction.amount.minorUnits,
                currency: transaction.amount.currency,
                label: label(
                    for: transaction, merchantNames: merchantNames, categoryNames: categoryNames
                )
            )
            groups[key, default: []].append(transaction)
        }

        var proposals: [ProposedAction] = []
        for (key, group) in groups {
            guard group.count > 1 else { continue }
            let ordered = group.sorted { $0.createdAt < $1.createdAt }
            // 以第一笔为锚，任何在窗口内"又记了一次"的都算候选。
            var anchor = ordered[0]
            for candidate in ordered.dropFirst() {
                guard candidate.createdAt.timeIntervalSince(anchor.createdAt) <= window else {
                    anchor = candidate
                    continue
                }
                proposals.append(ProposedAction(
                    id: "dup:\(candidate.id.rawValue.uuidString)",
                    kind: .reverseDuplicate,
                    targetTransactionID: candidate.id,
                    keepTransactionID: anchor.id,
                    amountMinor: key.amount,
                    currency: key.currency,
                    occurredAt: candidate.occurredAt,
                    label: key.label,
                    evidence: [
                        "同一账户、同一金额 \(MoneyText.format(minor: key.amount, currencyCode: key.currency.rawValue, minorUnitScale: key.currency.minorUnitScale))、同一标签「\(key.label)」",
                        "两笔记录相隔 \(Int(candidate.createdAt.timeIntervalSince(anchor.createdAt) / 60)) 分钟录入",
                        "第一笔录入于 \(DateText.monthDay(anchor.occurredAt)) \(timeText(anchor.createdAt))，"
                            + "第二笔录入于 \(DateText.monthDay(candidate.occurredAt)) \(timeText(candidate.createdAt))",
                    ]
                ))
            }
        }
        // 稳定顺序（同金额同时刻不确定时的可复现性）。
        return proposals.sorted { $0.id < $1.id }
    }

    static func label(
        for transaction: Transaction,
        merchantNames: [MerchantID: String],
        categoryNames: [CategoryID: String]
    ) -> String {
        if let merchantID = transaction.merchantID, let name = merchantNames[merchantID], !name.isEmpty {
            return name
        }
        if let note = transaction.note, !note.trimmingCharacters(in: .whitespaces).isEmpty {
            return note.trimmingCharacters(in: .whitespaces)
        }
        if let categoryID = transaction.categoryID, let name = categoryNames[categoryID], !name.isEmpty {
            return name
        }
        return "未命名支出"
    }

    static func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
