import Foundation

// 端口协议（依赖倒置，docs/01 §2 / Sprint 74 §20-23）：
// Finance 层的解析管线只依赖这里的协议；YuzhangData 提供实现。
// 访问链不变：Agent → Tool → Service → [Port] → SQLite（INV-03）。

public struct MerchantRecord: Hashable, Codable, Sendable {
    public let id: MerchantID
    public let name: String
    /// 归一化名（小写、去空白），查找键。
    public let normalizedName: String
    /// 已学习的默认分类（用户确认后记住，docs/00 §6 裁决：学习映射优先级最高）。
    public let defaultCategoryID: CategoryID?

    public init(id: MerchantID = MerchantID(), name: String, normalizedName: String, defaultCategoryID: CategoryID? = nil) {
        self.id = id
        self.name = name
        self.normalizedName = normalizedName
        self.defaultCategoryID = defaultCategoryID
    }
}

/// 分类性质：收入分类与支出分类是两套口径，不能互相污染。
/// （此前 20 个预置分类全是支出类，导致「工资」被塞进「其他」。）
public enum CategoryKind: String, Codable, Sendable, CaseIterable {
    case expense
    case income
}

/// 兜底分类名（**唯一定义**）。
///
/// 它是产品概念而不只是一个显示名：录不出来的支出在**写入时**就归到这一类（RecordPipeline），
/// 删除分类时其交易也移到这一类（且「其他」本身不可删除）。
/// 界面上凡是"没有分类"的记录都必须显示同一个词——此前报表里写「其他」、交易行写「支出」，
/// 同一笔账两处对不上。
///
/// 放在 Domain（而不是 Finance）：Data 层的删除分类要用它，
/// 而 Data 只依赖 Domain——放在 Finance 会让 Data 够不着。
public enum CategoryFallback {
    public static let name = "其他"
}

public struct CategoryRecord: Hashable, Codable, Sendable {
    public let id: CategoryID
    public let name: String
    public let isDefault: Bool
    public let kind: CategoryKind

    public init(id: CategoryID = CategoryID(), name: String, isDefault: Bool = false, kind: CategoryKind = .expense) {
        self.id = id
        self.name = name
        self.isDefault = isDefault
        self.kind = kind
    }
}

/// 月度预算设置端口（updateBudget 动作的承载；nil = 未设预算）。
public protocol BudgetSettingPort: Sendable {
    func setMonthlyBudget(minor: Int64?) async throws
    func monthlyBudget() async throws -> Int64?
}

/// 分类预算（每月上限）。注意：预算不是事实——实际支出永远由账本现算。
public struct CategoryBudget: Hashable, Codable, Sendable {
    public let categoryID: CategoryID
    public let monthlyMinor: Int64

    public init(categoryID: CategoryID, monthlyMinor: Int64) {
        self.categoryID = categoryID
        self.monthlyMinor = monthlyMinor
    }
}

public protocol BudgetDirectory: Sendable {
    func fetchCategoryBudgets() async throws -> [CategoryBudget]
    /// 设置/清除某分类的月预算（nil = 清除）。
    func setCategoryBudget(categoryID: CategoryID, monthlyMinor: Int64?) async throws
}

/// 记忆写入端口（updateMemory 动作的承载；写入仍须过 Learning Firewall）。
public protocol MemoryWritingPort: Sendable {
    func writeMemory(_ item: MemoryItem) async throws
}

/// Ledger 写入与读取端口（TransactionService 的下游）。
public protocol LedgerPort: Sendable {
    func record(_ command: LedgerRecordCommand) async throws -> Transaction
    /// 转账对方占位账户（同名单一账户；v1 外部对方以 eWallet 承载，docs/08 §1）
    @discardableResult
    func ensureAccount(name: String, type: AccountType, currency: CurrencyCode) async throws -> Account
    /// 批量导入用：区分新建与幂等命中。
    func recordIfNew(_ command: LedgerRecordCommand) async throws -> (transaction: Transaction, isNew: Bool)
    func fetchAccounts() async throws -> [Account]
    /// 单账户读取：余额校准要由此取账户币种（返回 nil = 不存在或坏行被隔离）。
    func fetchAccount(_ id: AccountID) async throws -> Account?
    /// **期初余额**（onboarding/校准）：修正 `initial_balance_minor`。
    /// 不产生任何经济事件——期初是重放的起点，改它 = 改所有余额的基准（重放口径随之正确）。
    func setInitialBalance(accountID: AccountID, minor: Int64) async throws
    /// 事件重放输入：余额校准要由此算「系统当前余额」。
    func fetchEvents() async throws -> [EconomicEvent]
    func currentLedgerVersion() async throws -> Int64

