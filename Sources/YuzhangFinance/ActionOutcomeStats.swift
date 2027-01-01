import Foundation
import YuzhangDomain

// S3（PRD v3 P2）：**动作结果回流**。
//
// 代理不能"每次都是陌生人"：它自己做过的事（用户批准/撤销/不做/失败）必须影响下次：
// - 撤销率高 = 这类提议质量差 → 降权（少提、排在后面）；
// - 用户反复"不做" = 这类提议在打扰人 → 降权；
// - 失败率高 = 执行器/数据有问题 → **撤销自动授权**，退回逐次确认（并如实说明原因）。
//
// 注意边界（INV-15/INV-20）：结果回流只能改**提议的排序与授权建议**，
// 永远不能改账本事实、不能改历史、不能改硬约束。

public struct ActionOutcomeStats: Sendable, Equatable {
    public struct CapabilityStats: Sendable, Equatable {
        public let capability: ActionCapability
        /// 该能力的全部信封数（含仍在 proposed 的）。
        public let total: Int
        public let verified: Int
        public let revoked: Int
        /// 用户选择"不做"（proposed → expired）。
        public let dismissed: Int
        public let failed: Int

        public init(
            capability: ActionCapability, total: Int, verified: Int,
            revoked: Int, dismissed: Int, failed: Int
        ) {
            self.capability = capability
            self.total = total
            self.verified = verified
            self.revoked = revoked
            self.dismissed = dismissed
            self.failed = failed
        }

        /// 已结束的动作数（分母；proposed 不计入，避免"还没决定"污染比率）。
        public var settled: Int { verified + revoked + dismissed + failed }

        /// 撤销率（样本 <3 时 nil：不拿两个样本下结论）。
        public var revokeRate: Double? {
            guard settled >= 3 else { return nil }
            return Double(revoked) / Double(settled)
        }

        public var dismissRate: Double? {
            guard settled >= 3 else { return nil }
            return Double(dismissed) / Double(settled)
        }

        public var failureRate: Double? {
            guard settled >= 3 else { return nil }
            return Double(failed) / Double(settled)
        }

        /// 成功率（verified / settled），样本不足时 nil。
        public var successRate: Double? {
            guard settled >= 3 else { return nil }
            return Double(verified) / Double(settled)
        }
    }

    public let byCapability: [ActionCapability: CapabilityStats]

    public init(byCapability: [ActionCapability: CapabilityStats]) {
        self.byCapability = byCapability
    }

    public static func compute(from envelopes: [ActionEnvelope]) -> ActionOutcomeStats {
        var counters: [ActionCapability: (total: Int, verified: Int, revoked: Int, dismissed: Int, failed: Int)] = [:]
        for envelope in envelopes {
            var entry = counters[envelope.capability] ?? (0, 0, 0, 0, 0)
            entry.total += 1
            switch envelope.state {
            case .verified: entry.verified += 1
            case .revoked: entry.revoked += 1
            case .expired: entry.dismissed += 1
            case .failed: entry.failed += 1
            // 待核对：既不是成功也不是失败——不进任何计数、不进分母（结案后再算）。
            case .proposed, .authorized, .executing, .needsReview: break
            }
            counters[envelope.capability] = entry
        }
        var result: [ActionCapability: CapabilityStats] = [:]
        for (capability, entry) in counters {
            result[capability] = CapabilityStats(
                capability: capability, total: entry.total, verified: entry.verified,
                revoked: entry.revoked, dismissed: entry.dismissed, failed: entry.failed
            )
        }
        return ActionOutcomeStats(byCapability: result)
    }

    public func stats(for capability: ActionCapability) -> CapabilityStats? {
        byCapability[capability]
    }

    /// 候选排序权重（0.4…1.0）：撤销/失败/"不做"越多，越该往后排、少提。
    /// 没有足够样本时给 1.0（不冤枉新能力）。
    public func reliabilityWeight(for capability: ActionCapability) -> Double {
        guard let stats = byCapability[capability], stats.settled >= 3 else { return 1.0 }
        let penalty = 0.4 * (stats.revokeRate ?? 0)
            + 0.3 * (stats.failureRate ?? 0)
            + 0.3 * (stats.dismissRate ?? 0)
        return min(1.0, max(0.4, 1.0 - penalty))
    }

    /// 授权建议：自动执行是否还能继续。
    public func autonomyAdvice(for capability: ActionCapability) -> ActionAutonomyAdvice {
        guard let stats = byCapability[capability], stats.settled >= 4 else { return .keep }
        if let failureRate = stats.failureRate, failureRate >= 0.5 {
            return .pauseCapability(
                reason: "这类动作失败率 \(percent(failureRate))（\(stats.settled) 次里 \(stats.failed) 次）"
            )
        }
        if let revokeRate = stats.revokeRate, revokeRate >= 0.25 {
            return .requireConfirmation(
                reason: "这类动作被撤销过 \(percent(revokeRate))（\(stats.settled) 次里 \(stats.revoked) 次），先回到逐次确认"
            )
        }
        if let failureRate = stats.failureRate, failureRate >= 0.25 {
            return .requireConfirmation(
                reason: "这类动作失败过 \(percent(failureRate))（\(stats.settled) 次里 \(stats.failed) 次）"
            )
        }
        return .keep
    }

    private func percent(_ value: Double) -> String {
        String(format: "%.0f%%", value * 100)
    }
}

/// 授权建议（只影响"能不能自动执行"，不影响动作本身可否发起）。
public enum ActionAutonomyAdvice: Equatable, Sendable {
    /// 维持当前授权。
    case keep
    /// 退回逐次确认（撤销/失败率偏高）。
    case requireConfirmation(reason: String)
    /// 暂停该能力的自动执行（失败率极高），并在界面如实说明。
    case pauseCapability(reason: String)
}
