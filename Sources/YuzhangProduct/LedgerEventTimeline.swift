import Foundation
import YuzhangDomain
import YuzhangFinance
import YuzhangShared

// UX 重构（docs/47 §5）：账本 = Financial Record——主视图是一条**可扫描的事件时间线**。
//
// 纪律：
//   · **商户/对象优先，类别次级**（用户先认出"这是谁"，再看"算哪类"）；
//   · 交易 / 转账 / 退款 / 余额校准各有明确类型语义（图标 + 文案，不靠颜色单独表意）；
//   · 日期分组（新→旧），每天给一行净额（转账与余额校准**不算**收支）；
//   · 被更正（删除/冲销）的记录仍然可见但带标记——账本要可审计，不隐藏历史。
// 纯值构建器：View 只渲染，单测锁住语义与口径。

public enum LedgerEventKind: String, CaseIterable, Sendable {
    case income, expense, transfer, refund, adjustment

    public init(_ type: TransactionType) {
        switch type {
        case .income: self = .income
        case .expense: self = .expense
        case .transfer: self = .transfer
        case .refund: self = .refund
        case .adjustment: self = .adjustment
        }
    }

    public var type: TransactionType {
        switch self {
        case .income: return .income
        case .expense: return .expense
        case .transfer: return .transfer
        case .refund: return .refund
        case .adjustment: return .adjustment
        }
    }

    public var title: String {
        switch self {
        case .income: return "收入"
        case .expense: return "支出"
        case .transfer: return "转账"
        case .refund: return "退款"
        case .adjustment: return "余额校准"
        }
    }

    public var icon: YZIconName {
        switch self {
        case .income: return .income
        case .expense: return .expense
        case .transfer: return .transfer
        case .refund: return .refund
        case .adjustment: return .adjustment
        }
    }

    public var level: YZSemanticLevel {
        switch self {
        case .income: return .healthy
        case .refund, .adjustment: return .info
        case .expense, .transfer: return .neutral
        }
    }

    /// 是否进收支统计（转账中性；余额校准改余额不算收支——与账本/统计口径一致）。
    public var countsTowardCashflow: Bool {
        switch self {
        case .income, .expense, .refund: return true
        case .transfer, .adjustment: return false
        }
    }
}

public struct LedgerTimelineRow: Hashable, Sendable {
    public let transaction: Transaction
    public let kind: LedgerEventKind
    /// 主行：**商户/对象优先**（没有商户才退到分类名）。
    public let primary: String
    /// 次行：类别 / 类型（次级信息）。
    public let secondary: String
    /// 带符号金额文本（统一 `TransactionListBuilder.amountText` 口径）。
    public let amountText: String
    /// 被更正（删除/冲销）的记录：仍然可见，但要标出来。
    public let isCorrected: Bool
}

public struct LedgerTimelineDay: Hashable, Sendable {
    public let day: Date
    /// 当天事件（新→旧）。
    public let rows: [LedgerTimelineRow]
    /// 当天净额（分）：收入 + 退款 − 支出；转账/余额校准/被更正记录不算。
    /// 外币按写入时快照折算（与统计同口径）；无快照的外币不猜（Fail Closed）。
    public let netMinor: Int64
}

public enum LedgerEventTimelineBuilder {
    /// 把交易排成按天分组的事件时间线（新→旧）。
    public static func days(
        transactions: [Transaction],
        categoryNames: [CategoryID: String] = [:],
        merchantNames: [MerchantID: String] = [:],
        currency: CurrencyCode = .cny,
        calendar: Calendar = .current
    ) -> [LedgerTimelineDay] {
        guard !transactions.isEmpty else { return [] }
        var buckets: [Date: [Transaction]] = [:]
        for tx in transactions {
            buckets[calendar.startOfDay(for: tx.occurredAt), default: []].append(tx)
        }
        return buckets.keys.sorted(by: >).map { day in
            // 同一时间戳按 id 升序兜底：Swift 的排序不保证稳定，输入顺序不同会给出不同结果。
            let items = (buckets[day] ?? []).sorted { a, b in
                if a.occurredAt != b.occurredAt { return a.occurredAt > b.occurredAt }
                return a.id.rawValue.uuidString < b.id.rawValue.uuidString
            }
            var net: Int64 = 0
            for tx in items where tx.countsTowardTotals {
                let kind = LedgerEventKind(tx.type)
                guard kind.countsTowardCashflow, let settled = settledMinor(for: tx, base: currency) else { continue }
                switch kind {
                case .income, .refund: net = SafeInt64.adding(net, settled)
                case .expense: net = SafeInt64.subtracting(net, settled)
                case .transfer, .adjustment: break
                }
            }
            return LedgerTimelineDay(day: day, rows: items.map { row(for: $0, categoryNames: categoryNames, merchantNames: merchantNames) }, netMinor: net)
        }
    }

    /// 单条事件行：商户优先、类别次级；更正过的记录带标记。
    public static func row(
        for transaction: Transaction,
        categoryNames: [CategoryID: String],
        merchantNames: [MerchantID: String]
    ) -> LedgerTimelineRow {
        let kind = LedgerEventKind(transaction.type)
        let category = transaction.categoryID.flatMap { categoryNames[$0] }
        let merchant = transaction.merchantID.flatMap { merchantNames[$0] }
        let primary: String
        if let merchant, !merchant.isEmpty {
            primary = merchant
        } else if let category, !category.isEmpty {
            primary = category
        } else {
            primary = TransactionListBuilder.label(for: transaction, categoryNames: categoryNames, merchantNames: merchantNames)
        }
        let secondary: String
        if let category, !category.isEmpty, category != primary {
            secondary = "\(category) · \(kind.title)"
        } else {
            secondary = kind.title
        }
        return LedgerTimelineRow(
            transaction: transaction, kind: kind, primary: primary, secondary: secondary,
            amountText: TransactionListBuilder.amountText(transaction),
            isCorrected: transaction.financialStatus != .active
        )
    }
}
