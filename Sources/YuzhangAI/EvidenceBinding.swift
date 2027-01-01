import Foundation
import YuzhangShared

// 结构化证据绑定（审计 P2-1「数字防火墙还不够精确」）。
//
// 数字防火墙只保证"答案里的数字来自工具输出"（集合级）。它拦不住**语义归属错**：
// 工具同时给出收入 20,000 与支出 15,000，模型把两个数字的含义说反——两个数都在集合里，
// 照样放行（槽位渲染只保证值对，不保证模型把槽位放进了对的说法里）。
//
// 本文件给每个槽位补一张「证据卡」（Claim）：值 / 币种 / 单位 / 指标类型 / 来源工具 /
// 来源字段 / 账本版本 / 计算口径。然后做**语义一致性检查**：
//   · 渲染后的每个金额/数值，看它紧邻的语义标签（"收入 / 支出 / 余额 / 预算 …"）；
//   · 标签与 Claim 的指标类型冲突（说成收入的钱其实是支出）→ 拒绝（Fail Closed）。
// 检查只认**确定性关键词表**，不调模型、不猜——它宁可退回确定性回答，也不把说反的话放出去。

// MARK: - Claim

public enum ClaimMetricType: String, Codable, Hashable, Sendable, CaseIterable {
    case income
    case expense
    case net          // 结余 / 净现金流
    case balance      // 现金 / 余额 / 最低点 / 期末
    case netWorth     // 净资产 / 资产
    case liability
    case budget
    case savings      // 储蓄率 / 省下来的
    case rate         // 利率 / 比例
    case count        // 笔数 / 个月
    case days
    case text         // 日期、名称等非财务数值
    case other

    /// 给用户看的中文名（错误信息不能漏英文枚举名）。
    public var title: String {
        switch self {
        case .income: return "收入"
        case .expense: return "支出"
        case .net: return "结余"
        case .balance: return "余额"
        case .netWorth: return "净资产"
        case .liability: return "负债"
        case .budget: return "预算"
        case .savings: return "储蓄 / 省下的钱"
        case .rate: return "比例 / 利率"
        case .count: return "笔数"
        case .days: return "天数"
        case .text: return "文本"
        case .other: return "其他"
        }
    }

    /// 紧邻这个数值时能支持它身份的**中文标签**（同义组）。
    public var ownLabels: [String] {
        switch self {
        case .income: return ["收入", "到账", "工资", "进账", "入账", "薪水"]
        case .expense: return ["支出", "花费", "花了", "花掉", "消费", "开销", "用掉"]
        case .net: return ["结余", "净现金", "净额", "净收入", "净支出", "盈余"]
        case .balance: return ["余额", "现金", "手头", "现有", "账户里", "还剩"]
        case .netWorth: return ["净资产", "资产", "净值"]
        case .liability: return ["负债", "欠款", "欠了", "欠着"]
        case .budget: return ["预算"]
        case .savings: return ["储蓄率", "存下", "省下", "节省"]
        case .rate: return ["利率", "年化", "比例", "占比", "费率"]
        case .count: return ["笔", "次数", "个", "个月"]
        case .days: return ["天", "日"]
        case .text, .other: return []
        }
    }

    /// 与它互斥、不能拿来描述这个数值的类型（*不是*同义组）。
    public var conflictingTypes: [ClaimMetricType] {
        switch self {
        case .income: return [.expense, .net, .balance, .budget]
        case .expense: return [.income, .net, .balance, .budget]
        case .net: return [.income, .expense]
        case .balance: return [.income, .expense, .liability]
        case .netWorth: return [.liability, .income, .expense]
        case .liability: return [.netWorth, .balance, .income]
        case .budget: return [.income, .expense, .balance]
        case .savings: return [.expense, .income]
        case .rate, .count, .days, .text, .other: return []
        }
    }
}

