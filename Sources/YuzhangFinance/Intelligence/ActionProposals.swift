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
        /// 给若干笔未分类支出应用同一个分类（不改金额）。
        case classifyUncategorized
        /// 补记一笔本该发生、但账本里没有的固定支出（房租/房贷等）。
        case recordMissing
    }

    /// 动作的具体载荷。用枚举而不是一堆可选字段：
    /// 让"这类动作需要什么"在类型上就写清楚，调用方不会漏参数。
    public enum Payload: Hashable, Sendable {
        case reverseDuplicate(target: TransactionID, keep: TransactionID)
        /// 要归类的交易（目标分类由 AI 在消息里给出，并由调用方校验是本机真实分类）。
        case classifyUncategorized(transactions: [TransactionID])
        /// 补记一笔固定支出（用户确认后才真的写账本）。
        case recordMissing(
            merchantID: MerchantID, amountMinor: Int64, currency: CurrencyCode,
            occurredAt: Date, categoryID: CategoryID?
        )
    }

    public let id: String
    public let kind: Kind
    public let payload: Payload
    public let amountMinor: Int64
    public let currency: CurrencyCode
    public let occurredAt: Date
    /// 人类可读的"这是哪一笔"（商户/分类/备注）。
    public let label: String
    /// 供 AI 措辞与用户复核的事实行（数字必须已渲染好）。
    public let evidence: [String]

    public init(
        id: String, kind: Kind, payload: Payload,
        amountMinor: Int64, currency: CurrencyCode, occurredAt: Date, label: String, evidence: [String]
    ) {
        self.id = id
        self.kind = kind
        self.payload = payload
        self.amountMinor = amountMinor
        self.currency = currency
        self.occurredAt = occurredAt
        self.label = label
        self.evidence = evidence
    }

    /// 冲销类动作的"被冲销的那笔"（其它类型为 nil）。
    public var duplicateTarget: TransactionID? {
        if case .reverseDuplicate(let target, _) = payload { return target }
        return nil
    }

    /// 冲销类动作的"保留的那笔"。
    public var duplicateKeep: TransactionID? {
        if case .reverseDuplicate(_, let keep) = payload { return keep }
        return nil
    }

    /// 归类类动作波及的交易。
    public var uncategorizedTransactions: [TransactionID]? {
        if case .classifyUncategorized(let transactions) = payload { return transactions }
        return nil
    }

    /// 补记类动作的明细。
    public var missingRecord: (
        merchantID: MerchantID, amountMinor: Int64, currency: CurrencyCode,
        occurredAt: Date, categoryID: CategoryID?
    )? {
        if case .recordMissing(let merchantID, let amount, let currency, let occurredAt, let category)
            = payload {
            return (merchantID, amount, currency, occurredAt, category)
        }
        return nil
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
                    payload: .reverseDuplicate(target: candidate.id, keep: anchor.id),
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

    /// 找"还没分类"的支出，按标签聚成一批 → 提议一键归类。
    ///
    /// 为什么按标签聚合而不是逐笔：用户面对 20 笔待分类只会关掉通知。
    /// 一批同类（同一家店/同一个习惯）一次确认，才可能被真正处理。
    /// 目标分类由 AI 给出（它擅长这个），但必须逐字来自本机分类名单。
    public static func uncategorizedCandidates(
        transactions: [Transaction],
        merchantNames: [MerchantID: String] = [:],
        reference: Date = Date(),
        lookbackDays: Int = 90,
        maxTransactions: Int = 5
    ) -> [ProposedAction] {
        let cutoff = reference.addingTimeInterval(-Double(lookbackDays) * 86_400)
        let pending = transactions.filter {
            $0.countsTowardTotals && $0.type == .expense
                && $0.categoryID == nil
                && $0.occurredAt >= cutoff
        }
        guard !pending.isEmpty else { return [] }

        var groups: [String: [Transaction]] = [:]
        for transaction in pending {
            groups[label(for: transaction, merchantNames: merchantNames, categoryNames: [:]), default: []]
                .append(transaction)
        }
        // 挑最大的一组（笔数优先，其次金额）——一次只提一件，不要刷屏。
        guard let (name, group) = groups.max(by: { lhs, rhs in
            if lhs.value.count != rhs.value.count { return lhs.value.count < rhs.value.count }
            let l = lhs.value.reduce(Int64(0)) { $0 + $1.amount.minorUnits }
            let r = rhs.value.reduce(Int64(0)) { $0 + $1.amount.minorUnits }
            return l < r
        }) else { return [] }

        let sorted = group.sorted { $0.occurredAt > $1.occurredAt }
        let chosen = Array(sorted.prefix(maxTransactions))
        let total = group.reduce(Int64(0)) { $0 + $1.amount.minorUnits }
        let currency = group.first?.amount.currency ?? .cny
        return [ProposedAction(
            id: "uncat:\(name)",
            kind: .classifyUncategorized,
            payload: .classifyUncategorized(transactions: chosen.map(\.id)),
            amountMinor: total,
            currency: currency,
            occurredAt: sorted.first?.occurredAt ?? reference,
            label: name,
            evidence: [
                "「\(name)」有 \(group.count) 笔支出没有分类，合计 \(MoneyText.format(minor: total, currencyCode: currency.rawValue, minorUnitScale: currency.minorUnitScale))",
                "最近一笔在 \(DateText.monthDay(sorted.first?.occurredAt ?? reference))",
                "本次会处理其中 \(chosen.count) 笔",
            ]
        )]
    }

    /// 固定支出"该扣却没记"的候选（房租/房贷/学费这类）。
    ///
    /// 只认 `recurringBill`、**不认订阅**：订阅消失多半是用户自己取消了（那是省钱，不是漏记），
    /// 而固定支出消失几乎只有一种解释——忘了记。误报方向必须是"少提"，
    /// 因为错误补记会凭空多出一笔支出。
    public static func missingBillCandidates(
        transactions: [Transaction],
        recurring: [RecurringSeries],
        merchantNames: [MerchantID: String] = [:],
        reference: Date = Date(),
        graceDays: Int = 3
    ) -> [ProposedAction] {
        var result: [ProposedAction] = []
        for series in recurring where series.kind == .recurringBill {
            // 宽限期：扣款延迟 / 用户晚几天才记，都算正常。
            let deadline = series.nextExpectedAt.addingTimeInterval(Double(graceDays) * 86_400)
            guard reference >= deadline else { continue }
            // 该期附近有没有同商户、金额相近的记录？有就不是漏记。
            let windowStart = series.nextExpectedAt.addingTimeInterval(-7 * 86_400)
            let nearby = transactions.filter {
                $0.merchantID == series.merchantID
                    && $0.countsTowardTotals
                    && $0.occurredAt >= windowStart
                    && $0.occurredAt <= reference
            }
            let alreadyRecorded = nearby.contains { transaction in
                abs(transaction.amount.minorUnits - series.medianAmountMinor)
                    <= series.medianAmountMinor / 4
            }
            guard !alreadyRecorded else { continue }

            let name = merchantNames[series.merchantID] ?? "固定支出"
            let amount = series.medianAmountMinor
            result.append(ProposedAction(
                id: "miss:\(series.merchantID.rawValue.uuidString):\(Int(series.nextExpectedAt.timeIntervalSince1970 / 86_400))",
                kind: .recordMissing,
                payload: .recordMissing(
                    merchantID: series.merchantID,
                    amountMinor: amount,
                    currency: series.currency,
                    occurredAt: series.nextExpectedAt,
                    categoryID: nearby.first?.categoryID
                ),
                amountMinor: amount,
                currency: series.currency,
                occurredAt: series.nextExpectedAt,
                label: name,
                evidence: [
                    "「\(name)」按 \(series.intervalDays) 天一次，上次在 \(DateText.monthDay(series.lastOccurredAt))，"
                        + "预计 \(DateText.monthDay(series.nextExpectedAt)) 该扣 \(MoneyText.format(minor: amount, currencyCode: series.currency.rawValue, minorUnitScale: series.currency.minorUnitScale))",
                    "账本里此后没有「\(name)」的记录",
                    "如果确实已经付了，补记后报表才准；如果没付，点「不用了」",
                ]
            ))
        }
        return result.sorted { $0.occurredAt > $1.occurredAt }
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
