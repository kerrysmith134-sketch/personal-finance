import Foundation
import YuzhangDomain
import YuzhangFinance
import YuzhangShared

// S1（PRD v3 / docs/37）：**确定性候选构建器**。
//
// 代理提议必须来自"可复算的事实"，而不是模型的一句话：
// 这里把引擎算出的建议（预算建议/分类建议/目标建议）变成结构化的 ActionCandidate，
// 再由上层 `ActionEnvelope.propose` 生成信封。LLM 不参与（INV-02/03）。
//
// 每个候选都自带：
// - 证据（用户能点开看"凭什么"）；
// - 影响预览（改什么、差多少）；
// - **稳定幂等键**（同一天反复刷新不会开出第二张决策卡）。

public struct ActionCandidate: Sendable, Equatable {
    public let capability: ActionCapability
    public let intent: String
    public let evidence: [EvidenceRef]
    public let impact: ActionImpact
    public let previewText: String
    public let autonomyLevel: String
    public let payloadJSON: String
    public let idempotencyKey: String

    public init(
        capability: ActionCapability, intent: String, evidence: [EvidenceRef],
        impact: ActionImpact, previewText: String, autonomyLevel: String,
        payloadJSON: String, idempotencyKey: String
    ) {
        self.capability = capability
        self.intent = intent
        self.evidence = evidence
        self.impact = impact
        self.previewText = previewText
        self.autonomyLevel = autonomyLevel
        self.payloadJSON = payloadJSON
        self.idempotencyKey = idempotencyKey
    }

    /// 变成可执行的执行信封（proposed）。
    public func envelope(at now: Date) throws -> ActionEnvelope {
        try ActionEnvelope.propose(
            capability: capability, intent: intent, evidence: evidence, impact: impact,
            previewText: previewText, autonomyLevel: autonomyLevel,
            payloadJSON: payloadJSON, idempotencyKey: idempotencyKey, at: now
        )
    }
}

public enum ActionCandidateBuilder {
    // MARK: - 预算（G1）

    /// 从预算建议生成候选。
    ///
    /// 只在"建议值与当前预算**明显不同**"时才提议（差异 <1% 视为已一致，不打扰）。
    /// 证据是建议引擎自己的解释 + 观察窗口——用户能点开看到"近 N 个月均支出"。
    public static func budgetAdjust(
        suggestion: BudgetSuggestion, currentBudgetMinor: Int64?
    ) -> ActionCandidate? {
        let target = suggestion.suggestedMinor
        guard target > 0 else { return nil }
        if let current = currentBudgetMinor {
            guard current > 0 else { return nil }
            let diff = target - current
            let relative = abs(Double(diff)) / Double(current)
            guard relative >= 0.01 else { return nil }   // 已基本一致：不打扰
        }
        let currentText = currentBudgetMinor.map { MoneyText.format(minor: $0) } ?? "未设置"
        let evidence = [
            EvidenceRef(
                kind: .fact, id: "budget-suggestion:\(suggestion.categoryID.rawValue.uuidString)",
                label: "近 \(suggestion.activeMonths) 个月「\(suggestion.categoryName)」月均支出约 \(MoneyText.format(minor: target))"
            ),
            EvidenceRef(
                kind: .fact, id: "budget-rule",
                label: suggestion.explanation
            ),
        ]
        let payload = """
        {"categoryID":"\(suggestion.categoryID.rawValue.uuidString)","monthlyMinor":\(target)}
        """
        let delta = target - (currentBudgetMinor ?? 0)
        return ActionCandidate(
            capability: .budgetAdjust,
            intent: "把「\(suggestion.categoryName)」月度预算调到 \(MoneyText.format(minor: target))",
            evidence: evidence,
            impact: ActionImpact(
                affectedCount: 1, amountMinorDelta: delta,
                summary: "「\(suggestion.categoryName)」预算 \(currentText) → \(MoneyText.format(minor: target))"
            ),
            previewText: "把「\(suggestion.categoryName)」月度预算从 \(currentText) 调到 \(MoneyText.format(minor: target))",
            autonomyLevel: "confirm",   // S1 一律需要确认
            payloadJSON: payload,
            idempotencyKey: "budget-adjust:\(suggestion.categoryID.rawValue.uuidString):\(target)"
        )
    }

    // MARK: - 批量改分类（G2）

