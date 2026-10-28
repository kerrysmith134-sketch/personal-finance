import Foundation
import YuzhangDomain

/// 「上次回答的证据」——从**持久化留痕**回读（不只是本轮内存里的那份）。
///
/// 为什么需要：`AskExchange` 里的证据只活到本次会话；用户下次打开 App
/// 想知道"昨天那个数是怎么算出来的"时，只能靠 `agent_runs` / `agent_tool_results` / `ai_runs`。
public struct AgentRunEvidence: Sendable, Hashable {
    public struct Row: Sendable, Hashable, Identifiable {
        public let id: UUID
        public let tool: String
        public let preview: String
        public let hasArguments: Bool
        public let argumentsJSON: String

        public init(
            id: UUID = UUID(), tool: String, preview: String,
            hasArguments: Bool, argumentsJSON: String
        ) {
            self.id = id
            self.tool = tool
            self.preview = preview
            self.hasArguments = hasArguments
            self.argumentsJSON = argumentsJSON
        }
    }

    /// 一行总览："10月27日 14:20 · 2 个工具 · 模型 deepseek-chat"
    public let headline: String
    public let rows: [Row]
    /// 本轮是否降级（没走 AI / 中途失败），展示时用一句话解释。
    public let degradedNote: String?

    public init(headline: String, rows: [Row], degradedNote: String?) {
        self.headline = headline
        self.rows = rows
        self.degradedNote = degradedNote
    }

    public static func make(
        run: AgentRunRecord,
        tools: [AgentToolResultRecord],
        models: [String],
        calendar: Calendar = .current
    ) -> AgentRunEvidence {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = calendar
        formatter.dateFormat = "M月d日 HH:mm"
        var parts = [formatter.string(from: run.startedAt)]
        if !run.toolNames.isEmpty {
            parts.append("\(run.toolNames.count) 个工具")
        }
        if !models.isEmpty {
            parts.append("模型 " + models.joined(separator: "、"))
        }
        if let version = run.ledgerVersion {
            // 证据必须能对应到"当时那一版账本"——否则事后看到的是两版数据混在一起的结论。
            parts.append("账本 v\(version)")
        }
        if run.resumedFromCheckpoint {
            parts.append("从断点续跑")
        }
        let rows = tools.map { tool in
            let detail = AgentToolDetail(
                tool: tool.tool, argumentsJSON: tool.argumentsJSON, resultJSON: tool.resultJSON
            )
            return Row(
                tool: tool.tool, preview: detail.resultPreview(),
                hasArguments: detail.hasArguments, argumentsJSON: tool.argumentsJSON
            )
        }
        var note: String?
        if !run.usedAI {
            note = "这次没走成 AI 编排" + (run.degradedReason.map { "：\($0)" } ?? "")
        } else if let degraded = run.degradedReason {
            note = "降级原因：\(degraded)"
        }
        return AgentRunEvidence(headline: parts.joined(separator: " · "), rows: rows, degradedNote: note)
    }
}
