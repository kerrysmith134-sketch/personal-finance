import Foundation
import YuzhangAI
import YuzhangDomain
import YuzhangFinance
import YuzhangShared

// 小票 → 分类拆分（组装层）。
//
// 把三件事接起来，并**守住那条硬规则**：
//   `ReceiptOCR.lineItems`（结构） → `ReceiptItemCategorizer`（语义） → `CategorySplitRule`（合计校验）
//
// 呈现（用户已定）：**单一分类 + 可展开明细**——
// 列表里是「购物」，展开是「服饰 ¥42.30 / 餐饮 ¥56.80 / 日用 ¥29.50」。

public enum ReceiptSplitsBuilder {
    /// 组装结果。
    public struct Outcome: Sendable, Equatable {
        /// 拆分（空 = 不拆，退回单一分类）。
        public let splits: [CategorySplit]
        /// 建议作为 `transactions.category_id` 的**单一分类名**（= 金额最大的一份）。
        ///
        /// 为什么取最大的一份而不是"购物"：用户例子「分类就是购物，明细就是衣服、食品」
        /// 是以"这张票主要是购物"为前提的；但如果一张票里日用占绝大多数，
        /// 把主分类写成"购物"反而是错的。取最大的那一份是最不需要解释的规则。
        public let primaryCategoryName: String?
        /// 是否**因为合计对不上而放弃了拆分**（界面要能如实说"明细没读准，先按单一分类记"）。
        public let abandonedBecauseTotalMismatch: Bool
        /// 明细条数（界面显示"展开 N 条"）。
        public let itemCount: Int

        public init(
            splits: [CategorySplit], primaryCategoryName: String?,
            abandonedBecauseTotalMismatch: Bool, itemCount: Int
        ) {
            self.splits = splits
            self.primaryCategoryName = primaryCategoryName
            self.abandonedBecauseTotalMismatch = abandonedBecauseTotalMismatch
            self.itemCount = itemCount
        }

        public static let none = Outcome(
            splits: [], primaryCategoryName: nil,
            abandonedBecauseTotalMismatch: false, itemCount: 0
        )
    }

    /// 从 OCR 逐行文本组装拆分。
    ///
    /// - Parameters:
    ///   - lines: `ReceiptOCR.Result.lines`
    ///   - totalMinor: 已识别出的**交易金额**（拆分合计必须等于它）
    ///   - isRetail: 是否零售票（餐饮票**不拆**，见下）
    ///   - categories: 现有分类（喂给模型，让它优先复用）
    ///   - categoryIDsByName: 分类名 → `CategoryID`（用字典而不是闭包：
    ///     闭包要跨并发边界传递，Swift 6 会要求它 Sendable；字典天然是，且这里本来就只需要查表）
    ///   - gateway: LLM（nil 时只用商品词典，离线可用）
    public static func build(
        lines: [String],
        totalMinor: Int64,
        isRetail: Bool,
        categories: [CategoryOption],
        categoryIDsByName: [String: CategoryID],
        fallbackCategoryName: String,
        gateway: (any LLMGateway)?,
        llmItems: [ReceiptLineItem] = []
    ) async -> Outcome {
        // **餐饮票不拆**：吃一顿饭"吃了什么菜"对分类归集没有意义（都是餐饮）。
        // 这正好落实了票种该起的作用——此前 `ReceiptKind` 判了却完全不驱动行为。
        guard isRetail else { return .none }
        guard totalMinor > 0 else { return .none }

        // 确定性解析优先；**它没读出行项时用 LLM 判读的行项兜底**。
        //
        // 为什么不是"删掉 LLM 行项省 token"：两条链路的能力不同——
        // 确定性解析认版式（稳、免费、可核对），LLM 认语义（能处理没见过的排版）。
        // 互补比二选一更有价值；此前 LLM 行项被算出来（含逐项过防火墙）却**无人消费**。
        //
        // 类型不同（`ReceiptOCR.LineItem` 的金额**非可选**——它只在确定读到数时才成行项；
        // `ReceiptLineItem` 允许 nil 表示"名字读出来了但金额对不上"），
        // 所以兜底时只收下**有金额**的那些：没金额的行项无法参与"合计必须等于总额"的校验。
        let deterministicItems = ReceiptOCR.lineItems(in: lines)
        let fallbackFromLLM: [ReceiptOCR.LineItem] = llmItems.compactMap { item in
            guard let minor = item.amountMinor, minor > 0 else { return nil }
            return ReceiptOCR.LineItem(
                name: item.name, amountMinor: minor, rawLine: item.sourceLine ?? item.name
            )
        }
        let items = deterministicItems.isEmpty ? fallbackFromLLM : deterministicItems
        guard !items.isEmpty else { return .none }

        let assigned = await ReceiptItemCategorizer.assign(
            items: items,
            categories: categories,
            fallbackCategory: fallbackCategoryName,
            gateway: gateway,
            resolveCategoryName: { name in
                // 只接受**已存在**的分类：模型给的新名字不在这里临时建库
                // （建库要有用户的动作，且小票分类不值得为它悄悄改分类体系）。
                categories.first { $0.name == name }?.name
            }
        )
        guard !assigned.isEmpty else { return .none }

        let splits = CategorySplitRule.aggregate(
            items: assigned.map { (name: $0.name, amountMinor: $0.amountMinor, categoryName: $0.categoryName) },
            transactionTotalMinor: totalMinor,
            resolve: { categoryIDsByName[$0] }
        )
        // aggregate 返回空 = 明细合计与总额差得太远（条目没读对）→ 放弃拆分。
        // 这是**有意的保守**：宁可不拆，也不写一份和账本总额对不上的分配。
        guard !splits.isEmpty else {
            return Outcome(
                splits: [], primaryCategoryName: nil,
                abandonedBecauseTotalMismatch: true, itemCount: items.count
            )
        }
        // 主分类名 = 金额最大那一份**归集时用的分类名**（不依赖 ID 反查，避免多一层映射）
        let primaryName = assigned
            .reduce(into: [String: Int64]()) { $0[$1.categoryName] = SafeInt64.adding($0[$1.categoryName] ?? 0, $1.amountMinor) }
            .max { $0.value < $1.value }?.key
        return Outcome(
            splits: splits, primaryCategoryName: primaryName,
            abandonedBecauseTotalMismatch: false, itemCount: items.count
        )
    }
}