    /// 改写一笔交易的**报销状态**（`.pending` → `.received` / `.writtenOff`）。
    ///
    /// 为什么必须是独立入口而不是"再记一笔"：报销状态是这笔支出的**属性**，
    /// 不是新的事实；改它不应产生任何金额事件（也不该动余额）。
    func setReimbursement(transactionID: TransactionID, status: ReimbursementStatus) async throws

    /// **报销冲抵**：找出这笔报销最可能冲抵的待报销支出 → 标为已报销 → 写关系链。
    ///
    /// 三步是一个语义动作（"这笔钱回来了，是还我那笔垫款"），所以合成一个入口；
    /// 拆开会让每个调用方各写一遍匹配逻辑。返回被冲抵那笔的 ID（无可冲抵时 nil）。
    @discardableResult
    func linkReimbursement(
        refundTransactionID: TransactionID,
        amountMinor: Int64,
        currency: CurrencyCode,
        subjectKeywords: [String],
        reason: String?
    ) async throws -> TransactionID?

    /// 读回单笔。**为什么需要**：报销状态是**后置更新**的，
    /// 确认流程改完状态后要能把新值返回给调用方（否则调用方看到的还是旧对象）。
    /// 给默认实现（nil）是为了让轻量 mock 不必为一个用不到的能力增加噪音。
    func fetchTransaction(_ id: TransactionID) async throws -> Transaction?
}

public extension LedgerPort {
    func fetchTransaction(_ id: TransactionID) async throws -> Transaction? { nil }
    func setReimbursement(transactionID: TransactionID, status: ReimbursementStatus) async throws {}
    @discardableResult
    func linkReimbursement(
        refundTransactionID: TransactionID, amountMinor: Int64,
        currency: CurrencyCode, subjectKeywords: [String], reason: String?
    ) async throws -> TransactionID? { nil }
}

/// 交易元数据改写端口（PRD v3 S1「批量改分类」动作的下游）。
///
/// 为什么单独一个端口而不是塞进 `LedgerPort`：改分类/备注**不改金额、不产生经济事件**，
/// 与记账写入是两类语义。混在一个协议里会让"记账写入"的 mock 被迫实现元数据改写。
public protocol TransactionMetadataUpdating: Sendable {
    func updateTransactionMetadata(_ id: TransactionID, categoryID: CategoryID?, note: String?) async throws
    /// **单事务**批量更新：要么全部生效，要么全部不动（审计 P0 原子性）。
    /// 必须是协议要求——只在扩展里给默认实现的话，`any` 存在类型会静态派发到
    /// 默认逐条循环，具体类型的原子覆写永远不被调用（Swift 派发陷阱，测试抓到过）。
    func updateTransactionMetadataBatch(_ updates: [TransactionMetadataUpdate]) async throws
}

/// 批量元数据更新的**单行载荷**。`note` 是显式的：nil = 清空备注（不是"不改"）——
/// 调用方必须带上要保留的备注原值。
public struct TransactionMetadataUpdate: Sendable, Hashable {
    public let id: TransactionID
    public let categoryID: CategoryID?
    public let note: String?

    public init(id: TransactionID, categoryID: CategoryID?, note: String?) {
        self.id = id
        self.categoryID = categoryID
        self.note = note
    }
}

public enum MetadataBatchError: Error, Sendable {
    /// 该存储未实现批量接口（降级可用，但**非原子**——执行器会如实上报）。
    case batchUnsupported
}

extension TransactionMetadataUpdating {
    /// 默认实现逐条走单条接口（**非原子**）——真实存储（LedgerStore）覆写为单事务。
    /// 注意：协议已声明 batch 为 requirement，concrete 类型 override 会被派发到；
    /// 这个默认只给测试替身/最小 conformer 兜底。
    public func updateTransactionMetadataBatch(
        _ updates: [TransactionMetadataUpdate]
    ) async throws {
        guard !updates.isEmpty else { return }
        for update in updates {
            try await updateTransactionMetadata(update.id, categoryID: update.categoryID, note: update.note)
        }
    }
}

