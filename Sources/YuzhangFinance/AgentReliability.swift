import Foundation
import YuzhangDomain

// S5（YuZhang 2.0 工程计划 §7-B）：**代理可靠性报告**。
//
// 把"代理干得怎么样"从散点（审计/统计）聚合成一页人话：
// 每类动作的成功/撤销/失败、最近的失败与撤销事件。
// 数据全部来自动作信封（可复核），不编造。

public struct AgentReliabilityReport: Sendable, Equatable {
    public struct Capability: Hashable, Sendable {
        public let capability: ActionCapability
        public let settled: Int
        public let successRate: Double?
        public let revokeRate: Double?
        public let failureRate: Double?
    }

    public let capabilities: [Capability]
    /// 最近的失败/撤销（人话，最多 `incidentLimit` 条）。
    public let incidents: [String]
    public let headline: String

    public static func compose(
        stats: ActionOutcomeStats,
        envelopes: [ActionEnvelope],
        incidentLimit: Int = 3
    ) -> AgentReliabilityReport {
        let capabilities = ActionCapability.allCases.compactMap { capability -> Capability? in
            guard let s = stats.stats(for: capability), s.settled > 0 else { return nil }
            return Capability(
                capability: capability, settled: s.settled,
                successRate: s.successRate, revokeRate: s.revokeRate,
                failureRate: s.failureRate
            )
        }
        // 待核对排在最前：它是唯一还需要人动手的一类（结果可能已生效但没确认）。
        let incidents = envelopes
            .filter { $0.state == .needsReview || $0.state == .failed || $0.state == .revoked }
            .sorted { a, b in
                if a.state == .needsReview && b.state != .needsReview { return true }
                if b.state == .needsReview && a.state != .needsReview { return false }
                return a.updatedAt > b.updatedAt
            }
            .prefix(incidentLimit)
            .map { envelope -> String in
                switch envelope.state {
                case .needsReview:
                    return "待核对：\(envelope.previewText)（结果未知，需要你确认）"
                case .failed:
                    return "没办成：\(envelope.previewText)（\(envelope.failureReason ?? "原因未知")）"
                default:
                    return "已撤销：\(envelope.previewText)"
                }
            }
        let headline: String
        let allSettled = capabilities.reduce(0) { $0 + $1.settled }
        if allSettled == 0 {
            headline = "还没有执行过代理动作。"
        } else {
            let verified = envelopes.filter { $0.state == .verified }.count
            let revoked = envelopes.filter { $0.state == .revoked }.count
            let failed = envelopes.filter { $0.state == .failed }.count
            let pending = envelopes.filter { $0.state == .needsReview }.count
            headline = "已执行 \(allSettled) 次：成功 \(verified)，撤销 \(revoked)，失败 \(failed)。"
                + (pending > 0 ? " 另有 \(pending) 个结果待你核对。" : "")
        }
        return AgentReliabilityReport(
            capabilities: capabilities, incidents: incidents, headline: headline
        )
    }
}
