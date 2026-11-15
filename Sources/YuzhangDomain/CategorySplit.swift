import Foundation
import YuzhangShared

// 分类拆分（阶段 3）：**一笔支付 × 多个分类**。
//
// 用户需求原话：*"购物小票是对应不同分类的，比如零食、饮料这些食品类，
// 还会买杂物比如锅碗瓢盆、油盐酱醋、买菜，这些是要分类归集的。"*
//
// 为什么不是"拆成 N 笔交易"：账本语义上这是一笔**支付**（一个总额、一次扣款）。
// 拆成 N 笔会和银行流水对不上，也让"这笔在哪"变得难找。
// 所以：**交易仍是那一笔，分类明细作为"分配"挂在它下面。**
//
// 呈现方式（用户已定）：**单一分类 + 可展开明细**——
// 列表里看到的是「购物」，展开才看到「服饰 ¥42.30 / 餐饮 ¥56.80 / 日用 ¥29.50」。
//
// 类比：`transaction.category_id` 是"这笔算哪一类"，splits 是"这笔**里面**各占多少"。
// 与"预算不是真值、账本才是"同一个精神：账本记事实，分配只是解释。

/// 一条分类分配：某个分类在这笔里占多少钱。
public struct CategorySplit: Hashable, Codable, Sendable {
    public let categoryID: CategoryID
    public let amountMinor: Int64
    /// 这一份包含哪些商品（可空：用户手动拆分时不必逐条）。
    public var itemNames: [String]

    public init(categoryID: CategoryID, amountMinor: Int64, itemNames: [String] = []) {
        self.categoryID = categoryID
        self.amountMinor = amountMinor
        self.itemNames = itemNames
    }
}

/// 拆分规则（**这是本模块唯一需要严格保证的东西**）。
public enum CategorySplitRule {
    /// 允许的舍入容差：1 分。
    ///
    /// 为什么要容差而不是要求严格相等：把总额按比例分到 3 个分类时，
    /// 每个都四舍五入后合计可能差 1 分（¥100 ÷ 3）。这是**算术的必然**，
    /// 不是数据错误——所以容差 1 分，并把这个尾差**吸收到最大的一份**上，
    /// 而不是把整笔拆分判为无效（那会让用户莫名看到"拆分失败"）。
    public static let toleranceMinor: Int64 = 1

    /// 拆分是否可用：**合计必须等于交易金额**（容差内）。
    ///
    /// 用户对"账目可信"的底线就在这里：如果明细合计与交易金额不等，
    /// 那么"分类报表"和"账本总额"从此就是两套数字，用户会发现对不上，然后不再信任何一边。
    /// 所以拿不准时**宁可不拆**（保留单一分类），也不写一份对不上的分配。
    public static func isConsistent(splits: [CategorySplit], transactionTotalMinor: Int64) -> Bool {
        guard !splits.isEmpty else { return false }
        guard splits.allSatisfy({ $0.amountMinor > 0 }) else { return false }
        let sum = SafeInt64.sum(splits.map(\.amountMinor))
        // abs(sum - total) 本身可溢出、abs(Int64.min) 还会 trap → 用安全差幅
        return SafeInt64.differenceMagnitude(sum, transactionTotalMinor) <= UInt64(toleranceMinor)
    }

    /// 把舍入尾差吸收掉，使合计**精确**等于交易金额。
    ///
    /// 只调整**最大的一份**：它对尾差最不敏感（±1 分不会改变"这笔主要花在什么上"）。
    /// 调整后仍不符合规则（差额超过容差）就返回原样，交由 `isConsistent` 判否。
    public static func balancingResidual(
        splits: [CategorySplit], transactionTotalMinor: Int64
    ) -> [CategorySplit] {
        guard let largestIndex = splits.indices.max(by: { splits[$0].amountMinor < splits[$1].amountMinor })
        else { return splits }
        let sum = SafeInt64.sum(splits.map(\.amountMinor))
        let residual = SafeInt64.subtracting(transactionTotalMinor, sum)
        guard residual != 0,
              SafeInt64.differenceMagnitude(residual, 0) <= UInt64(toleranceMinor) else { return splits }
        var adjusted = splits
        let corrected = SafeInt64.adding(adjusted[largestIndex].amountMinor, residual)
        // 不许把最大的一份调成 0 或负数（那说明输入本身已经不合理）
        guard corrected > 0 else { return splits }
        adjusted[largestIndex] = CategorySplit(
            categoryID: adjusted[largestIndex].categoryID,
            amountMinor: corrected,
            itemNames: adjusted[largestIndex].itemNames
        )
        return adjusted
    }

    /// 把"逐条商品"归并成"按分类的分配"。
    ///
    /// - Parameters:
    ///   - items: 每条的（品名，金额，分类名）
    ///   - resolve: 分类名 → `CategoryID`（由调用方提供，因为它要知道现有分类）
    /// - Returns: 按分类归并后的分配；**同分类会合并，且品名会带过去**（明细要能展开看）。
    public static func aggregate(
        items: [(name: String, amountMinor: Int64, categoryName: String)],
        transactionTotalMinor: Int64,
        resolve: (String) -> CategoryID?
    ) -> [CategorySplit] {
        var totals: [CategoryID: Int64] = [:]
        var names: [CategoryID: [String]] = [:]
        var order: [CategoryID] = []
        for item in items {
            guard let categoryID = resolve(item.categoryName) else { continue }
            if totals[categoryID] == nil { order.append(categoryID) }
            totals[categoryID, default: 0] += item.amountMinor
            if !item.name.isEmpty, !(names[categoryID]?.contains(item.name) ?? false) {
                names[categoryID, default: []].append(item.name)
            }
        }
        guard !order.isEmpty else { return [] }

        var splits = order.map { categoryID in
            CategorySplit(
                categoryID: categoryID,
                amountMinor: totals[categoryID] ?? 0,
                itemNames: names[categoryID] ?? []
            )
        }
        // 条目合计与交易金额的差额（优惠券/未识别条目/脚注）→ 归到最大的一份，
        // 保证"合计 == 交易金额"这条硬规则成立；差额过大则整笔不拆（返回空）。
        let sum = SafeInt64.sum(splits.map(\.amountMinor))
        let gap = SafeInt64.subtracting(transactionTotalMinor, sum)
        if gap != 0 {
            guard let largestIndex = splits.indices.max(by: { splits[$0].amountMinor < splits[$1].amountMinor }),
                  SafeInt64.adding(splits[largestIndex].amountMinor, gap) > 0,
                  // 差额超过总额的一半说明条目根本没读对，别硬凑（差幅用安全实现）
                  SafeInt64.differenceMagnitude(gap, 0) <= UInt64(max(SafeInt64.subtracting(transactionTotalMinor, transactionTotalMinor / 2), 100))
            else { return [] }
            splits[largestIndex] = CategorySplit(
                categoryID: splits[largestIndex].categoryID,
                amountMinor: splits[largestIndex].amountMinor + gap,
                itemNames: splits[largestIndex].itemNames
            )
        }
        return splits
    }
}