    /// 从"同一目标分类下的多笔未分类交易"生成候选。
    ///
    /// 为什么按目标分类分组：批量动作的载荷只带**一个**目标分类（一次改一批），
    /// 不同目标的交易应分成不同提议，而不是让一次执行改出多种结果。
    public static func batchCategorize(
        target: CategoryRecord,
        transactionIDs: [TransactionID],
        previousCategories: [TransactionID: String?],
        learnedFrom: String? = nil
    ) -> ActionCandidate? {
        guard transactionIDs.count >= 2 else { return nil }   // 单笔不值得一张决策卡
        let ids = transactionIDs.map { "\"\($0.rawValue.uuidString)\"" }.joined(separator: ",")
        let payload = """
        {"transactionIDs":[\(ids)],"categoryID":"\(target.id.rawValue.uuidString)"}
        """
        let evidence = transactionIDs.prefix(3).map { id in
            let previous = previousCategories[id].flatMap { $0 } ?? "未分类"
            let reason = learnedFrom.map { "（学会的规则：\($0)）" } ?? ""
            return EvidenceRef(
                kind: .transaction, id: id.rawValue.uuidString,
                label: "这笔从「\(previous)」改为「\(target.name)」\(reason)"
            )
        }
        return ActionCandidate(
            capability: .categorizeBatch,
            intent: "把 \(transactionIDs.count) 笔账归到「\(target.name)」",
            evidence: Array(evidence),
            impact: ActionImpact(
                affectedCount: transactionIDs.count, amountMinorDelta: 0,
                summary: "\(transactionIDs.count) 笔交易的分类改为「\(target.name)」（金额不变）"
            ),
            previewText: "把 \(transactionIDs.count) 笔未分类的账归到「\(target.name)」",
            autonomyLevel: "confirm",
            payloadJSON: payload,
            idempotencyKey: "categorize-batch:\(target.id.rawValue.uuidString):\(transactionIDs.count)"
        )
    }

    // MARK: - 批量改分类：从"学会的映射"里找（G2 的 UI 入口）

    /// 扫描未分类支出，用**学习到的商户→分类映射**确定目标分类；
    /// 同一目标分类下攒够 ≥2 笔才提议（单笔不值得一张决策卡）。
    ///
    /// 为什么用学习映射而不是"随便猜一个"：证据必须是可解释的
    /// （"你之前把「瑞幸」归到咖啡饮品，这 2 笔也这么归"），否则用户不敢批准。
    public static func batchCategorizeFromLearnedMappings(
        transactions: [Transaction],
        merchantNames: [MerchantID: String],
        learnedMappings: [(merchant: String, category: String)],
        categories: [CategoryRecord]
    ) -> ActionCandidate? {
        let categoryIDByName = Dictionary(
            categories.map { ($0.name, $0.id) }, uniquingKeysWith: { first, _ in first }
        )
        // 归一化后的商户名 → 分类名（学习表里存的是归一化商户名）
        var categoryNameByNormalizedMerchant: [String: String] = [:]
        for mapping in learnedMappings {
            categoryNameByNormalizedMerchant[MerchantNormalizer.normalize(mapping.merchant)] = mapping.category
        }
        var groups: [CategoryID: [(id: TransactionID, previous: String?)]] = [:]
        for transaction in transactions {
            guard transaction.countsTowardTotals,
                  transaction.type == .expense,
                  transaction.categoryID == nil,
                  let merchantID = transaction.merchantID,
                  let merchantName = merchantNames[merchantID] else { continue }
            let normalized = MerchantNormalizer.normalize(merchantName)
            guard let categoryName = categoryNameByNormalizedMerchant[normalized],
                  let categoryID = categoryIDByName[categoryName] else { continue }
            groups[categoryID, default: []].append((id: transaction.id, previous: nil))
        }
        // 挑"能归集的最多那一组"（同分时按 id 稳定排序，避免每次刷新换一张卡）
        let best = groups
            .map { (categoryID: $0.key, entries: $0.value) }
            .sorted { lhs, rhs in
                if lhs.entries.count != rhs.entries.count { return lhs.entries.count > rhs.entries.count }
                return lhs.categoryID.rawValue.uuidString < rhs.categoryID.rawValue.uuidString
            }
            .first
        guard let best, let target = categories.first(where: { $0.id == best.categoryID }) else { return nil }
        return batchCategorize(
            target: target,
            transactionIDs: best.entries.map(\.id),
            previousCategories: Dictionary(
                uniqueKeysWithValues: best.entries.map { ($0.id, $0.previous) }
            ),
            learnedFrom: "学会的商户映射"
        )
    }

    // MARK: - 建目标（G3）

    /// 从"结余能力"生成一个目标候选。
    ///
    /// 只有在**有稳定收入模型、且当月净结余为正**时才提议——否则"劝你存钱"是空洞的。
    public static func goalCreate(
        name: String, targetMinor: Int64, currency: CurrencyCode,
        monthlySurplusMinor: Int64, monthsToGoal: Int
    ) -> ActionCandidate? {
        guard targetMinor > 0, monthlySurplusMinor > 0, monthsToGoal > 0 else { return nil }
        // 载荷用 Codable 编码：币种代码不拼进字符串（项目卫生规则），也让 JSON 转义天然正确。
        struct GoalPayload: Codable {
            let name: String
            let targetMinor: Int64
            let currency: String
        }
        let payload = (try? JSONEncoder().encode(GoalPayload(
            name: name, targetMinor: targetMinor, currency: currency.rawValue
        ))).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return ActionCandidate(
            capability: .goalCreate,
            intent: "建一个「\(name)」目标：\(MoneyText.format(minor: targetMinor))",
            evidence: [
                EvidenceRef(
                    kind: .fact, id: "surplus-fact",
                    label: "近 3 个月月均结余约 \(MoneyText.format(minor: monthlySurplusMinor))"
                ),
            ],
            impact: ActionImpact(
                affectedCount: 1, amountMinorDelta: targetMinor,
                summary: "新增目标「\(name)」：按当前结余约 \(monthsToGoal) 个月可达成"
            ),
            previewText: "建一个「\(name)」目标（\(MoneyText.format(minor: targetMinor))，约 \(monthsToGoal) 个月）",
            autonomyLevel: "confirm",
            payloadJSON: payload,
            idempotencyKey: "goal-create:\(name):\(targetMinor)"
        )
    }
}