/// 目标删除端口（S1「建目标」动作的撤销需要它，INV-22）。
public protocol GoalDeleting: Sendable {
    func deleteGoal(id: GoalID) async throws
}

/// 目标端口（ActionKernel 的执行下游）。
public protocol GoalsPort: Sendable {
    func createGoal(_ goal: GoalDefinition) async throws -> GoalDefinition
    func fetchGoals() async throws -> [GoalDefinition]
    func findGoal(id: GoalID) async throws -> GoalDefinition?
}

/// 商户目录：查找（学习命中）+ 写入（确认后学习）。
///
/// 同时承载**关键词级学习**（`memorizeClass`）——两个学习粒度天然同源：
/// 都发生在"这笔账被确认"的那一刻，都写在同一个存储上。
/// 用默认实现而非必需方法，是为了让测试里的轻量 mock 不必为了用不到的学习逻辑增加噪音
/// （真正需要它的生产实现是 `LedgerStore`）。
public protocol MerchantDirectory: Sendable {
    func findMerchant(normalizedName: String) async throws -> MerchantRecord?
    func upsertMerchant(name: String, categoryID: CategoryID?) async throws -> MerchantRecord

    /// 用户确认这笔账时，把「这个词 → 这个分类」记下来，供**跨商户**复用。
    ///
    /// 默认空实现 = 不学习（内存 mock 通常用不上）。
    func memorizeClass(keyword: String, categoryName: String, sourceMerchant: String?) async throws

    /// 全量读取学到的「词 → 分类」，喂给 `NLParserConfig.learnedCategoryKeywords`。
    func fetchLearnedClassKeywords() async throws -> [(category: String, keyword: String)]
}

public extension MerchantDirectory {
    func memorizeClass(keyword: String, categoryName: String, sourceMerchant: String?) async throws {}
    func fetchLearnedClassKeywords() async throws -> [(category: String, keyword: String)] { [] }
}

