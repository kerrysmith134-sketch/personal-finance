import Foundation

// UX 重构（docs/47 §3）：全局助手只有一个输入框——用户不需要先理解 Agent 名字或选择模式。
// 这里做**确定性意图路由**（不调模型、不猜）：
//   · tell：有金额/记账动词、且不是问题 → 走记账流程（先形成草稿再确认入账）
//   · delegate：明确的委托语气（帮我/替我/以后/记得/提醒/取消/改成/调到…）→ 走委托流程
//   · ask：疑问（多少/为什么/该不该/如果/？…）或兜底 → 走询问（确定性引擎 + 证据）
// 路由只决定"进哪条路"；写账本仍然只经 Ledger Write Path / Action Kernel。

public enum GlobalAssistantIntent: String, CaseIterable, Equatable, Sendable {
    case tell
    case ask
    case delegate

    public var title: String {
        switch self {
        case .tell: return "记账"
        case .ask: return "询问"
        case .delegate: return "委托"
        }
    }

    public var icon: YZIconName {
        switch self {
        case .tell: return .agentBrief
        case .ask: return .ask
        case .delegate: return .delegate
        }
    }

    /// 给用户的一个示例（在空态提示里用，不替他做决定）。
    public var example: String {
        switch self {
        case .tell: return "咖啡 35"
        case .ask: return "这个月还能花多少？"
        case .delegate: return "帮我把餐饮预算调到 2000"
        }
    }
}

public enum GlobalAssistantRouter {
    /// 疑问标记：出现任何一个都按「询问」处理（问题里的数字是问题的一部分，不是一笔账）。
    static let questionMarkers = [
        "？", "?", "吗", "为什么", "为啥", "多少", "怎么", "怎样", "能不能", "可不可以",
        "该不该", "要不要", "如果", "会不会", "会怎样", "什么", "哪个", "哪一", "多久", "几天", "行不行",
        // 英文疑问词（英文输入里带数字的问句不能被当成一笔账）
        "why", "how much", "how many", "how can", "should ", "can i", "what ", "when ", "where ", "which ",
    ]

    /// 委托标记：明确的"让语账替我做/记住/改设置"语气。
    static let delegateMarkers = [
        "帮我", "替我", "以后", "下次", "记得", "记住", "提醒", "取消", "停掉", "退订",
        "删除", "删掉", "改成", "改到", "调到", "调成", "设为", "设置成", "自动",
    ]

    /// 记账动词（没有金额时也能认出来是"要记账"）。
    static let tellMarkers = [
        "记一笔", "记账", "花了", "买了", "付了", "收到", "到账", "转了", "吃了", "喝了", "打车",
    ]

    public static func intent(for raw: String) -> GlobalAssistantIntent {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .ask }
        if questionMarkers.contains(where: text.contains) { return .ask }
        // 显式记账动词优先于「帮我」：「帮我记一笔午饭 30」是记账，不是委托。
        if tellMarkers.contains(where: text.contains) { return .tell }
        if delegateMarkers.contains(where: text.contains) { return .delegate }
        let hasDigit = text.rangeOfCharacter(from: .decimalDigits) != nil
        return hasDigit ? .tell : .ask
    }
}