// MARK: - 用户明确指令的候选（语音/文字"存 3 万旅行基金"）

extension ActionCandidateBuilder {
    /// 用户**明确说**要建目标时使用：不要求"有结余才建议"（那是主动建议的闸门，
    /// 不该拦住用户的直接指令），但仍要求金额/名字合法。
    ///
    /// 幂等键按 120 秒桶派生：两分钟内重复说 = 同一个目标（防双击）；
    /// 两分钟后再说 = 用户真想再建一个。
    public static func goalCreateExplicit(
        name: String, targetMinor: Int64, currency: CurrencyCode,
        requestText: String, at now: Date
    ) -> ActionCandidate? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, targetMinor > 0 else { return nil }
        struct GoalPayload: Codable {
            let name: String
            let targetMinor: Int64
            let currency: String
        }
        let payload = (try? JSONEncoder().encode(GoalPayload(
            name: trimmed, targetMinor: targetMinor, currency: currency.rawValue
        ))).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let bucket = Int(now.timeIntervalSince1970 / 120)
        return ActionCandidate(
            capability: .goalCreate,
            intent: "建一个「\(trimmed)」目标：\(YZMoney.format(minor: targetMinor))",
            evidence: [
                EvidenceRef(
                    kind: .fact, id: "user-request",
                    label: "你的原话：「\(requestText)」"
                ),
            ],
            impact: ActionImpact(
                affectedCount: 1, amountMinorDelta: targetMinor,
                summary: "新增目标「\(trimmed)」（\(YZMoney.format(minor: targetMinor))）"
            ),
            previewText: "建一个「\(trimmed)」目标（\(YZMoney.format(minor: targetMinor))）",
            autonomyLevel: "confirm",
            payloadJSON: payload,
            idempotencyKey: "goal-voice:\(trimmed):\(targetMinor):\(bucket)"
        )
    }
}

/// 金额文案（Product 内已有 MoneyText？这里用唯一实现，避免多套格式）。
private enum MoneyText {
    static func format(minor: Int64) -> String {
        YZMoney.format(minor: minor)
    }
}

// MARK: - 订阅已取消（S2：结果导向）

extension ActionCandidateBuilder {
    /// 从"检测到已经不再扣款的订阅"生成候选：请用户确认已取消，之后由引擎验证。
    ///
    /// 只有在**证据足够**时才提议：周期明确、金额明确、且下一次扣款日已过 + 宽限期
    /// （调用方保证；builder 只负责形成候选）。
    public static func subscriptionMarkCancelled(
        series: RecurringSeries, merchantName: String, now: Date
    ) -> ActionCandidate? {
        guard series.kind == .subscription,
              let record = SubscriptionCancellation.from(
                  series: series, merchantName: merchantName, now: now
              ) else { return nil }
        struct Payload: Codable {
            let cancellationID: String
            let merchantID: String
            let merchantName: String
            let amountMinor: Int64
            let currency: String
            let intervalDays: Int
            let cancelledAt: Date
            let expectedNextChargeAt: Date
        }
        let payload = (try? JSONEncoder().encode(Payload(
            cancellationID: record.id.rawValue.uuidString,
            merchantID: record.merchantID.rawValue.uuidString,
            merchantName: record.merchantName,
            amountMinor: record.amountMinor,
            currency: record.currency.rawValue,
            intervalDays: record.intervalDays,
            cancelledAt: record.cancelledAt,
            expectedNextChargeAt: record.expectedNextChargeAt
        ))).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let annual = SubscriptionCancellationEngine.annualSaving(of: record)
        let annualText = record.currency == .cny ? YZMoney.format(minor: annual) : "一笔年费"
        let dayText = DateText.monthDay(record.expectedNextChargeAt, timeZone: .current)
        return ActionCandidate(
            capability: .subscriptionMarkCancelled,
            intent: "记录「\(merchantName)」已取消，并验证扣款是否消失",
            evidence: [
                EvidenceRef(
                    kind: .fact, id: "recurring:\(record.merchantID.rawValue.uuidString)",
                    label: "此前每 \(record.intervalDays) 天扣款一次；下次本应 \(dayText) 扣款，但没有出现"
                ),
            ],
            impact: ActionImpact(
                affectedCount: 1, amountMinorDelta: annual,
                summary: "确认后一年预计少花 \(annualText)（以账本无扣款为准）"
            ),
            previewText: "「\(merchantName)」好像已经取消成功了，要不要记下来？",
            autonomyLevel: "confirm",
            payloadJSON: payload,
            idempotencyKey: "subscription-cancel:\(record.merchantID.rawValue.uuidString)"
        )
    }
}