/// 一个数字的完整证据卡（审计点名的九个字段）。
public struct EvidenceClaim: Hashable, Codable, Sendable {
    public let id: String                 // 槽位编号（n3）
    public let value: String              // 原始字面（minor / percent / 整数）
    public let numericValue: Int64?       // 可精确表示时给整数（金额是 minor）
    public let currency: String?          // "CNY"；调用方给不出就是 nil（不编）
    public let unit: String               // minor / percent / count / days / text
    public let metricType: ClaimMetricType
    public let sourceTool: String
    public let sourceField: String        // 工具输出里的 JSON 路径
    public let ledgerVersion: Int64?
    public let calculationTrace: String

    public init(
        id: String, value: String, numericValue: Int64?, currency: String?, unit: String,
        metricType: ClaimMetricType, sourceTool: String, sourceField: String,
        ledgerVersion: Int64?, calculationTrace: String
    ) {
        self.id = id
        self.value = value
        self.numericValue = numericValue
        self.currency = currency
        self.unit = unit
        self.metricType = metricType
        self.sourceTool = sourceTool
        self.sourceField = sourceField
        self.ledgerVersion = ledgerVersion
        self.calculationTrace = calculationTrace
    }

    /// 渲染后出现在答案里的字面（与 AnswerSlotRenderer.renderValue 同口径）。
    public var renderedValue: String {
        if unit == "minor" {
            if let numericValue { return MoneyText.format(minor: numericValue) }
            return value
        }
        return value.hasSuffix(".0") ? String(value.dropLast(2)) : value
    }
}

// MARK: - 绑定器

public enum EvidenceBinder {
    /// 从槽位表生成证据卡。`currency` / `ledgerVersion` 由调用方在知道时给出（不知道就 nil）。
    public static func claims(
        from slots: [String: AgentAnswerSlot], ledgerVersion: Int64?, currency: String? = nil
    ) -> [EvidenceClaim] {
        slots.values
            .sorted { slotOrder($0.id) < slotOrder($1.id) }
            .map { claim(for: $0, ledgerVersion: ledgerVersion, currency: currency) }
    }

    static func slotOrder(_ id: String) -> Int {
        Int(id.dropFirst()) ?? Int.max
    }

    static func claim(for slot: AgentAnswerSlot, ledgerVersion: Int64?, currency: String?) -> EvidenceClaim {
        let parts = splitPath(slot.path)
        let tool = parts.tool
        let field = parts.field
        let leaf = field.split(separator: ".").last.map(String.init) ?? field
        let isString: Bool
        let raw: String
        let numeric: Int64?
        switch slot.rawValue {
        case .text(let text): isString = true; raw = text; numeric = nil
        case .number(let value, let integer): isString = false; raw = value; numeric = integer
        }
        let isMoney = !isString && (leaf == "minor" || leaf.hasSuffix("_minor"))
        let unit: String
        if isString {
            unit = "text"
        } else if isMoney {
            unit = "minor"
        } else if leaf.contains("percent") || leaf.contains("rate") || leaf.hasSuffix("_bps") {
            unit = "percent"
        } else if leaf.contains("days") || leaf == "months" || leaf == "month" {
            unit = "days"
        } else {
            unit = "count"
        }
        // 日期/名称这类文本值不是财务指标：不给指标类型（也就不会被语义检查误伤）
        let metric: ClaimMetricType = isString ? .text : metricType(forLeaf: leaf)
        let trace: String
        if unit == "minor" {
            trace = "\(tool) → \(field)（minor，渲染时 ÷100 记 ¥）"
        } else {
            trace = "\(tool) → \(field)"
        }
        return EvidenceClaim(
            id: slot.id, value: raw, numericValue: numeric, currency: unit == "minor" ? currency : nil,
            unit: unit, metricType: metric, sourceTool: tool, sourceField: field,
            ledgerVersion: ledgerVersion, calculationTrace: trace
        )
    }

