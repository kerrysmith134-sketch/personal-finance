import Foundation
import YuzhangDomain
import YuzhangFinance
import YuzhangShared

// TransactionAgent（docs/04 §3，5 个冻结 Agent 之一）：
// 不是让 LLM 生成交易，而是受约束的 Resolution Pipeline。
// LLM 负责**语义判断**（这笔钱算哪一类），规则负责**确定性抽取**（抽取金额/日期/账户/类型）。

// MARK: - 分类语义（LLM 的职责，不是词典的职责）

/// 一个"分类"给模型看的语义卡片。
///
/// 为什么要把它喂给模型：此前 prompt 只说"从用户分类中选"，却**不给清单**——
/// 模型只能猜名字，猜错就落到「其他」。有了清单它才能"优先复用已有分类"。
public struct CategoryOption: Sendable, Equatable {
    public let name: String
    /// "expense" / "income"：收支口径不能混（工资不能进支出分类）。
    public let kind: String
    /// 最近使用次数：让模型倾向复用常用的，而不是为同义概念再建一个。
    public let usageCount: Int

    public init(name: String, kind: String, usageCount: Int = 0) {
        self.name = name
        self.kind = kind
        self.usageCount = usageCount
    }
}

/// LLM 对分类的**语义判定**（与"抽取"分开的独立产出）。
///
/// 为什么不让它只填 `category: String?`：那样表达不了三件要紧的事——
///   1. **为什么**这么归（用户会质疑分类，得答得出来）；
///   2. **该不该新建**分类（用户明确要求"没有的分类，模型应自动建"）；
///   3. 有多确定（低确定度时不该硬塞进某个分类）。
public struct CategoryJudgment: Sendable, Equatable {
    public let category: String
    /// 该分类在当前清单里**不存在**，建议新建。
    public let isNew: Bool
    public let confidence: Double
    /// 一句话依据（只做解释用，**不允许出现金额**）。
    public let reason: String?

    public init(category: String, isNew: Bool = false, confidence: Double = 0.8, reason: String? = nil) {
        self.category = category
        self.isNew = isNew
        self.confidence = confidence
        self.reason = reason
    }
}

/// LLM 抽取载荷（`TransactionAgent` 的 schema）。
public struct LLMExtractionResponse: Codable, Sendable {
    public let amountMinor: Int64?
    public let currency: String?
    public let merchant: String?
    public let category: String?
    public let type: String?
    public let note: String?
    public let confidence: Double?
    /// 分类的语义判定（新 prompt 版本产出；旧响应没有这个字段，保持可选以免破坏兼容）。
    public let categoryReason: String?
    /// 模型认为该分类**不存在、需要新建**。
    public let categoryIsNew: Bool?
    public let categoryConfidence: Double?

    public init(
        amountMinor: Int64? = nil, currency: String? = nil, merchant: String? = nil,
        category: String? = nil, type: String? = nil, note: String? = nil, confidence: Double? = nil,
        categoryReason: String? = nil, categoryIsNew: Bool? = nil, categoryConfidence: Double? = nil
    ) {
        self.amountMinor = amountMinor
        self.currency = currency
        self.merchant = merchant
        self.category = category
        self.type = type
        self.note = note
        self.confidence = confidence
        self.categoryReason = categoryReason
        self.categoryIsNew = categoryIsNew
        self.categoryConfidence = categoryConfidence
    }

    /// 把载荷里的分类相关字段收成一个语义判定（没有分类就是 nil）。
    public var judgment: CategoryJudgment? {
        guard let category, !category.isEmpty else { return nil }
        return CategoryJudgment(
            category: String(category.prefix(12)),
            isNew: categoryIsNew ?? false,
            confidence: categoryConfidence ?? confidence ?? 0.8,
            reason: categoryReason.map { String($0.prefix(60)) }
        )
    }
}

public final class TransactionAgent: Sendable {
    public let gateway: (any LLMGateway)?
    /// 端侧中间层（Apple Foundation Models）：免费/离线/私有，先于云端尝试（docs/09 升级 1）
    public let onDeviceGateway: (any LLMGateway)?
    public let config: NLParserConfig

