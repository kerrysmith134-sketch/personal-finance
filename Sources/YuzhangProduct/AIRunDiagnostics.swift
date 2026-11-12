import Foundation
import YuzhangDomain

// AI 运行记录的**可诊断化**（从"模型名 + 状态"升级为能回答"为什么失败"）。
//
// 背景：v2/v3 占位符契约上线后出现一类新失败——模型写不好模板（裸数字/坏槽位）。
// 这类失败对用户的表现是"AI 静默回落"，没有可观测性就只能靠猜。
// 此前「AI 运行记录」页只显示模型名 + 状态枚举：
//   · 分不清契约版本（这条跑的是 v1 旧防火墙还是 v2/v3 模板契约）；
//   · 失败原因直接漏英文枚举名（httpFailure(status: 401)）——项目既有教训
//     「不许把枚举名漏给用户」在这里同样适用。
//
// 放 Product 层：纯映射、无 IO，库层测试直接覆盖（App target 没有测试入口）。

/// AI 运行的展示诊断（状态文案 / 失败原因 / 契约徽章）。
public enum AIRunDiagnostics {

    // MARK: - 状态

    /// 状态的中文短文案。
    public static func statusLabel(_ run: AIRun) -> (text: String, isError: Bool) {
        switch run.status {
        case .running: return ("运行中", false)
        case .completed: return ("成功", false)
        case .failed: return ("失败", true)
        }
    }

    // MARK: - 失败原因

    /// 失败的人话原因。规则：
    ///   · 状态码 → 指向可行动的修复（401=Key、404=地址、429=额度）；
    ///   · 模板契约错误（fabricatedNumber / unknownSlot）→ 指向"模型没写好模板"——
    ///     这是 v2 特有失败类，必须与网络问题区分开；
    ///   · 其余 → 通用话术，不猜具体原因（猜错比不说更糟）。
    ///   · 任何路径都不漏英文枚举名给用户。
    public static func failureReason(_ run: AIRun) -> String {
        guard run.status == .failed else { return "" }
        let raw = run.error ?? ""

        if let range = raw.range(of: #"httpFailure\(status: (\d+)\)"#, options: .regularExpression) {
            let code = Int(raw[range].replacingOccurrences(of: #"\D"#, with: "", options: .regularExpression)) ?? 0
            switch code {
            case 401, 403: return "API Key 无效或已过期——到「我的 → 云端 AI」重新填写并测试连接"
            case 404: return "服务地址不对——检查「云端方式」里的 API 地址"
            case 429: return "被限流或免费额度用完——稍后再试，或更换服务商"
            case 500...599: return "模型服务端暂时故障——稍后再试"
            default: return "服务返回错误（\(code)）——稍后再试"
            }
        }

        if raw.contains("fabricatedNumber") {
            return "模型没按模板格式回答（写入了不存在的数字）——本次已退回本地结果"
        }
        if raw.contains("unknownSlot") || raw.contains("unclosedSlot") {
            return "模型用了无效的模板槽位——本次已退回本地结果"
        }
        if raw.contains("providerUnavailable") || raw.contains("URLError") {
            return "暂时连不上模型服务——检查网络后重试"
        }
        if raw.contains("schemaViolation") || raw.contains("malformedResponse") {
            return "模型返回的格式不对——本次已退回本地结果"
        }
        if raw.contains("refusal") {
            return "模型拒绝了这次请求——换个说法再试"
        }
        return "这次调用失败——已自动退回本地结果，不影响记账"
    }

    // MARK: - 契约徽章

    /// 提示词契约徽章：占位符模板家族（v2/v3）标出来——排查"回落率"时
    /// 第一眼要知道这条跑的是哪代契约。分类器是选择题+逐字防火墙，
    /// 不属于模板契约家族，不给徽章（避免暗示它有模板回落路径）。
    public static func contractBadge(promptVersion: String) -> String {
        let templateFamily: Set<String> = [
            "daily-insight-2", "action-proposal-3", "explain-v2",
            "agent-answer-v2",
        ]
        if templateFamily.contains(promptVersion) { return "模板契约" }
        // explain-v1 是旧数字防火墙契约，值得标注以便观察它是否还在被调用。
        if promptVersion.hasPrefix("explain-v1") { return "旧契约" }
        return ""
    }
}

// MARK: - 模板契约回落率（可观测性收口）

public extension AIRunDiagnostics {
    /// 近 N 天模板契约调用的统计摘要。
    ///
    /// 为什么只数模板家族：分类器（smart-categorize）走"选择题+逐字防火墙"，
    /// 失败语义完全不同，混进来会污染回落率读数。
    struct ContractStats {
        public let total: Int
        public let failed: Int
        /// 一行人话摘要；样本为空时 **nil**——没有样本就假装"0% 失败"
        /// 是在没数据时编结论，违反禁假精确。
        public var summary: String? {
            guard total > 0 else { return nil }
            if failed == 0 { return "近 \(total) 次模板调用全部成功" }
            return "近 \(total) 次模板调用中 \(failed) 次失败（已退回本地结果）"
        }
    }

    static func templateContractStats(
        in runs: [AIRun], now: Date, windowDays: Int = 7
    ) -> ContractStats {
        let cutoff = now.addingTimeInterval(-Double(windowDays) * 86_400)
        let templateFamily: Set<String> = [
            "daily-insight-2", "action-proposal-3", "explain-v2", "agent-answer-v2",
        ]
        let relevant = runs.filter {
            templateFamily.contains($0.promptVersion) && $0.startedAt >= cutoff
        }
        return ContractStats(
            total: relevant.count,
            failed: relevant.filter { $0.status == .failed }.count
        )
    }
}
