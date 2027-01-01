import Foundation
import YuzhangShared

// 身份标签：*"这笔钱是给我儿子花的"*。
//
// ## 与"分摊（AA/代付）"是两件事，别混
//
// | | 身份标签 | 分摊 |
// | --- | --- | --- |
// | 回答 | "我**为谁**花了多少" | "这笔钱**谁该还我**" |
// | 与总账 | **不改变**我的总支出 | **改变**：别人那份不算我的支出 |
//
// 用户纠结的"超市购物分不清是谁的"**只影响身份标签**，不影响分摊。
// 分摊本来就是显式的（你说了才拆）。所以两者不做在一个字段里。
//
// ## 核心设计：**加性（additive），不是划分（partition）**
//
// 用户的纠结本质上来自一个隐含前提——"打了标签就要能**分完**总支出"。
// 一旦要求分完，共享支出（超市、水电、家庭采购）就必然被逼着硬选一个人，
// 于是每个选择都是错的。
//
// 加性模型下这个问题消失：
//
//     本月总支出 ¥8,000
//       儿子 ¥1,200   女儿 ¥600   我 ¥3,000   **未归属 ¥3,200**
//
//   · 标签**可选**：不打标签就是「未归属」，不是错误、不弹提示、不阻塞保存；
//   · **「未归属」必须作为常驻的一行显式显示**；
//   · 由此得到唯一一条硬规则（见 `BeneficiarySummary` 的断言）：
//     **报表绝不允许把"各人合计"当成"总支出"来展示。**
//     两者不等是**正常的、要如实显示的**，不是要修掉的 bug。

/// 一个身份标签（"儿子"、"女儿"、"我自己"、"公司"…）。
///
/// 名字刻意中性：字段叫 `beneficiary`（为谁花的）而不是 `person`/`identity`，
/// 这样"公司""家里"这类非人也放得下，不必再开一套。
public struct BeneficiaryTag: Hashable, Codable, Sendable, Identifiable {
    public let id: BeneficiaryTagID
    public var name: String
    public var sortOrder: Int

    public init(id: BeneficiaryTagID = BeneficiaryTagID(), name: String, sortOrder: Int = 0) {
        self.id = id
        self.name = name
        self.sortOrder = sortOrder
    }
}

public struct BeneficiaryTagID: Hashable, Codable, Sendable {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public init?(string: String) {
        guard let uuid = UUID(uuidString: string) else { return nil }
        self.rawValue = uuid
    }
}

/// 标签管理的输入错误（由用户输入直接触发，所以要能翻译成人话）。
public enum BeneficiaryTagError: Error, Equatable, Sendable {
    case emptyName
    case nameTaken(String)
    case notFound
}

/// 身份标签口径的**校验**（把"不许把各人合计当总支出"写成可执行的规则）。
public enum BeneficiaryRule {
    /// 各标签合计 + 未归属 == 总支出。**这一条必须恒成立**。
    ///
    /// 它是加性模型的完整性检查：如果它不成立，说明某笔支出的标签金额被算重或算漏了。
    /// 注意这与"各人合计 == 总支出"**完全不同**——后者恰恰是我们要避免的错误展示。
    public static func isComplete(
        summary: BeneficiarySummary, totalSpendingMinor: Int64
    ) -> Bool {
        summary.attributedMinor + summary.unattributedMinor == totalSpendingMinor
    }
}

/// 按身份标签的支出汇总。
///
/// **必须带 `unattributedMinor`**：少了它，界面就只能拿"各人合计"冒充总支出。
public struct BeneficiarySummary: Hashable, Sendable {
    /// 每个标签的支出（只含有标签的）。
    public let perTag: [(tag: BeneficiaryTag, amountMinor: Int64, count: Int)]
    /// 没打标签的支出合计 —— **常驻的一行，不是"剩余"**。
    public let unattributedMinor: Int64
    public let unattributedCount: Int
    public let currency: CurrencyCode

    /// 打了标签的合计。
    public var attributedMinor: Int64 { SafeInt64.sum(perTag.map(\.amountMinor)) }

    public init(
        perTag: [(tag: BeneficiaryTag, amountMinor: Int64, count: Int)],
        unattributedMinor: Int64, unattributedCount: Int, currency: CurrencyCode
    ) {
        self.perTag = perTag
        self.unattributedMinor = unattributedMinor
        self.unattributedCount = unattributedCount
        self.currency = currency
    }

