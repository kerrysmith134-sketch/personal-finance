import Foundation

/// Agent 一次运行（一次 Ask 的编排）的留痕（P1-4）。
///
/// 审计要求"检查点、工具结果、重试和恢复具备持久化语义"：
///   · 检查点 → `FileAgentCheckpointStore`（已落盘）；
///   · 运行结果与工具结果 → 本类型 + 迁移 024 的两张表。
///
/// 为什么值得存（而不是只在界面里展示一次）：
///   · "AI 当时到底查了什么、拿到什么"是回答可信度的唯一证据；
///   · 出问题时（例如回答数字不对）能复现"模型看到了什么"，而不是只剩一句最终文本。
/// 数据只落本地库，与账本同一隐私边界。
public struct AgentRunRecord: Hashable, Sendable, Codable, Identifiable {
    public let id: UUID
    /// 问题文本的哈希（不存原文：Ask 可能包含敏感表述，哈希足够定位"同一问题"）。
    public let questionHash: String
    public let startedAt: Date
    public let elapsedSeconds: Double
    public let planningRetries: Int
    public let resumedFromCheckpoint: Bool
    public let degradedReason: String?
    public let usedAI: Bool
    public let toolNames: [String]
    /// 这次运行**看到的是哪一版账本**（追溯"那个数当时对应哪一版数据"）。
    public let ledgerVersion: Int64?

    public init(
        id: UUID = UUID(),
        questionHash: String,
        startedAt: Date,
        elapsedSeconds: Double,
        planningRetries: Int,
        resumedFromCheckpoint: Bool,
        degradedReason: String?,
        usedAI: Bool,
        toolNames: [String],
        ledgerVersion: Int64? = nil
    ) {
        self.id = id
        self.questionHash = questionHash
        self.startedAt = startedAt
        self.elapsedSeconds = elapsedSeconds
        self.planningRetries = planningRetries
        self.resumedFromCheckpoint = resumedFromCheckpoint
        self.degradedReason = degradedReason
        self.usedAI = usedAI
        self.toolNames = toolNames
        self.ledgerVersion = ledgerVersion
    }
}

/// 一次工具调用的结果（P1-4）：工具名、参数、输出。
///
/// 输出是 JSON 字符串（`ToolResult.output` 本就是 JSON），原样保存以便复现。
public struct AgentToolResultRecord: Hashable, Sendable, Codable, Identifiable {
    public let id: UUID
    public let runID: UUID
    public let tool: String
    /// 参数按 JSON 存（模型给的键值对）。
    public let argumentsJSON: String
    public let resultJSON: String
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        runID: UUID,
        tool: String,
        argumentsJSON: String,
        resultJSON: String,
        createdAt: Date
    ) {
        self.id = id
        self.runID = runID
        self.tool = tool
        self.argumentsJSON = argumentsJSON
        self.resultJSON = resultJSON
        self.createdAt = createdAt
    }
}

/// Agent 运行留痕的读写能力（可选能力；`LedgerStore` 实现）。
public protocol AgentRunDirectory: Sendable {
    func recordAgentRun(_ run: AgentRunRecord) async throws
    func recordAgentToolResult(_ result: AgentToolResultRecord) async throws
    func fetchAgentRuns(limit: Int) async throws -> [AgentRunRecord]
    func fetchAgentToolResults(runID: UUID) async throws -> [AgentToolResultRecord]
}