    public static let promptVersion = "tx-extract-v2"
    public static let schemaVersion = "extraction-2"

    public init(gateway: (any LLMGateway)?, config: NLParserConfig = .standard, onDeviceGateway: (any LLMGateway)? = nil) {
        self.gateway = gateway
        self.config = config
        self.onDeviceGateway = onDeviceGateway
    }

    /// 三层路由（冻结：本地规则 → 端侧 FM → 云端），**走冻结的 `ModelRouter` 决策表**。
    ///
    /// 为什么不是"按顺序挨个试"：规格（docs/01 §8）把路由冻结成
    /// Need → Complexity → Risk → Privacy → Latency → Cost，`ModelRouter` 是它唯一的载体。
    /// 此前的写法把 tier 顺序硬编码在循环里，于是 `ModelRouter` 成了**零引用的死架构**，
    /// 长度/隐私/成本这些判据一个都不生效，规格与实现长期各说各话。
    /// 端侧可用时仍优先端侧（免费/离线/私有）；端侧不可用且输入复杂、用户已开启云端时才上云。
    /// 任一层失败或不可用 → 本地结果兜底（INV-18）。
    ///
    /// - Parameters:
    ///   - rawInput: 用户原话
    ///   - categories: 用户现有分类（喂给模型以便**优先复用**；空则模型只能新建）
    ///   - proposeNewCategories: 是否允许模型建议新建分类。
    ///     默认 **false**（保守）：这样"是否允许 LLM 创造分类"由调用方显式决定，
    ///     现有行为不会被一次升级悄悄改掉。App 在用户开启云端/端侧 AI 时传 true。
    public func extract(
        _ rawInput: String,
        categories: [CategoryOption] = [],
        proposeNewCategories: Bool = false
    ) async -> TransactionExtraction {
        let local = ChineseRuleParser.parse(rawInput, config: config)

        // **关键分工**（这一行是本次重构的核心）：
        // 金额/日期/账户/类型 由确定性规则负责 —— 它们必须精确、可审计、不可猜。
        // 但**分类是语义判断**，只要模型可用就不该由词典拍板。
        // 此前 `guard local.needsCloudCompletion` 让"规则命中得够好"直接跳过模型，
        // 于是「给儿子买书」这种句子永远到不了模型——等于把 LLM 当兜底，白付了它的智商。
        let needsModel = local.needsCloudCompletion || (proposeNewCategories && Self.hasSemanticWork(local))
        guard needsModel else { return local.extraction }

        let signals = ModelRouter.complexitySignals(for: rawInput)
        let tier = ModelRouter.route(RouteContext(
            localConfidenceSufficient: !local.needsCloudCompletion,
            inputLength: signals.length,
            containsNumbers: signals.numbers,
            multiClause: signals.multiClause,
            cloudEnabled: gateway != nil,
            onDeviceAvailable: onDeviceGateway != nil
        ))

        let candidates: [(gateway: (any LLMGateway)?, label: String)]
        switch tier {
        case .onDevice:
            // 端侧失败仍可回落云端：两者都是"补全/判义"，不改变真值来源（INV-02）。
            candidates = [(onDeviceGateway, "on-device"), (gateway, "cloud")]
        case .cloud:
            candidates = [(gateway, "cloud"), (onDeviceGateway, "on-device")]
        case .localRules:
            // 本地"够用"时仍可能只是**分类**不够好（proposeNewCategories 路径）。
            // 这时还是要问一次模型——找一个可用的层。
            candidates = [(onDeviceGateway, "on-device"), (gateway, "cloud")]
        }

        for candidate in candidates {
            guard let tierGateway = candidate.gateway else { continue }
            let request = StructuredLLMRequest<LLMExtractionResponse>(
                promptVersion: Self.promptVersion,
                schemaVersion: Self.schemaVersion,
                systemPrompt: Self.systemPrompt(
                    categories: categories, proposeNewCategories: proposeNewCategories
                ),
                userContent: rawInput,
                model: ModelDescriptor(provider: candidate.label, model: "router", version: nil),
                maxTokens: 512
            )
            do {
                let response = try await tierGateway.generate(request: request)
                return Self.merge(
                    local: local.extraction, cloud: response, config: config,
                    rawInput: rawInput, localNeedsCompletion: local.needsCloudCompletion
                )
            } catch {
                YuzhangLog.info("\(candidate.label) 层补全失败，降级: \(error)")
            }
        }
        return local.extraction
    }

