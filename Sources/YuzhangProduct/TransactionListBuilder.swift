import Foundation
import YuzhangDomain
import YuzhangFinance
import YuzhangShared

// 交易列表的查询与分组（从视图里抽出来，因为它同时是**性能热点**和**可测逻辑**）。
//
// 为什么必须抽出来：
//   1) 原先这三件事（筛选/搜索、按天分组、合计）都是 View 的计算属性，
//      而 SwiftUI 每次渲染都会重算 —— 2 万笔账时这是实打实的卡顿；
//   2) 原实现里给每笔交易找分类名用的是**线性扫描**（O(笔数 × 分类数)），
//      与之前修过的同一类问题（改成字典查表即可 O(1)）；
//   3) 放在可测层之后，"搜金额能不能搜到""合计算不算退款"这类行为才有测试守着。

public enum TransactionListFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case expense = "支出"
    case income = "收入"
    case transfer = "转账"
    public var id: String { rawValue }
}

public struct TransactionDayGroup: Identifiable, Equatable, Sendable {
    public let day: Date
    public let transactions: [Transaction]
    public var id: Date { day }
    /// 当日支出合计（只统计"算数的"支出，退款冲减）
    public let dayExpenseMinor: Int64
}

public enum TransactionListBuilder {
    /// 分类名查表（一次建表，避免逐笔线性扫描）。
    public static func categoryNames(_ categories: [CategoryRecord]) -> [CategoryID: String] {
        Dictionary(categories.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    /// 列表行的标题：**分类优先**，其次商户名，最后退到交易类型。
    /// 用户口中的"这是什么账"指的就是分类（与首页最近交易同一口径）。
    public static func label(
        for transaction: Transaction,
        categoryNames: [CategoryID: String],
        merchantNames: [MerchantID: String] = [:]
    ) -> String {
        if let categoryID = transaction.categoryID, let name = categoryNames[categoryID] { return name }
        if let merchantID = transaction.merchantID, let name = merchantNames[merchantID], !name.isEmpty { return name }
        // 没有分类的支出统一显示**兜底分类名**（与报表、与"删除分类后归到其他"同一处口径）。
        // 此前这里回落到交易类型「支出」，于是同一笔账在列表里叫「支出」、
        // 在报表里叫「其他」——用户没法把两处对上，而且「支出」是类型不是分类
        // （用户正是抱怨过"只显示支出，没有直接分类"）。
        switch transaction.type {
        case .income: return "收入"
        case .transfer: return "转账"
        case .adjustment: return "余额校准"
        case .expense, .refund: return CategoryFallback.name
        }
    }

    /// 金额展示（统一走 MoneyText，符号在外）。
    ///
    /// **带币种**：此前一律渲染成 `¥`，于是外币账目在列表里被显示成人民币
    /// （US$100 写成 ¥100）——用户拿着这张表核对账目就会算错。
    /// 本位币（CNY）仍然只显示 `¥`，非本位币显示三位代码前缀（与 MoneyText 同一处实现）。
    /// 精度按币种 `minorUnitScale`（日元 500 就是 500，不是 5）。
    public static func amountText(_ transaction: Transaction) -> String {
        let sign = transaction.type == .income ? "+" : (transaction.type == .transfer ? "" : "−")
        return sign + MoneyText.format(
            minor: transaction.amount.minorUnits,
            currencyCode: transaction.amount.currency.rawValue,
            minorUnitScale: transaction.amount.currency.minorUnitScale
        )
    }

    /// 筛选 + 搜索。搜索同时命中**分类名**与**金额文本**：用户手上的线索往往只有其中之一。
    public static func matches(
        _ transactions: [Transaction],
        filter: TransactionListFilter,
        query: String,
        categoryNames: [CategoryID: String],
        merchantNames: [MerchantID: String] = [:]
    ) -> [Transaction] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        return transactions.filter { transaction in
            switch filter {
            case .all: break
            case .expense: if transaction.type != .expense { return false }
            case .income: if transaction.type != .income { return false }
            case .transfer: if transaction.type != .transfer { return false }
            }
            guard !trimmed.isEmpty else { return true }
            let label = label(for: transaction, categoryNames: categoryNames, merchantNames: merchantNames)
            if label.localizedCaseInsensitiveContains(trimmed) { return true }
            // 查询里连数字都没有时，不必算金额文本——那是每笔一次字符串分配，
            // 2 万笔下就是可以感知的卡顿（实测）。
            guard trimmed.contains(where: { $0.isNumber }) else { return false }
            return amountText(transaction).contains(trimmed)
        }
    }

    /// 按天分组（新到旧）。**空桶不保留**：列表只展示有账目的日子。
    public static func groups(
        _ transactions: [Transaction],
        calendar: Calendar = .current,
        categoryNames: [CategoryID: String] = [:],
        merchantNames: [MerchantID: String] = [:]
    ) -> [TransactionDayGroup] {
        guard !transactions.isEmpty else { return [] }
        var buckets: [Date: [Transaction]] = [:]
        for transaction in transactions {
            buckets[calendar.startOfDay(for: transaction.occurredAt), default: []].append(transaction)
        }
        return buckets.keys.sorted(by: >).map { day in
            let items = (buckets[day] ?? []).sorted { $0.occurredAt > $1.occurredAt }
            let expense = items
                .filter { $0.type == .expense && $0.countsTowardTotals }
                .reduce(Int64(0)) { $0 + $1.amount.minorUnits }
            return TransactionDayGroup(day: day, transactions: items, dayExpenseMinor: expense)
        }
        // 注：categoryNames / merchantNames 预留给未来"按分类排序"等需求，
        // 当前排序只依赖时间；保留参数是为了不破坏调用方签名。
    }

    /// 筛选后的支出合计（退款冲减、排除转账与被冲销的记录）。
    ///
    /// **与首页/分析页同一口径**（`settledMinor`）：同币种取原额；外币取写入时快照汇率
    /// 折算后的入账额（已校正优先）；外币无快照 → 排除（Fail Closed，不编数）。
    /// 修前这里只把 `amount.currency == CNY` 的行加起来——外币交易直接从合计里消失，
    /// 列表上明明写着「−JPY 500」，合计却当作没发生；首页已经折算成 ¥38.21，
    /// 两个页面同一笔账给出两个数。
    public static func expenseTotal(_ transactions: [Transaction], currency: CurrencyCode = .cny) -> Int64 {
        let gross = transactions
            .filter(\.countsTowardTotals)
            .reduce(Int64(0)) { sum, transaction in
                guard let settled = settledMinor(for: transaction, base: currency) else { return sum }
                switch transaction.type {
                case .expense: return sum + settled
                case .refund: return sum - settled
                case .income, .transfer, .adjustment: return sum
                }
            }
        return max(0, gross)
    }
}

public extension TransactionListBuilder {
    /// 补记时返回一个显眼的标签（如「补记 10/13」）；日期是今天或没有日期时返回 nil。
    ///
    /// 为什么要单独一个函数：确认卡的副标题里本来就有日期，但
    /// **"今天"和"昨天"看起来一样**，用户扫一眼不会注意。
    /// 而"忘的账记成了今天"会让**月度统计串期**——那是当时看不见、月底才会发现的错。
    ///
    /// - Parameter calendar: 注入而不是用 `.current`，这样"今天/昨天"的判定可测。
    static func backfillLabel(
        for date: Date?, now: Date, calendar: Calendar, formatter: DateFormatter
    ) -> String? {
        guard let date, !calendar.isDate(date, inSameDayAs: now) else { return nil }
        return "补记 \(formatter.string(from: date))"
    }
}