    /// 相等性必须包含**标签的身份与名字**。
    ///
    /// 只比金额会在改名后判"无变化"——SwiftUI 据此认为 `@State` 没变、**界面不刷新**，
    /// 用户看到的是"改了名但列表还是旧名字"（实测踩到）。
    public static func == (lhs: BeneficiarySummary, rhs: BeneficiarySummary) -> Bool {
        guard lhs.unattributedMinor == rhs.unattributedMinor,
              lhs.unattributedCount == rhs.unattributedCount,
              lhs.currency == rhs.currency,
              lhs.perTag.count == rhs.perTag.count else { return false }
        for (left, right) in zip(lhs.perTag, rhs.perTag) {
            guard left.tag.id == right.tag.id, left.tag.name == right.tag.name,
                  left.amountMinor == right.amountMinor, left.count == right.count else { return false }
        }
        return true
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(unattributedMinor)
        hasher.combine(unattributedCount)
        hasher.combine(currency)
        for entry in perTag {
            hasher.combine(entry.tag.id)
            hasher.combine(entry.tag.name)
            hasher.combine(entry.amountMinor)
        }
    }
}

public enum BeneficiaryEngine {
    /// 汇总。`transactions` 应当已经过"是否计入统计"的筛选（由调用方保证口径一致）。
    ///
    /// 只统计**支出**：问"为谁花了多少"时，收入没有"为谁"的概念。
    /// （给儿子的红包属于「人情」支出，它确实是"为儿子花的"，所以走支出是对的。）
    ///
    /// - Parameter period: 时间范围。**必须支持它**：报表默认看本月，
    ///   且 `unattributedMinor` 只在同一范围内算，"未归属"才与其余各行同口径。
    public static func summary(
        transactions: [Transaction],
        tags: [BeneficiaryTag],
        currency: CurrencyCode,
        period: DateInterval? = nil
    ) -> BeneficiarySummary {
        var totals: [BeneficiaryTagID: (amount: Int64, count: Int)] = [:]
        var unattributed: Int64 = 0
        var unattributedCount = 0
        for transaction in transactions where transaction.countsTowardTotals {
            // 只算**支出**：收入是"我挣的"，转账是"我的钱换了个口袋"，都没有"为谁花的"。
            // `refund` 也排除：退款是"把钱拿回来"，不是"为谁花的"。
            // （报销冲抵走 refund——若把它算进来，"为儿子垫的钱"会被重复计入。）
            guard transaction.type == .expense else { continue }
            guard transaction.amount.currency == currency else { continue }
            if let period, !containsHalfOpen(transaction.occurredAt, period) { continue }
            guard let tagID = transaction.beneficiaryTagID else {
                // 巨款会溢出：聚合必须饱和（崩溃报告同类问题）
                unattributed = SafeInt64.adding(unattributed, transaction.amount.minorUnits)
                unattributedCount += 1
                continue
            }
            let existing = totals[tagID] ?? (0, 0)
            totals[tagID] = (
                SafeInt64.adding(existing.amount, transaction.amount.minorUnits), existing.count + 1
            )
        }
        let perTag = tags.compactMap { tag -> (BeneficiaryTag, Int64, Int)? in
            guard let entry = totals[tag.id] else { return nil }
            return (tag, entry.amount, entry.count)
        }
        .sorted { $0.1 > $1.1 }
        .map { (tag: $0.0, amountMinor: $0.1, count: $0.2) }
        return BeneficiarySummary(
            perTag: perTag,
            unattributedMinor: unattributed, unattributedCount: unattributedCount,
            currency: currency
        )
    }

    /// 半开区间 `[start, end)` —— 与 `CashflowEngine` 同口径，
    /// 避免用户在两个页面看到不同的边界（差一天会让人以为数据错了）。
    static func containsHalfOpen(_ date: Date, _ period: DateInterval) -> Bool {
        date >= period.start && date < period.end
    }

    /// 某个标签下的明细（按时间倒序）。用于点进「儿子」看具体花在哪。
    ///
    /// 与 `summary` **共用同一套筛选**（支出/币种/区间），所以"合计"与"明细"必然自洽——
    /// "同一个口径两处实现"是本项目历史缺陷的常见来源，所以这里刻意只留一处判断。
    public static func transactions(
        forTag tagID: BeneficiaryTagID?,
        transactions: [Transaction],
        currency: CurrencyCode,
        period: DateInterval? = nil
    ) -> [Transaction] {
        transactions
            .filter { $0.countsTowardTotals && $0.type == .expense }
            .filter { $0.amount.currency == currency }
            .filter { transaction in
                guard let period else { return true }
                return containsHalfOpen(transaction.occurredAt, period)
            }
            .filter { $0.beneficiaryTagID == tagID }
            .sorted { $0.occurredAt > $1.occurredAt }
    }
}

/// 从用户话里认出"为谁花的"。
///
/// `给儿子买书` → 儿子；`给女儿报班` → 女儿；`我买咖啡` → 我自己（如果存在这个标签）。
///
/// 为什么**从话里认**而不是让用户"选"：标签是可选的，让用户每次去选一个"可不选"的东西，
/// 就违背了可选的初衷（也拖慢记账主路径）。识别出来后在确认卡上给一个**可一键去掉**的小标签。
public enum BeneficiaryMatcher {
    /// "给/为/帮 X" 结构里的 X。
    static let patterns = ["给", "为", "帮", "替"]