/// 报销匹配：从若干候选里找出"这笔报销最可能冲抵的那笔垫款"。
///
/// 放在 **Domain** 而不是 Finance：`LedgerStore`（Data）也要用它来写冲抵关系，
/// 而 Data 不能依赖 Finance（依赖方向冻结：Data → Domain）。纯函数、零依赖，天然属于这一层。
public enum ReimbursementMatcher {
    /// 找出最可能被这笔报销冲抵的那笔支出。
    ///
    /// 用户原话（真实场景）：*"我买显示器花了 1498，**过一段时间**我说
    /// '之前买显示器的 1498 报销下来了'，系统应该自动去完成相应的报销、冲抵。"*
    ///
    /// 两个现实约束决定了规则不能只看 `.pending`：
    ///   · 用户**可能当初没标**"要报销"（事后才想起来要说）；
    ///   · 用户也可能标了，但换了个说法去描述那笔（「显示器」vs「买显示器 1498」）。
    ///
    /// 所以候选是**所有可被冲抵的支出**，并按证据强弱排序：
    ///   1. **金额相等 + 关键词命中** → 最强（"1498"对上了，"显示器"也对上了）
    ///   2. **金额相等** → 强（金额是很强的指纹）
    ///   3. **关键词命中** → 中（用户明确说了是什么东西）
    ///   4. 都不命中但只有一笔 `.pending` → 弱（只剩它可冲）
    /// 证据全无（金额不等、词也不命中、且有多笔候选）→ **返回 nil，不硬连**。
    /// 宁可让用户手动指定，也不要连错一笔——连错的后果是**两笔账都错**。
    public static func bestMatch(
        forReimbursementMinor amountMinor: Int64,
        keywords: [String],
        candidates: [Transaction],
        /// 报销的币种。给了就只在该币种的候选里匹配（B-04）：
        /// 金额相等但币种不同的候选必须先被排除，否则会"先连错、再由分配校验抛错"，
        /// 用户看到的就是一次莫名其妙的失败，而不是"没有可冲抵的支出"。
        currency: CurrencyCode? = nil
    ) -> Transaction? {
        // 可被冲抵的支出：确认过的、类型为支出、且没被别的报销冲过
        let eligible = candidates.filter {
            $0.countsTowardTotals && $0.type == .expense && $0.reimbursement != .received
                && (currency == nil || $0.amount.currency == currency)
        }
        guard !eligible.isEmpty else { return nil }

        let needles = keywords
            .map { MerchantNormalizer.normalize($0) }
            .filter { $0.count >= 2 }   // 单字关键词太容易误命中
        func matchesKeyword(_ transaction: Transaction) -> Bool {
            guard !needles.isEmpty else { return false }
            let haystack = MerchantNormalizer.normalize(
                [transaction.rawInput ?? "", transaction.note ?? ""].joined(separator: " ")
            )
            return needles.contains { haystack.contains($0) }
        }

        let exact = eligible.filter { $0.amount.minorUnits == amountMinor }
        // 1) 金额相等 + 关键词命中
        if let best = exact.filter(matchesKeyword).max(by: { $0.occurredAt < $1.occurredAt }) {
            return best
        }
        // 2) 金额相等（取最近的）
        if let best = exact.max(by: { $0.occurredAt < $1.occurredAt }) {
            return best
        }
        // 3) 关键词命中 + 金额不等 → 仅在**唯一**命中时才认，避免连错
        let keywordHits = eligible.filter(matchesKeyword)
        if keywordHits.count == 1 { return keywordHits[0] }
        if keywordHits.count > 1 {
            // 多笔命中同一关键词：只有其中一笔是 pending 时才敢认它
            let pending = keywordHits.filter { $0.reimbursement.isOutstanding }
            if pending.count == 1 { return pending[0] }
        }
        // 4) 证据不足：唯一一笔 pending 才兜底
        let pending = eligible.filter { $0.reimbursement.isOutstanding }
        if pending.count == 1 { return pending[0] }
        return nil
    }
}
///
/// 放在 Domain：这是纯文本规则、无依赖，且"学什么词"属于领域语义而非存储细节。
/// 从一次已确认的交易里，抽出值得记住的**分类关键词**。
public enum LearnedKeywordExtractor {
    /// 太泛的词不学：学了等于给整个分类开后门（「卡」「费」「买」）。
    static let stopwords: Set<String> = [
        "买了", "买", "付了", "付", "花了", "花", "充了", "交了", "消费", "支付", "支出",
        "一个", "两个", "一次", "一点", "东西", "费用", "费用", "服务", "商品", "订单",
        "付款", "收款", "转账", "红包", "优惠", "折扣", "合计", "总计", "实付", "应付",
    ]

    /// 从商户名/原始输入里抽出候选关键词（去重、按长度降序 → 更具体的在前）。
    ///
    /// 抽两类，因为用户两种说法都可能再说一次：
    ///   · **整串**：「打印机墨盒」→ 下次整串出现直接命中
    ///   · **中文子串（2–6 字）**：「打印机」「墨盒」→ 下次只说其中一个也命中
    /// 刻意**不抽单字**：单字歧义太大（「车」可以是打车也可以是买车）。
    /// 也刻意**不抽含数字或拉丁字母的片段**：那更像型号/订单号，不是可复用的类目词。
    public static func candidates(from text: String) -> [String] {
        let normalized = MerchantNormalizer.normalize(text)
        guard !normalized.isEmpty else { return [] }
        var found: Set<String> = []
        if isLearnable(normalized) { found.insert(normalized) }
        for piece in chineseRuns(in: normalized) {
            let chars = Array(piece)
            guard chars.count >= 2 else { continue }
            // 长串自己就是候选，另外再滑窗取 2–6 字的子串
            if isLearnable(piece) { found.insert(piece) }
            let maxLen = min(6, chars.count)
            var length = 2
            while length <= maxLen {
                var start = 0
                while start + length <= chars.count {
                    let sub = String(chars[start..<(start + length)])
                    if isLearnable(sub) { found.insert(sub) }
                    start += 1
                }
                length += 1
            }
        }
        return found.sorted {
            $0.count == $1.count ? $0 < $1 : $0.count > $1.count
        }
    }