    /// 这一句话是否需要**语义分类**（= 是否该动用模型）。
    ///
    /// **这里刻意不看"本地是否已经猜出分类"**。这是本模块最容易写错的一处：
    /// 本地词典命中「书」就断定"分类已解决"，于是「给儿子买书」永远到不了模型——
    /// 哪怕它碰巧答对了，那也是**规则引擎碰巧对**，不是系统看懂了。
    /// 用户因此质疑：*"毕竟是有 LLM 的，还做成传统的规则判断，这个系统就失去了最大的价值。"*
    ///
    /// 所以判据只留"这件事本身需不需要理解"：
    ///   · 支出/退款/收入都可能带分类语义 → 需要；
    ///   · 转账没有"花在什么上"的概念 → 不需要（跳过能省一次调用）。
    /// 至于"有没有模型可用"由上面的路由负责——没模型就自然退回本地分类（INV-18）。
    static func hasSemanticWork(_ parsed: ParsedRecord) -> Bool {
        parsed.extraction.type != .transfer
    }

    /// 合并策略：**规则管确定性抽取，模型管语义判断**。
    ///
    /// 分字段的归属是刻意的，不是"谁先有值用谁"：
    ///
    /// | 字段 | 谁说了算 | 理由 |
    /// | --- | --- | --- |
    /// | 金额 / 币种 / 日期 / 账户 | **规则**（模型只在规则空缺时补，且要过证据门槛） | 必须精确、可审计、不可猜；金额猜错是账本污染 |
    /// | 类型（收/支/转账/退款） | **规则优先**，模型仅补空缺 | 方向错会算错账 |
    /// | **分类** | **模型优先**（有语义判定就用它） | 这是**语义判断**，是模型该干的活；词典只是本地可用时的近似 |
    /// | 商户 / 备注 | 模型补空缺 | 语义理解，无财务风险 |
    ///
    /// **为什么分类要反过来**：这是本次重构的核心。分类不是"事实"而是"理解"——
    /// 「给儿子买书」归教育、「给儿子买游戏」归娱乐，靠的是读懂"给儿子"这个语境，
    /// 不是关键词。让词典压过模型，等于白付了模型的智商，也正是用户指出的
    /// "还做成传统的规则判断，这个系统就失去了最大的价值"。
    ///
    /// 金额那道证据门槛（`InputAmountEvidence`）不变：模型补的金额必须能在**用户原话**里
    /// 逐字找到，否则丢弃（INV-02）。分类不受这条限制——它本来就不该在话里逐字出现。
    static func merge(
        local: TransactionExtraction, cloud: LLMExtractionResponse,
        config: NLParserConfig, rawInput: String, localNeedsCompletion: Bool = false
    ) -> TransactionExtraction {
        var merged = local

        // —— 确定性字段：规则优先，模型只补空缺 ——
        if merged.amount == nil, let minor = cloud.amountMinor, minor > 0,
           InputAmountEvidence.admits(minor: minor, in: rawInput) {
            let currency = cloud.currency.flatMap(CurrencyCode.init(rawValue:)) ?? config.defaultCurrency
            merged.amount = MoneyCandidate(minorUnits: minor, currency: currency, confidence: FieldConfidence(0.8))
        }
        if merged.type == nil, let typeRaw = cloud.type, let type = TransactionType(rawValue: typeRaw) {
            merged.type = type
        }

        // —— 语义字段：模型优先 ——
        // 分类：只要模型给了判定就采用（含它建议**新建**的分类名）；
        // 规则分类只在模型没给时兜底。这样"词典不认识"不再是死路。
        if let judgment = cloud.judgment {
            merged.category = judgment.category
            merged.categoryReason = judgment.reason
            merged.categoryIsNew = judgment.isNew
        }
        if let merchant = cloud.merchant, !merchant.isEmpty,
           merged.merchant == nil || localNeedsCompletion {
            merged.merchant = String(merchant.prefix(24))
        }
        if merged.note == nil, let note = cloud.note, !note.isEmpty {
            merged.note = String(note.prefix(60))
        }

        // 置信度：分类由模型判定时不能低于模型的分类置信度——
        // 否则"模型认出来了但整体置信度低"会被后续误当成不确定。
        let cloudConfidence = (cloud.confidence ?? 0) * 0.9
        var value = max(local.confidence.value, min(cloudConfidence, 0.95))
        if let judgment = cloud.judgment {
            value = max(value, min(judgment.confidence, 0.95))
        }
        merged.confidence = FieldConfidence(value)
        return merged
    }

