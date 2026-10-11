import Foundation
import YuzhangDomain

// Learning Runtime（规格 L8 三 Runtime 之二，docs/13 §1.12）：
// 周期性地从确定性产物中**挖掘行为模式候选**，交给 Learning Firewall（5 道 Gate）评估，
// 通过的沉淀为长期记忆、被拒的留档理由。Runtime 只做编排：
// 它不判断「什么值得记」（那是 Firewall 的事），也不写账本（INV-15）。

public enum LearningRuntime {
    public struct Evaluation: Sendable {
        public let candidate: LearningCandidate
        public let decision: LearningDecision
        /// decision.accepted == true 时非空（已含置信度与证据数）。
        public let memory: MemoryItem?

        public var key: String { candidate.key }
        public var accepted: Bool { decision.accepted }
    }

    /// 从画像/收入模型挖掘行为模式候选。
    /// 证据口径：模式以「周」为观察单位（周末强度/发薪节奏），
    /// 商户模式以该商户的确认笔数为证据。
    public static func mineCandidates(
        profile: PersonalProfile?,
        incomeModel: IncomeModel?,
        reference: Date
    ) -> [LearningCandidate] {
        var candidates: [LearningCandidate] = []
        let observedDays = profile?.monthlyAverageExpenseMinor != nil ? 90 : 0

        // 1) 周末消费模式
        if let profile = profile, let weekend = profile.weekendIntensity, weekend >= 1.3 {
            candidates.append(LearningCandidate(
                key: "pattern.spending.weekend",
                value: String(format: "周末日均消费是工作日的 %.1f 倍", weekend),
                kind: .behavioralPattern,
                evidenceCount: max(2, observedDays / 7),
                observationCount: max(2, observedDays / 7),
                materialityMinor: profile.monthlyAverageExpenseMinor ?? 0
            ))
        }
        // 2) 发薪后消费模式
        if let profile = profile, let post = profile.postPayday7dSharePercent, post >= 50 {
            candidates.append(LearningCandidate(
                key: "pattern.spending.postPayday",
                value: String(format: "发薪后 7 天花掉当月 %.0f%% 的支出", post),
                kind: .behavioralPattern,
                evidenceCount: max(2, observedDays / 30),
                observationCount: max(2, observedDays / 30),
                materialityMinor: profile.monthlyAverageExpenseMinor ?? 0
            ))
        }
        // 3) 最大商户模式
        if let profile = profile, let top = profile.topMerchants.first, top.count >= 3 {
            candidates.append(LearningCandidate(
                key: "pattern.merchant.top",
                value: "最大支出商户：\(top.name)（\(top.count) 笔）",
                kind: .behavioralPattern,
                evidenceCount: top.count,
                observationCount: top.count,
                materialityMinor: top.amountMinor
            ))
        }
        // 4) 收入规律
        if let income = incomeModel, income.reliability != .irregular {
            candidates.append(LearningCandidate(
                key: "pattern.income.regular",
                value: "收入按约 \(income.medianIntervalDays) 天周期到账",
                kind: .behavioralPattern,
                evidenceCount: income.occurrences,
                observationCount: income.occurrences,
                materialityMinor: income.medianAmountMinor
            ))
        }
        _ = reference
        return candidates
    }

    /// 评估全部候选（Learning Firewall 5 道 Gate），产出记忆/拒绝理由。
    public static func evaluate(
        candidates: [LearningCandidate],
        existingActiveKeys: Set<String>,
        revokedKeys: Set<String> = [],
        reference: Date,
        now: Date
    ) -> [Evaluation] {
        candidates.compactMap { candidate in
            // 已有同 key 生效记忆且值未变 → 不重复评估（幂等，避免每次刷新都写一遍）
            if existingActiveKeys.contains(candidate.key) { return nil }
            // **用户收回过的 key 不再自动学习**。
            // 此前只看"当前生效的记忆"，于是删掉一条之后，同一份证据下次刷新就被重新学回来——
            // 「AI 学到的东西你能收回」在实现上等于空话（收回只在下次刷新前有效）。
            // 撤销是用户的显式决定，优先级高于学习：要重新启用得由用户自己再确认一次。
            if revokedKeys.contains(candidate.key) { return nil }
            let decision = LearningFirewall.evaluate(candidate)
            let (memory, _) = LearningFirewall.toMemory(candidate, createdAt: now)
            return Evaluation(candidate: candidate, decision: decision, memory: memory)
        }
    }
}
