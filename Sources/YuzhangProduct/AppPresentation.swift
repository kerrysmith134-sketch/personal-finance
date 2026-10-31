import Foundation
import YuzhangDomain
import YuzhangFinance

// **交互层的展示映射**（从 App 层抽出来，为了**可测**）。
//
// ## 为什么单独一个文件
//
// 这些是"内部取值 → 用户看到的东西"的映射。它们有两个特点：
//   1. **漏一个 key 就静默显示错**（没有编译错、没有崩溃，只是图标/文案不对）；
//   2. 而 App 层此前**没有测试目标**，所以只能靠用户撞出来。
//
// 抽到这里之后，可以**遍历全部真实取值**做覆盖检查——这是"不再让用户当测试员"的具体做法。

public enum AppPresentation {
    // MARK: 提醒的来源 → 图标

    /// 所有**实际会用到的**来源取值（与 App 层构造候选处一致）。
    ///
    /// 为什么要显式列出：测试要遍历它，断言每个都有**自己的**图标。
    /// 只写 default 分支的话，新来源会静默用默认图标，
    /// 于是一个"预算提醒"看起来和"未知提醒"一模一样。
    public static let knownCandidateSources = [
        "planning", "lifeEvent", "recurring", "cashFlowTimeline", "budget", "debug",
    ]

    /// 来源 → SF Symbol。
    public static func icon(forCandidateSource source: String) -> String {
        switch source {
        case "planning": return "flag.badge.ellipsis"
        case "lifeEvent": return "exclamationmark.triangle.fill"
        case "recurring": return "repeat.circle.fill"
        case "cashFlowTimeline": return "chart.line.downtrend.xyaxis"
        // 此前缺失：`budget` 会落到默认 sparkle，与"未知来源"同一图标
        // （实测：App 里确实在用 "budget"）。
        case "budget": return "gauge.with.needle"
        // U3 QA 钩子：debugForceNudge 的验收候选（Release 里物理不存在，
        // 但映射必须登记——否则门禁会把"登记缺失"误报成"新提醒类型没注册"）。
        case "debug": return "hammer.fill"
        default: return "sparkle"
        }
    }

    /// 来源是否是**已知**的（未知意味着"该补映射了"，界面仍能用默认图标兜住）。
    public static func isKnownCandidateSource(_ source: String) -> Bool {
        knownCandidateSources.contains(source)
    }

    // MARK: 优先级 → 语义色名

    /// 优先级 → 语义色名（由视图层映射到具体 Color）。
    ///
    /// **穷举 enum，不用 default**：这样以后加优先级档位时编译器会提醒，
    /// 而不是静默落进某个默认色（那会让 P0 看起来像 P4）。
    public static func tintName(for priority: PriorityLevel) -> String {
        switch priority {
        case .p0: return "red"
        case .p1: return "orange"
        case .p2: return "indigo"
        case .p3: return "teal"
        case .p4: return "gray"
        }
    }

    // MARK: 降级原因 → 人话

    /// 降级原因（内部代码）→ 给用户的一句话。
    ///
    /// **未知原因原样返回**：宁可显示内部代码，也不要编一句可能不准确的话
    /// （诊断信息失真的代价比"看起来不精致"大得多）。
    public static func degradedReasonText(_ reason: String) -> String {
        switch reason {
        case "deadline": return "等模型回话超时"
        case "firewall": return "模型的回答里有账本对不上的数字，已拦下"
        case "planning failed": return "模型没能挑出要查的数据"
        case "composing failed": return "模型没能把结果说成一句话"
        case "已取消": return "这次查询被取消了"
        default: return reason
        }
    }

    /// 所有**已翻译**的降级原因（测试遍历它，断言没有漏翻译的）。
    public static let knownDegradedReasons = [
        "deadline", "firewall", "planning failed", "composing failed", "已取消",
    ]

    // MARK: 云端 AI 路由 → 给用户的一句话

    /// 「我需要自己申请 Key 吗」——用户最关心的那件事。
    ///
    /// 抽出来的理由：这是**隐私/成本承诺的可见面**（"用谁的模型、要不要花钱"），
    /// 而它此前直接读 UserDefaults 与单例，导致**测不到**。
    /// 现在把三个客观状态作为输入，行为就完全可测了。
    ///
    /// 顺序是刻意的：**PCC 免费可用时先说它**——否则用户会以为必须自己配 Key。
    public static func cloudRouteSummary(
        pccAvailable: Bool, cloudEnabled: Bool, hasAPIKey: Bool
    ) -> String {
        if pccAvailable { return "Apple 免费云端模型" }
        if cloudEnabled && hasAPIKey { return "你自己的 API Key" }
        if cloudEnabled { return "未配置 Key（只走本机）" }
        return "未开启（完全离线）"
    }

    /// 完整说明（诊断/排查用，含 PCC 不可用的具体原因）。
    public static func cloudRouteDescription(
        pccAvailable: Bool, pccUnavailableMessage: String?,
        cloudEnabled: Bool, hasAPIKey: Bool, model: String
    ) -> String {
        if pccAvailable { return "Apple 免费云端模型（无需 Key）" }
        if cloudEnabled && hasAPIKey { return "你自己的 API Key（\(model)）" }
        if cloudEnabled, let pccUnavailableMessage { return pccUnavailableMessage }
        return cloudEnabled ? "未配置（缺少 API Key，当前只走本机）" : "未开启（完全离线）"
    }

    // MARK: 交易类型 → 人话

    public static func typeLabel(_ type: TransactionType) -> String {
        switch type {
        case .expense: return "支出"
        case .income: return "收入"
        case .transfer: return "转账"
        case .refund: return "退款"
        case .adjustment: return "余额校准"
        }
    }

    // MARK: 日期

    /// 「M月d日」——提醒/证据里指"是哪一天"。
    public static func shortDateLabel(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = timeZone
        formatter.dateFormat = "M月d日"
        return formatter.string(from: date)
    }
}