    /// 抽取 + 语义判断的提示词。
    ///
    /// 分工（本次重构的关键，与 `merge` 的字段归属一一对应）：
    ///   · **金额/币种/日期/类型**：只许抄用户说过的事实，不许推算（金额错了就是账本污染）。
    ///   · **分类**：这是**语义判断**，要读懂"给谁买、买来干什么"。
    ///     用户原话：*"给儿子买书，就应该归入教育；给儿子买游戏，就应该归入娱乐"*——
    ///     靠关键词做不到，靠读懂语境才行，这正是模型该干的活。
    static func systemPrompt(categories: [CategoryOption], proposeNewCategories: Bool) -> String {
        let menu: String
        if categories.isEmpty {
            menu = "（用户还没有任何自定义分类）"
        } else {
            menu = categories
                .sorted { $0.usageCount > $1.usageCount }
                .map { "- \($0.name)（\($0.kind == "income" ? "收入" : "支出")\($0.usageCount > 0 ? "，用过 \($0.usageCount) 次" : "")）" }
                .joined(separator: "\n")
        }

        let categoryRule: String
        if proposeNewCategories {
            categoryRule = """
            5. **分类是你要做的语义判断**，不是关键词匹配。先想清楚"这笔钱是为了什么目的花的"：
               · 「给儿子买书」→ 教育（不是"购物"：目的是教育）
               · 「给儿子买游戏」→ 娱乐（同一个"给儿子买"，目的不同则分类不同）
               · 「给她买生日礼物」→ 人情
            6. **优先复用下面清单里的分类**（同一个意思别另造新词，例如已有「餐饮」就不要写「吃饭」）。
            7. 清单里**确实没有合适的**，就大胆给出一个新分类名：
               · 4 个字以内、名词性类目（如「母婴」「宠物医疗」「运动装备」）；
               · **不要**自造近义重复（有「数码」就不要建「电子产品」）；
               · 不确定时宁可用最接近的已有分类，并把 categoryIsNew 设为 false。
            8. categoryIsNew：用了清单里的分类填 false，建议新建填 true。
            9. categoryConfidence（0–1）与 categoryReason（**一句话依据，≤20 字，
              绝对不要出现任何金额**）。
            """
        } else {
            categoryRule = """
            5. **分类请从下面清单里选**，选不出就给 null（不要编造新分类）。
               分类看的是"这笔钱为了什么目的"，不是关键词：
               「给儿子买书」→ 教育；「给儿子买游戏」→ 娱乐。
            """
        }

        return """
        你是记账助手。读用户的一句话，输出 JSON：
        {"amountMinor": 整数(分为单位,未知填null), "currency": "ISO4217或null",
         "merchant": "商户名或消费内容或null", "category": "分类名或null",
         "type": "expense|income|transfer|refund或null", "note": "AA/折扣等特殊语义或null",
         "confidence": 0到1的小数,
         "categoryConfidence": 0到1, "categoryReason": "一句话依据"\(proposeNewCategories ? ", \"categoryIsNew\": true/false" : "")}

        规则：
        1. 金额只许来自用户明确说过的数字，**不许推算或估计**；没说就填 null。
        2. 日期不要解析（由系统处理）；账户也不要猜。
        3. 只输出 JSON，不要解释、不要 Markdown 代码块。
        4. income/refund 是收入口径，**不要**套用支出分类。
        \(categoryRule)

        用户现有分类：
        \(menu)
        """
    }
}