    /// 把 `get_cashflow.month_income_minor` 拆成 (tool = get_cashflow, field = month_income_minor)。
    static func splitPath(_ path: String) -> (tool: String, field: String) {
        guard let dot = path.firstIndex(of: ".") else { return (path, "") }
        return (String(path[..<dot]), String(path[path.index(after: dot)...]))
    }

    /// 字段名 → 指标类型（确定性关键词表，顺序即优先级）。
    static func metricType(forLeaf leaf: String) -> ClaimMetricType {
        let key = leaf.lowercased()
        if key.contains("net_worth") || key.contains("networth") { return .netWorth }
        if key.contains("liabilit") { return .liability }
        if key.contains("income") { return .income }
        if key.contains("expense") || key.contains("spending") || key.contains("spent") { return .expense }
        if key.contains("net") { return .net }
        if key.contains("budget") { return .budget }
        if key.contains("savings") || key.contains("saved") { return .savings }
        if key.contains("rate") || key.contains("percent") || key.hasSuffix("_bps") { return .rate }
        if key.contains("liquid") || key.contains("balance") || key.contains("minimum")
            || key.hasPrefix("end_") || key.contains("cash") {
            return .balance
        }
        if key.contains("day") || key == "months" || key == "month" { return .days }
        if key.contains("count") || key.contains("months") { return .count }
        if key.contains("interest") || key.contains("payment") || key.contains("paid") { return .expense }
        return .other
    }
}

// MARK: - 语义一致性检查

public struct ClaimViolation: Hashable, Sendable {
    public let claimID: String
    public let expected: ClaimMetricType
    public let calledAs: ClaimMetricType
    public let context: String
}

public enum ClaimConsistencyChecker {
    /// 找渲染后文本里「数值的身份被说反」的地方。
    ///
    /// 只检查同句内紧邻数值的标签窗口（最近的分句边界之后、最多 10 字）：
    ///   · 窗口里只有**别的互斥类型**的标签 → 冲突；
    ///   · 同一个数值在别处有它自己的标签 → 不算冲突（"收入 ¥500，支出 ¥500" 这种同额场景）。
    public static func violations(in text: String, claims: [EvidenceClaim]) -> [ClaimViolation] {
        var found: [ClaimViolation] = []
        for claim in claims where !claim.metricType.conflictingTypes.isEmpty {
            let rendered = claim.renderedValue
            guard !rendered.isEmpty else { continue }
            var ownSeen = false
            var conflict: (type: ClaimMetricType, context: String)?
            var cursor = text.startIndex
            while let range = text.range(of: rendered, range: cursor..<text.endIndex) {
                cursor = range.upperBound
                let context = labelWindow(before: range.lowerBound, in: text)
                let types = labelTypes(in: context)
                if types.contains(claim.metricType) {
                    ownSeen = true
                } else if conflict == nil {
                    if let other = types.first(where: { claim.metricType.conflictingTypes.contains($0) }) {
                        conflict = (other, context)
                    }
                }
            }
            if let conflict, !ownSeen {
                found.append(ClaimViolation(
                    claimID: claim.id, expected: claim.metricType, calledAs: conflict.type, context: conflict.context
                ))
            }
        }
        return found
    }

    /// 数值**之前**的分句窗口：从最近的分句边界（标点/空白）到数值起点，最多 10 个字。
    static func labelWindow(before start: String.Index, in text: String) -> String {
        let boundaries: Set<Character> = ["，", ",", "。", "；", ";", "：", ":", "、", "！", "!", "？", "?", "\n", "（", "("]
        var i = start
        while i > text.startIndex {
            let prev = text.index(before: i)
            if boundaries.contains(text[prev]) { break }
            i = prev
        }
        let window = String(text[i..<start])
        return String(window.suffix(10))
    }

    static func labelTypes(in window: String) -> [ClaimMetricType] {
        var types: [ClaimMetricType] = []
        for type in ClaimMetricType.allCases where type.ownLabels.contains(where: window.contains) {
            types.append(type)
        }
        return types
    }
}
