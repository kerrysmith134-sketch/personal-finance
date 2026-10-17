import Foundation
import YuzhangAI
import YuzhangDomain
import YuzhangFinance
import YuzhangShared

// 小票条目 → 分类（阶段 3）。
//
// 用户需求原话：*"购物小票是对应不同分类的，比如零食、饮料这些食品类，
// 还会买杂物比如锅碗瓢盆、油盐酱醋、买菜，这些是要分类归集的。"*
//
// 分工沿用 D37：**规则管结构，语义交模型**。具体到这里：
//   1. **第一遍（确定性）**：`GroceryItems` 商品词典直接命中。薯片→餐饮、酱油→日用。
//      绝大多数超市品名能在这里定下来，**不必叫模型**（省钱、离线可用、可解释）。
//   2. **第二遍（语义）**：词典没命中的品名一次性交给 LLM 批量判（"黑人牙膏"、"XX 牌抽纸"）。
//      一次调用判完所有剩余条目，不是一个条目一次调用。
//   3. 两遍都失败的 → 落「其他」（**必须落**，否则合计对不上）。

public enum ReceiptItemCategorizer {
    /// 一条归集结果。
    public struct AssignedItem: Sendable, Equatable {
        public let name: String
        public let amountMinor: Int64
        public let categoryName: String
    }

    /// LLM 批量判分类的**请求载荷**。
    ///
    /// 为什么单独定义而不是复用 `LLMExtractionResponse`：这里的任务是"N 个品名 → N 个分类"，
    /// 与"一句话 → 一笔交易"的形状不同。硬塞进同一个 schema 会让两边都变模糊
    /// （而且要冒"模型顺手编个金额"的风险，哪怕我们不读那个字段）。
    public struct BatchCategoryResponse: Codable, Sendable {
        public struct Assignment: Codable, Sendable {
            /// 品名（回传，用于对齐——**不靠顺序**对齐，顺序在模型输出里不可靠）
            public let item: String
            public let category: String
            public init(item: String, category: String) {
                self.item = item
                self.category = category
            }
        }
        public let assignments: [Assignment]?
        public init(assignments: [Assignment]?) { self.assignments = assignments }
    }

    public static let promptVersion = "receipt-items-v1"

    /// 归集条目。`gateway` 为 nil 时只用词典（离线/未开 AI 也能用，INV-18）。
    public static func assign(
        items: [ReceiptOCR.LineItem],
        categories: [CategoryOption],
        fallbackCategory: String,
        gateway: (any LLMGateway)?,
        resolveCategoryName: (String) -> String?
    ) async -> [AssignedItem] {
        guard !items.isEmpty else { return [] }

        // —— 第一遍：商品词典（确定性） ——
        var resolved: [AssignedItem] = []
        var unresolved: [ReceiptOCR.LineItem] = []
        for item in items {
            if let category = GroceryItems.category(forItem: item.name) {
                resolved.append(AssignedItem(name: item.name, amountMinor: item.amountMinor, categoryName: category))
            } else {
                unresolved.append(item)
            }
        }

        // —— 第二遍：LLM 批量判（只判剩下的） ——
        if !unresolved.isEmpty, let gateway {
            let menu = categories
                .filter { $0.kind != "income" }   // 收入分类不该出现在购物小票里
                .sorted { $0.usageCount > $1.usageCount }
                .map(\.name)
            let request = StructuredLLMRequest<BatchCategoryResponse>(
                promptVersion: promptVersion,
                schemaVersion: "receipt-items-1",
                systemPrompt: systemPrompt(categories: menu),
                userContent: unresolved.map(\.name).joined(separator: "\n"),
                model: ModelDescriptor(provider: "receipt", model: "router", version: nil),
                maxTokens: 700
            )
            if let response = try? await gateway.generate(request: request),
               let assignments = response.assignments {
                // **按品名对齐，不按顺序**（模型输出顺序不可靠）
                var byName: [String: String] = [:]
                for assignment in assignments {
                    byName[normalize(assignment.item)] = assignment.category
                }
                var stillUnresolved: [ReceiptOCR.LineItem] = []
                for item in unresolved {
                    if let raw = byName[normalize(item.name)],
                       let matched = resolveCategoryName(raw) {
                        resolved.append(AssignedItem(name: item.name, amountMinor: item.amountMinor, categoryName: matched))
                    } else {
                        stillUnresolved.append(item)
                    }
                }
                unresolved = stillUnresolved
            }
        }

        // —— 兜底：必须落，否则明细合计对不上交易金额 ——
        for item in unresolved {
            resolved.append(AssignedItem(name: item.name, amountMinor: item.amountMinor, categoryName: fallbackCategory))
        }
        return resolved
    }

    static func normalize(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "　", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func systemPrompt(categories: [String]) -> String {
        let menu = categories.isEmpty ? "（无）" : categories.joined(separator: "、")
        return """
        你在把购物小票上的**商品逐个归类**。输入是一行一个商品名，输出 JSON：
        {"assignments": [{"item": "原样的商品名", "category": "分类名"}]}

        规则：
        1. **每个商品都要有一条**，`item` 必须与输入那一行**逐字一致**（不要改写、不要翻译、不要加空格）。
        2. **优先从下面这份已有分类里选**：\(menu)
        3. 确实没有合适的，才给一个新分类名（4 字以内名词性类目）。
        4. 判断依据是**这东西是干什么用的**，不是字面：
           · 锅碗瓢盆、油盐酱醋、洗洁精、纸巾 → 日用
           · 买菜（蔬菜/肉/蛋/水果）→ 购物
           · 零食、饮料、酒水（买回家的，不是当下吃的一顿饭）→ 餐饮
           · 衣服鞋帽包 → 服饰
        5. 只输出 JSON，不要解释、不要 Markdown。
        """
    }
}
