import Foundation

/// 一次工具调用的**可展示明细**（Ask 证据面板用）。
///
/// 为什么不再只显示工具名：用户看到"用了 3 个工具"并不能判断回答是否可信，
/// 需要能展开看到"工具拿到了什么"——这正是留痕（agent_tool_results）存在的意义。
public struct AgentToolDetail: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let tool: String
    public let argumentsJSON: String
    public let resultJSON: String

    public init(
        id: UUID = UUID(), tool: String,
        argumentsJSON: String = "{}", resultJSON: String
    ) {
        self.id = id
        self.tool = tool
        self.argumentsJSON = argumentsJSON
        self.resultJSON = resultJSON
    }

    /// 单行预览：折叠区里一行显示，不把长 JSON 挤满屏幕。
    public func resultPreview(limit: Int = 160) -> String {
        let collapsed = resultJSON
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    /// 参数是否为空（空参数的工具不显示"参数"一行）。
    public var hasArguments: Bool {
        let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        return !(trimmed.isEmpty || trimmed == "{}" || trimmed == "[]")
    }
}