    /// 单个词是否值得学。
    static func isLearnable(_ word: String) -> Bool {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return false }
        guard !stopwords.contains(trimmed) else { return false }
        // 至少含一个汉字：纯数字/纯英文更像型号或订单号
        guard trimmed.contains(where: { $0.unicodeScalars.first.map { (0x4E00...0x9FFF).contains($0.value) } ?? false })
        else { return false }
        // 含数字的整串不学（「墨盒 803」这类型号换一支就不一样了）
        guard !trimmed.contains(where: { $0.isNumber }) else { return false }
        return true
    }

    /// 取出整串里的连续中文片段（拉丁/数字/标点作为分隔）。
    static func chineseRuns(in text: String) -> [String] {
        var runs: [String] = []
        var current = ""
        for character in text {
            let isHan = character.unicodeScalars.first.map { (0x4E00...0x9FFF).contains($0.value) } ?? false
            if isHan {
                current.append(character)
            } else if !current.isEmpty {
                runs.append(current)
                current = ""
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }
}

/// 学习观察的**进料口**（自学习/自进化的传感器通道）。
///
/// 为什么单独一个端口而不是塞进 `LedgerPort`：它写的是**观察**，不是账本事实。
/// 两者混在一个端口上，很容易让人误以为"观察也能改账本"（INV-15 明令禁止）。
public protocol LearningObserver: Sendable {
    func recordLearningEvent(_ event: LearningEvent) async throws
    func fetchLearningEvents(since: Date?, limit: Int) async throws -> [LearningEvent]
    /// 记下某条洞见被应用（回测要按这个时刻分前后）。
    func recordLearningApplication(_ application: LearningApplication) async throws
    func fetchLearningApplications() async throws -> [LearningApplication]
    /// 标记已撤销（"反而变差了"的出口）。
    func markLearningApplicationReverted(insightID: String, at: Date) async throws
    /// 清空全部学习观察（**用户权利**：这套系统看着他的行为，他必须能一键让它忘掉）。
    /// 也供 QA 采样器在灌入样本前先清场。
    func clearLearningData() async throws
}

/// 一次"把洞见变成行为改变"的记录（回测的分界线）。
public struct LearningApplication: Sendable, Equatable {
    public let insightID: String
    public let appliedAt: Date
    /// 提案的 JSON 表示（保留原样，便于事后审计到底改了什么）。
    public let actionJSON: String
    public let target: Double
    public let measuredField: String?
    /// 该改动作用的**输入方式**（nil = 不限）。
    ///
    /// **为什么必须有**：一条"语音记金额老要改"的改动，只影响语音。
    /// 若回测把拍照/打字的金额也算进来，无关模态的好成绩会**稀释**结论——
    /// 实测踩到：语音出错 3/10，但混入 4 笔拍照全对后变成 3/14，
    /// 于是"没达标"被算成"已达标"。
    public let measuredModality: LearningEvent.Modality?
    public let revertedAt: Date?

    public init(
        insightID: String, appliedAt: Date, actionJSON: String,
        target: Double, measuredField: String?,
        measuredModality: LearningEvent.Modality? = nil, revertedAt: Date? = nil
    ) {
        self.insightID = insightID
        self.appliedAt = appliedAt
        self.actionJSON = actionJSON
        self.target = target
        self.measuredField = measuredField
        self.measuredModality = measuredModality
        self.revertedAt = revertedAt
    }
}

/// 空实现：不接学习观察时用它（`RecordPipeline` 的默认参数）。
/// 让"这套系统没开自学习"成为一个**正常配置**，而不是到处 nil 判断。
public struct NoLearningObserver: LearningObserver {
    public init() {}
}

public extension LearningObserver {
    func recordLearningEvent(_ event: LearningEvent) async throws {}
    func fetchLearningEvents(since: Date?, limit: Int) async throws -> [LearningEvent] { [] }
    func recordLearningApplication(_ application: LearningApplication) async throws {}
    func fetchLearningApplications() async throws -> [LearningApplication] { [] }
    func markLearningApplicationReverted(insightID: String, at: Date) async throws {}
    func clearLearningData() async throws {}
}

/// 身份标签目录（"这笔钱是给我儿子花的"）。
///
/// 标签是**加性**的：`nil` = 未归属，完全正常。见 `Beneficiary.swift`。
/// 从话里认出"给儿子"就按名建/取——所以这个端口同时提供"按名取或建"。
public protocol BeneficiaryDirectory: Sendable {
    func fetchBeneficiaryTags() async throws -> [BeneficiaryTag]
    /// 按名取，没有就建（"给儿子买书"→ 建立「儿子」标签）。
    func ensureBeneficiaryTag(named: String) async throws -> BeneficiaryTag
    /// 改写一笔交易的归属（`nil` = 取消归属）。
    func setBeneficiary(transactionID: TransactionID, tagID: BeneficiaryTagID?) async throws
}

/// 空实现：不接身份标签时用它（`RecordPipeline` 的默认参数）。
/// 让"没接标签"成为一个**正常配置**，而不是到处 `nil` 判断。
public struct NoBeneficiaryDirectory: BeneficiaryDirectory {
    public init() {}
}

public extension BeneficiaryDirectory {
    func fetchBeneficiaryTags() async throws -> [BeneficiaryTag] { [] }
    func ensureBeneficiaryTag(named: String) async throws -> BeneficiaryTag {
        BeneficiaryTag(name: named)
    }
    func setBeneficiary(transactionID: TransactionID, tagID: BeneficiaryTagID?) async throws {}
}

/// 分类目录：扁平分类体系（PRD §7：无层级，缺失时自动建「其他」）。
public protocol CategoryDirectory: Sendable {
    func findCategory(named: String) async throws -> CategoryRecord?
    func ensureCategory(named: String) async throws -> CategoryRecord
    /// 全量分类。用于"手上只有 CategoryID、但需要它的名字"的场景：
    /// 关键词级学习按**名字**存（与内置词典同构），所以要把 id 反查成 name。
    ///
    /// 名字**刻意与 `LedgerStore.fetchCategories()` 一致**：如果这里另起一个名字
    /// （例如 `fetchAllCategories`），实现会落在别处，协议默认实现会**遮蔽**真实实现——
    /// Swift 在同一模块内对具体类型静默走静态派发，于是拿到的是默认的 `[]`。
    /// （实测踩到：协议方法返回 0 个分类，学习静默不发生。）
    func fetchCategories() async throws -> [CategoryRecord]
}

public extension CategoryDirectory {
    /// 默认空：轻量 mock 不需要它就返回空，学习会安全跳过（而不是报错）。
    func fetchCategories() async throws -> [CategoryRecord] { [] }
}

public enum MerchantNormalizer {
    /// 归一化商户名：去空白、小写。查找与学习的稳定键。
    public static func normalize(_ name: String) -> String {
        name.lowercased().filter { !$0.isWhitespace }
    }
}

// AI 审计链（docs/04 §1）：每次 LLM 调用必须落库——可回放/Debug/Regression。
public struct AIRun: Hashable, Codable, Sendable {
    public enum Status: String, Codable, Sendable { case running, completed, failed }

    public let id: UUID
    public let agent: String
    public let model: String
    public let modelVersion: String?
    public let promptVersion: String
    public let schemaVersion: String
    public let inputHash: String
    public let outputHash: String?
    public let status: Status
    public let error: String?
    public let startedAt: Date
    public let completedAt: Date?
    /// 这条模型调用属于哪次 Agent 运行（`agent_runs.id`）。
    /// 打通之后，"某次回答用了哪些模型调用"可一键追溯（此前两条链各自独立）。
    public let agentRunID: UUID?

    public init(
        id: UUID = UUID(), agent: String, model: String, modelVersion: String? = nil,
        promptVersion: String, schemaVersion: String, inputHash: String,
        outputHash: String? = nil, status: Status, error: String? = nil,
        startedAt: Date, completedAt: Date? = nil, agentRunID: UUID? = nil
    ) {
        self.id = id
        self.agent = agent
        self.model = model
        self.modelVersion = modelVersion
        self.promptVersion = promptVersion
        self.schemaVersion = schemaVersion
        self.inputHash = inputHash
        self.outputHash = outputHash
        self.status = status
        self.error = error
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.agentRunID = agentRunID
    }
}

public protocol AIRunRecordingPort: Sendable {
    func recordAIRun(_ run: AIRun) async throws
}
