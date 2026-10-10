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
    func currentLedgerVersion() async throws -> Int64
}

/// 目标端口（ActionKernel 的执行下游）。
public protocol GoalsPort: Sendable {
    func createGoal(_ goal: GoalDefinition) async throws -> GoalDefinition
    func fetchGoals() async throws -> [GoalDefinition]
    func findGoal(id: GoalID) async throws -> GoalDefinition?
}

/// 商户目录：查找（学习命中）+ 写入（确认后学习）。
public protocol MerchantDirectory: Sendable {
    func findMerchant(normalizedName: String) async throws -> MerchantRecord?
    func upsertMerchant(name: String, categoryID: CategoryID?) async throws -> MerchantRecord
}

/// 分类目录：扁平分类体系（PRD §7：无层级，缺失时自动建「其他」）。
public protocol CategoryDirectory: Sendable {
    func findCategory(named: String) async throws -> CategoryRecord?
    func ensureCategory(named: String) async throws -> CategoryRecord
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

    public init(
        id: UUID = UUID(), agent: String, model: String, modelVersion: String? = nil,
        promptVersion: String, schemaVersion: String, inputHash: String,
        outputHash: String? = nil, status: Status, error: String? = nil,
        startedAt: Date, completedAt: Date? = nil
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
    }
}

public protocol AIRunRecordingPort: Sendable {
    func recordAIRun(_ run: AIRun) async throws
}