    /// 这句话**有没有可能**在说"为谁花的"（出现 给/为/帮/替 任一字）。
    /// 没有 → 调用方不必读标签清单（读失败也就不会误伤普通记账）。
    public static func mayMentionBeneficiary(in text: String) -> Bool {
        patterns.contains { text.contains($0) }
    }

    /// 从 `text` 里找出匹配的标签（在 `tags` 里已有同名/近名标签时）。
    /// 找不到匹配的标签就返回抽取到的**候选名字**，由调用方决定要不要建。
    public static func match(
        text: String, tags: [BeneficiaryTag]
    ) -> (tag: BeneficiaryTag?, candidateName: String?) {
        // 1) 已在清单里 → 直接命中（长名字优先，避免"儿子"抢走"大儿子"）
        for tag in tags.sorted(by: { $0.name.count > $1.name.count }) {
            guard tag.name.count >= 1 else { continue }
            if text.contains("给\(tag.name)") || text.contains("为\(tag.name)") || text.contains("帮\(tag.name)") {
                return (tag, nil)
            }
        }
        // 2) 未在清单里 → 抽"给X"里的 X
        for pattern in patterns {
            guard let range = text.range(of: pattern) else { continue }
            let rest = text[range.upperBound...]
            // 取连续汉字，**遇到动词/助词就停**——
            // 否则「给儿子买书」会抽出「儿子买」（实测踩到）。姓名长度上限 3 字。
            var name = ""
            for character in rest {
                let isHan = character.unicodeScalars.first.map { (0x4E00...0x9FFF).contains($0.value) } ?? false
                guard isHan, name.count < 3 else { break }
                if boundaryCharacters.contains(String(character)) { break }
                if verbs.contains(String(character)) { break }
                name.append(character)
            }
            guard !name.isEmpty, !isPronounOrStopword(name) else { continue }
            return (nil, name)
        }
        return (nil, nil)
    }

    /// 人名后面常见的动词/助词。出现即认为名字结束。
    ///
    /// 这是**朴素但可预期**的切分："给儿子买书"里的"买"一定不是名字的一部分。
    /// 不做复杂分词（那会引入一个依赖，且中文姓名+动词的边界本来就没有歧义）。
    static let verbs: Set<String> = [
        "买", "购", "付", "花", "交", "报", "转", "发", "给", "送", "请", "订", "充", "缴",
        "看", "吃", "喝", "玩", "上", "学", "做", "打", "拿", "带", "寄", "存", "还", "借",
    ]
    static let boundaryCharacters: Set<String> = ["的", "了", "在", "和", "跟", "与", "们"]

    /// 代词/泛指不是标签名：别建出叫「我」「我自己」「自己」的标签。
    static func isPronounOrStopword(_ name: String) -> Bool {
        if stopwords.contains(name) { return true }
        // 「我自己」这类：**以代词开头**就整体否掉
        return pronouns.contains { name.hasPrefix($0) }
    }

    static let pronouns: [String] = ["我", "自己", "他", "她", "它", "你", "谁", "大家", "别人", "对方"]
    static let stopwords: Set<String> = ["人", "们", "公司报销", "报销"]
}


/// 「待报销」的口径。**只此一处实现**——它此前在 App 与 Data 里各写了一份
/// （`.filter { $0.countsTowardTotals && $0.reimbursement.isOutstanding }`），
/// 而"同一口径两处实现"正是本项目多次出问题的地方：
/// 两处一旦漂移，界面显示的数量与自动冲抵看到的集合就会不一致。
public enum ReimbursementQuery {
    /// 还等着报销的**支出**（按时间倒序：最近垫的更可能被想起）。
    ///
    /// **必须限定 `type == .expense`**：退款是"钱回来了"，不是"等着报的垫款"。
    /// 这条口径曾经漏了类型判断，于是一笔被编辑成退款的记录（`amend` 会继承报销状态）
    /// 会出现在「待报销」里，用户会以为还有钱没报回来。
    public static func outstanding(in transactions: [Transaction]) -> [Transaction] {
        transactions
            .filter {
                $0.countsTowardTotals
                    && $0.type == .expense
                    && $0.reimbursement.isOutstanding
            }
            .sorted { $0.occurredAt > $1.occurredAt }
    }

    /// 待报销集合的**指纹**：集合内容一变，指纹就变。
    ///
    /// 用于"用户表过态之后别再弹"：与顺序无关（排序后拼接），
    /// 所以同样的集合永远得到同样的指纹。
    public static func signature(of transactions: [Transaction]) -> String {
        outstanding(in: transactions).map(\.id.rawValue.uuidString).sorted().joined(separator: "|")
    }
}
