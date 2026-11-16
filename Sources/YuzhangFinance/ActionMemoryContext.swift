import Foundation
import YuzhangDomain

// S3（PRD v3 P2 ②）：**Memory 是代理的一等上下文**。
//
// 目标不是"多展示几条记忆"，而是让代理的提议**引用它记得的事**，并且：
// - 用户说过的硬偏好（"不要这类动作"）能**否决**提议，而不是被忽略；
// - "为什么这次不问你了"能回答清楚（收回过的记忆不再被用、被降级的能力退回确认）；
// - 引用可点开（EvidenceRef kind = .memory，id = memory key）。
//
// 边界（INV-15）：记忆只影响**提议与解释**，永远不改账本事实、不改历史。
// 相关性判定是确定性的（关键词/前缀规则），不经过模型（INV-02）。

public struct ActionMemoryContext: Sendable, Equatable {
    /// 否决理由（人话，UI 直接展示）。
    public struct Veto: Sendable, Equatable {
        public let memoryKey: String
        public let explanation: String
    }

    /// 只有"生效中"的记忆能参与：未撤销、未被取代、置信度 ≥ 0.5、未过期 scope。
    public let activeMemories: [MemoryItem]
    /// 用户收回过的记忆（用于"为什么不用这条"的解释）。
    public let revokedMemories: [MemoryItem]

    public init(memories: [MemoryItem], now: Date = Date()) {
        var active: [MemoryItem] = []
        var revoked: [MemoryItem] = []
        for item in memories {
            if item.isRevoked {
                revoked.append(item)
                continue
            }
            guard item.supersededBy == nil else { continue }
            guard item.confidence >= 0.5 else { continue }
            // scopeDays 过期不再参与（避免用一年前的行为解释今天）
            if item.scopeDays > 0,
               now.timeIntervalSince(item.createdAt) > Double(item.scopeDays) * 86_400 {
                continue
            }
            active.append(item)
        }
        activeMemories = active
        revokedMemories = revoked
    }

    // MARK: - 证据（引用记忆）

    /// 与这个动作相关的记忆（最多 2 条，作为证据引用）。
    ///
    /// 相关性规则（按能力，确定性）：
    /// - 预算调整：消费模式类记忆（`pattern.spending.*`）；
    /// - 建目标：收入规律类记忆（key 含 `income`）；
    /// - 批量改分类 / 订阅取消：文案里的关键词与记忆值有足够重叠（≥2 个双字片段）。
    public func evidence(
        for capability: ActionCapability, text: String
    ) -> [EvidenceRef] {
        let matched = activeMemories.filter { matches($0, capability: capability, text: text) }
        return matched.prefix(2).map { item in
            EvidenceRef(kind: .memory, id: item.key, label: item.value)
        }
    }

    /// 用户说过的硬偏好能否决这个能力：`preference.action.<capability>.disabled`
    /// 或 `preference.action.all.disabled`（用户明说"不要这类动作"）。
    public func veto(capability: ActionCapability, text: String) -> Veto? {
        let specific = "preference.action.\(capability.rawValue).disabled"
        let global = "preference.action.all.disabled"
        guard let item = activeMemories.first(where: {
            ($0.kind == .userStatement || $0.kind == .explicitPreference)
                && ($0.key == specific || $0.key == global)
        }) else { return nil }
        return Veto(
            memoryKey: item.key,
            explanation: "你说过「\(item.value)」，所以这次不自动提议；需要的话可以直接说「还是办吧」。"
        )
    }

    // MARK: - 可解释（"为什么这次不问你了"）

    /// 记忆层面的解释（最多 2 条）。
    public func explanations() -> [String] {
        var lines: [String] = []
        for item in revokedMemories.prefix(2) {
            lines.append("你收回过「\(item.value)」，它不再用这条来推断你。")
        }
        return lines
    }

    // MARK: - 相关性

    private func matches(
        _ item: MemoryItem, capability: ActionCapability, text: String
    ) -> Bool {
        switch capability {
        case .budgetAdjust:
            return item.key.hasPrefix("pattern.spending")
        case .goalCreate:
            return item.key.contains("income")
        case .categorizeBatch, .subscriptionMarkCancelled, .reminderCreate,
             .duplicateRefund, .missingBillBackfill:
            // 文案关键词重叠：把记忆值与候选文案都切成双字片段，命中 ≥2 才算相关
            // （单个双字片段太容易误配，例如「消费」）。
            let memoryBigrams = Self.bigrams(item.value)
            let textBigrams = Self.bigrams(text)
            guard !memoryBigrams.isEmpty, !textBigrams.isEmpty else { return false }
            return memoryBigrams.intersection(textBigrams).count >= 2
        }
    }

    /// 连续中文/字母数字片段切成双字（确定性、无分词依赖）。
    static func bigrams(_ text: String) -> Set<String> {
        var groups: [String] = []
        var current = ""
        for scalar in text.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar.value > 0x2E80 {
                current.unicodeScalars.append(scalar)
            } else {
                if !current.isEmpty { groups.append(current); current = "" }
            }
        }
        if !current.isEmpty { groups.append(current) }
        var result: Set<String> = []
        for group in groups {
            let chars = Array(group)
            guard chars.count >= 2 else { continue }
            for index in 0..<(chars.count - 1) {
                result.insert(String(chars[index...index + 1]))
            }
        }
        return result
    }
}

public extension ActionOutcomeStats {
    /// 授权降级/暂停的解释（"为什么这类动作不再自动执行"）。
    func explanations() -> [String] {
        var lines: [String] = []
        for (capability, _) in byCapability.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            switch autonomyAdvice(for: capability) {
            case .keep:
                continue
            case .requireConfirmation(let reason), .pauseCapability(let reason):
                lines.append("「\(capability.displayName)」：\(reason)")
            }
        }
        return Array(lines.prefix(3))
    }
}
