import Foundation

// 洞见（从事件流中"挖"出来的规律）+ 提案（把洞见变成行为改变）+ 回测（验证真的改进了）。
//
// ## 为什么必须区分这三件事
//
//   · **洞见**是"我认为我发现了一个规律"——它可能是错的；
//   · **提案**是"所以我建议这样改"——它可能有害；
//   · **回测**是"改完之后错误真的少了吗"——**这是唯一能证伪前面两者的东西**。
//
// 把三者混成一个"AI 学会了 X"，就永远无法回答"学错了怎么办"。
// 所以：洞见必须带**样本量与反例**，提案必须**可撤销**，回测必须能说"没改进"。

// MARK: - 洞见

/// 一条从行为中挖出的规律。
public struct Insight: Hashable, Sendable, Identifiable {
    public let id: String
    /// 一句话结论（给用户看，必须是人话，不出现内部字段名）。
    public let statement: String
    public let kind: Kind
    /// 支持它的观察数（分母）。
    public let observations: Int
    /// 支持它的"出问题"次数（分子）。**必须一起给**——
    /// 只给比例的洞见无法判断可信度（"100% 出错"可能只是 1 次观察）。
    public let occurrences: Int
    /// 明确**与结论相反**的次数（反例）。有反例不是否决，但必须看见它。
    public let counterexamples: Int
    public let confidence: Double
    public let proposal: Proposal?

    public init(
        id: String, statement: String, kind: Kind,
        observations: Int, occurrences: Int, counterexamples: Int,
        confidence: Double, proposal: Proposal?
    ) {
        self.id = id
        self.statement = statement
        self.kind = kind
        self.observations = observations
        self.occurrences = occurrences
        self.counterexamples = counterexamples
        self.confidence = confidence
        self.proposal = proposal
    }

    /// 出错率（无观察时返回 0，不是 NaN）。
    public var rate: Double {
        observations > 0 ? Double(occurrences) / Double(observations) : 0
    }

    public enum Kind: String, Sendable {
        /// 某种输入方式在某字段上容易出错（"说话记金额不如打字准"）。
        case modalityWeakness
        /// 某个字段被反复纠正（说明该字段的解析需要改进）。
        case fieldWeakness
        /// 学到了的映射被反复推翻（说明学错了，该收窄）。
        case learnedMappingUnstable
        /// 用户高度一致的做法（可以直接当作默认）。
        case consistentHabit
    }

    /// 把洞见变成**可执行**的改变（不变量 2：只有行为改变才叫学习）。
    public struct Proposal: Hashable, Sendable {
        public let action: Action
        /// 预期效果（用于回测：改完之后该指标应当下降）。
        public let expectedEffect: ExpectedEffect
        /// 期望效果的量化目标（例如"语音金额出错率降到 20% 以下"）。
        public let target: Double
        /// **不可撤销的提案一律不接受**（不变量 3）。这里恒为 true，是个断言位。
        public let isReversible: Bool
        /// 回测时要核对的字段（路由类提案需要；其它可为空）。
        public let measuredField: String?

        public init(
            action: Action, expectedEffect: ExpectedEffect, target: Double,
            isReversible: Bool = true, measuredField: String? = nil
        ) {
            self.action = action
            self.expectedEffect = expectedEffect
            self.target = target
            self.isReversible = isReversible
            self.measuredField = measuredField
        }

        /// 这次采纳现在真的会改变行为吗（委托给 `Action.isWiredUp`）。
        public var isWiredUp: Bool { action.isWiredUp }

        /// 给用户看的一句话：这次采纳现在会不会改变行为。
        public var effectivenessNote: String {
            action.isWiredUp
                ? "这条会立刻生效。"
                : "目前只**记录**这次采纳，改行为的通道还没接线——"
                    + "所以接下来看到「没看到改进」是正常的（不是白费）。"
        }

        public enum Action: Hashable, Sendable {
            /// 只提示用户（最低风险；不改任何行为，所以严格说它只是建议）。
            case inform
            /// 改变录入界面的默认输入方式或提示（例如语音记账时提示"金额确认一下"）。
            case adjustCapture(method: String)
            /// 改变模型路由（例如该字段一律先走端侧）。
            case adjustRouting(field: String, tier: String)
            /// 收窄一条已学到的映射（它被反复推翻）。
            case narrowLearnedMapping(keyword: String)
            /// 提交给 Learning Firewall 的长期记忆候选。
            case proposeMemory(key: String)
        }

        public enum ExpectedEffect: String, Hashable, Sendable {
            case fieldCorrectionRate = "field-correction-rate"
            case modalityCorrectionRate = "modality-correction-rate"
            case mappingRevertRate = "mapping-revert-rate"

            /// 该效果对应的观测口径说明（回测时要按同一口径再算一次）。
            public var measuredBy: String {
                switch self {
                case .fieldCorrectionRate: return "同一字段在改动后被纠正的比例"
                case .modalityCorrectionRate: return "同一输入方式在改动后被纠正的比例"
                case .mappingRevertRate: return "学到该映射后被用户推翻的比例"
                }
            }
        }
    }
}

// MARK: - 矿工（洞见的产生）

public enum InsightEngine {
    /// 结论门槛：**样本太少不下结论**。
    ///
    /// 为什么必须卡这个：3 次观察里错 2 次是 67%，听起来很严重，
    /// 但换一批样本可能就变成 0%。在小样本上下结论是"自学习系统"最典型的自欺方式。
    public static let minObservations = 8
    /// 结论门槛：出错**多于**不出错，才值得改行为。
    ///
    /// 为什么是 50% 而不是"高于某个小数"：把 `minRate = 0.3` 与"反例不多过正例"
    /// 放在一起会**自相矛盾**——出错率一旦高于 50%，反例必然少于正例，
    /// 于是 `minRate` 那一条根本不会被单独触发（实测踩到：40% 出错率被反例判据否掉，
    /// 而 30% 的门槛形同虚设）。所以真正的判据只有一条：
    /// **出错比不出错多，才叫弱点**；误差在噪声范围内的（例如 4/10）
    /// 应当继续观察而不是下结论。
    public static let minRate = 0.5
    /// 结论门槛：**反例不得多过正例**。
    ///
    /// 措辞很要紧：一半对一半（50%）仍然是"出错和没出错一样多"，
    /// 这时的正确动作是**继续观察**，但**可以说**（轮次实测：把门槛写成
    /// `反例/总数 < 0.5` 会误杀 50% 出错率这个恰好最有代表性的情形）。
    /// 只有当反例**严格多于**正例时，规律才站不住。
    public static let maxCounterexampleRatio = 0.5

    /// 分类变化若来自"学到的词"，字段名会带上归属（形如 `category#单车`）。
    ///
    /// 用一个可解析的字段名而不是新开一个结构：`FieldChange` 是"字段级变化"，
    /// 而"这条分类建议来自哪个学到的词"**正好是字段的身份的一部分**——
    /// 不然挖矿时无法把"学到的词被推翻"与"内置词典判错"分开（两者该收到完全不同的处置）。
    public static func fieldName(_ field: String, learnedKeyword: String?) -> String {
        guard let learnedKeyword, !learnedKeyword.isEmpty else { return field }
        return "\(field)#\(learnedKeyword)"
    }

    /// 从字段名里拆出（基础字段, 学到的词）。
    public static func parseField(_ field: String) -> (field: String, learnedKeyword: String?) {
        guard let index = field.firstIndex(of: "#") else { return (field, nil) }
        return (String(field[field.startIndex..<index]), String(field[field.index(after: index)...]))
    }

    /// 从事件流挖洞见。**纯函数**：同样的输入永远得到同样的洞见（可复现、可回归）。
    ///
    /// - Parameter appliedChanges: 已生效的改动（洞见 id → 生效时刻）。
    ///
    /// **为什么必须传它**：把"改动前"与"改动后"的观察混在一起算，会得出自相矛盾的结论——
    /// 一个已经修好的弱点（改前 8/12 错、改后 1/10 错）混起来是 9/22 = 41%，
    /// 反例占比 59% 压过正例，于是洞见被门槛否决，**看起来像"这个问题不存在"**；
    /// 而同一批数据在 `Backtester` 里却判定"改动有效"。
    /// 两个判断在同一份数据上，一个说"没问题"、一个说"修好了"——那就是含糊。
    ///
    /// 修法：已生效改动的**作用域内**（同字段 / 同模态）只看生效之后的观察——
    /// `mine` 回答的是"**现在**还有什么问题"；历史问题由回测负责叙述（它已经修好了）。
    /// 作用域外的观察一律保留（切分不该无缘无故丢样本）。
    public static func mine(
        events: [LearningEvent],
        appliedChanges: [String: Date] = [:]
    ) -> [Insight] {
        guard !appliedChanges.isEmpty else { return mineUnscoped(events: events) }

        var fieldAppliedAt: [String: Date] = [:]
        var modalityAppliedAt: [LearningEvent.Modality: Date] = [:]
        for (insightID, appliedAt) in appliedChanges {
            let parts = insightID.split(separator: ".").map(String.init)
            if parts.count == 2, parts[0] == "field" {
                fieldAppliedAt[parts[1]] = max(fieldAppliedAt[parts[1]] ?? .distantPast, appliedAt)
            }
            if parts.count >= 3, parts[0] == "modality",
               let modality = LearningEvent.Modality(rawValue: parts[1]) {
                modalityAppliedAt[modality] = max(modalityAppliedAt[modality] ?? .distantPast, appliedAt)
            }
        }

        // 逐条观察判断：**只排除"该改动作用域内、且发生在改动之前"的观察**。
        // 注意不能因为"这条出过错"就排除——没出错的观察是对照组，丢了就没法算比率。
        func scoped(_ event: LearningEvent, field: String) -> Bool {
            if let appliedAt = fieldAppliedAt[field], event.occurredAt < appliedAt { return false }
            if let appliedAt = modalityAppliedAt[event.modality], event.occurredAt < appliedAt { return false }
            return true
        }
        let kept = events.filter { event in
            for change in event.changes where change.origin == .aiPrediction {
                if !scoped(event, field: change.field) { return false }
            }
            return true
        }
        guard !kept.isEmpty else { return mineUnscoped(events: events) }
        return mineUnscoped(events: kept)
    }

    static func mineUnscoped(events: [LearningEvent]) -> [Insight] {
        var insights: [Insight] = []
        insights.append(contentsOf: modalityWeaknesses(events))
        insights.append(contentsOf: fieldWeaknesses(events))
        insights.append(contentsOf: learnedMappingInstability(events))
        // 按证据强度排序：观察数多、出错率高的先（用户先看到最可信的）
        return insights.sorted {
            if $0.observations != $1.observations { return $0.observations > $1.observations }
            return $0.rate > $1.rate
        }
    }

    /// 「哪种输入方式容易错」——用户明确提到的那个维度。
    static func modalityWeaknesses(_ events: [LearningEvent]) -> [Insight] {
        var byModality: [LearningEvent.Modality: (total: Int, bad: Int, fields: [String: Int])] = [:]
        for event in events {
            // 分母：所有"AI 参与了"的事件；分子：其中被纠正的
            guard event.changes.contains(where: { $0.origin == .aiPrediction }) else { continue }
            var entry = byModality[event.modality] ?? (0, 0, [:])
            entry.total += 1
            if event.isCorrection {
                entry.bad += 1
                for field in event.correctedFields { entry.fields[field, default: 0] += 1 }
            }
            byModality[event.modality] = entry
        }
        return byModality.compactMap { modality, entry -> Insight? in
            let rate = Double(entry.bad) / Double(entry.total)
            guard entry.total >= minObservations, rate >= minRate else { return nil }
            let worstField = entry.fields.max { $0.value < $1.value }?.key
            let counterexamples = entry.total - entry.bad
            guard Double(counterexamples) / Double(entry.total) <= maxCounterexampleRatio else { return nil }
            let statement = worstField.map {
                "\(modality.title)记账时「\(humanField($0))」经常要改（\(entry.bad)/\(entry.total) 次）"
            } ?? "\(modality.title)记账经常要改（\(entry.bad)/\(entry.total) 次）"
            return Insight(
                id: "modality.\(modality.rawValue)",
                statement: statement,
                kind: .modalityWeakness,
                observations: entry.total,
                occurrences: entry.bad,
                counterexamples: counterexamples,
                confidence: confidence(observations: entry.total, occurrences: entry.bad),
                proposal: Insight.Proposal(
                    action: worstField.map { .adjustRouting(field: $0, tier: "on-device") }
                        ?? .adjustCapture(method: modality.rawValue),
                    expectedEffect: .modalityCorrectionRate,
                    target: max(0.1, rate / 2),   // 目标：出错率降到一半
                    measuredField: worstField
                )
            )
        }
    }

    /// 「**学到的词被反复推翻**」——收窄一条学错的学习。
    ///
    /// 这是用户最初痛点的收尾：他要求"手动调整之后 AI 就应该学习并记住"。
    /// 但学习本身也会错（把「单车」学成了别的类），于是必须有办法**发现学错了**，
    /// 否则一条错误的学习会永久污染所有相关交易。
    ///
    /// 判据：同一个学到的词，被用户推翻的次数多于被接受的次数。
    /// 处置与其他弱点不同——不是"改进解析"，而是**收窄/撤销这条学习**。
    static func learnedMappingInstability(_ events: [LearningEvent]) -> [Insight] {
        var byKeyword: [String: (total: Int, reverted: Int)] = [:]
        for event in events {
            var seen: Set<String> = []
            for change in event.changes where change.origin == .aiPrediction {
                guard let keyword = parseField(change.field).learnedKeyword, !keyword.isEmpty else { continue }
                guard seen.insert(keyword).inserted else { continue }
                var entry = byKeyword[keyword] ?? (0, 0)
                entry.total += 1
                if change.before != change.after { entry.reverted += 1 }
                byKeyword[keyword] = entry
            }
        }
        return byKeyword.compactMap { keyword, entry -> Insight? in
            let rate = Double(entry.reverted) / Double(entry.total)
            guard entry.total >= minObservations, rate >= minRate else { return nil }
            return Insight(
                id: "learnedMapping.\(keyword)",
                statement: "我学到的「\(keyword)」你改了 \(entry.reverted)/\(entry.total) 次，可能学错了",
                kind: .learnedMappingUnstable,
                observations: entry.total,
                occurrences: entry.reverted,
                counterexamples: entry.total - entry.reverted,
                confidence: confidence(observations: entry.total, occurrences: entry.reverted),
                proposal: Insight.Proposal(
                    action: .narrowLearnedMapping(keyword: keyword),
                    expectedEffect: .mappingRevertRate,
                    target: max(0.1, rate / 2),
                    measuredField: "category"
                )
            )
        }
    }

    /// 「哪个字段老被改」——与输入方式无关的字段级弱点。
    static func fieldWeaknesses(_ events: [LearningEvent]) -> [Insight] {
        var byField: [String: (total: Int, bad: Int)] = [:]
        for event in events {
            // **按字段去重**：同一条观察里同一字段可能出现多次变化
            // （模型补过又被用户改过）。重复计数会让出错率超过 100%，
            // 也会让"观察数"虚高、把还没攒够证据的假设显示成可以下结论。
            var seen: Set<String> = []
            for change in event.changes where change.origin == .aiPrediction {
                guard seen.insert(change.field).inserted else { continue }
                var entry = byField[change.field] ?? (0, 0)
                entry.total += 1
                if change.before != change.after { entry.bad += 1 }
                byField[change.field] = entry
            }
        }
        return byField.compactMap { field, entry -> Insight? in
            let rate = Double(entry.bad) / Double(entry.total)
            guard entry.total >= minObservations, rate >= minRate else { return nil }
            let counterexamples = entry.total - entry.bad
            guard Double(counterexamples) / Double(entry.total) <= maxCounterexampleRatio else { return nil }
            return Insight(
                id: "field.\(field)",
                statement: "「\(humanField(field))」经常需要手动改（\(entry.bad)/\(entry.total) 次）",
                kind: .fieldWeakness,
                observations: entry.total,
                occurrences: entry.bad,
                counterexamples: counterexamples,
                confidence: confidence(observations: entry.total, occurrences: entry.bad),
                proposal: Insight.Proposal(
                    action: .adjustRouting(field: field, tier: "on-device"),
                    expectedEffect: .fieldCorrectionRate,
                    target: max(0.1, rate / 2)
                )
            )
        }
    }

    /// 置信度：**必须随样本量增长**，否则"3 次观察"和"300 次观察"会给出同样的可信度。
    ///
    /// 用 Wilson 下界的思想做个朴素近似：比例越高、样本越大，下界越高。
    static func confidence(observations: Int, occurrences: Int) -> Double {
        guard observations > 0 else { return 0 }
        let rate = Double(occurrences) / Double(observations)
        // 样本量修正：n=8 时约 0.5，n=100 时约 0.9
        let sampleFactor = min(1.0, Double(observations) / Double(observations + 10))
        return min(0.95, rate * sampleFactor + 0.2 * sampleFactor)
    }

    /// 内部字段名 → 人话。**洞见是给用户看的**，不能出现 `amountMinor` 这种词。
    public static func humanField(_ field: String) -> String {
        // 带归属的字段名先拆开，再翻人话（否则会出现「金额#单车」这种怪东西）
        let base = parseField(field).field
        switch base {
        case "amount": return "金额"
        case "category": return "分类"
        case "merchant": return "商户"
        case "date": return "日期"
        case "type": return "收支方向"
        case "account": return "账户"
        case "note": return "备注"
        default: return field
        }
    }
}


// MARK: - 回测（**这是闭环里最容易省掉、也最不能省的一步**）

/// 一次改动的回测结论。
///
/// 存在的理由：如果应用了提案却**不验证**，"系统在进化"就只是一句信念——
/// 学错了没人知道（错误率可能还上升了），学对了也没证据（下次凭什么再信它）。
/// 所以每个提案都带 `expectedEffect`，应用后必须按**同一口径**再算一次。
public struct BacktestResult: Hashable, Sendable {
    public let insightID: String
    public let appliedAt: Date
    public let verdict: Verdict
    /// 改动前 / 改动后的出错率（同一观测口径）。
    public let beforeRate: Double
    public let afterRate: Double
    /// 目标值（来自提案）。达不到就是"没改进"，不解释成"差一点"。
    public let target: Double
    public let beforeObservations: Int
    public let afterObservations: Int

    public init(
        insightID: String, appliedAt: Date, verdict: Verdict,
        beforeRate: Double, afterRate: Double, target: Double,
        beforeObservations: Int, afterObservations: Int
    ) {
        self.insightID = insightID
        self.appliedAt = appliedAt
        self.verdict = verdict
        self.beforeRate = beforeRate
        self.afterRate = afterRate
        self.target = target
        self.beforeObservations = beforeObservations
        self.afterObservations = afterObservations
    }

    public enum Verdict: String, Sendable {
        /// 达到目标 → 这次学习成立，可以继续（并可作为"这类改动有效"的证据）。
        case improved
        /// 没达到目标 → **如实说没改进**。不是失败，但也不许说成成功。
        case notImproved
        /// 反而变差了 → 应当**建议撤销**。这是"可靠"的关键一环：允许自己出错，但必须发现。
        case regressed
        /// 观测不足 → 不下结论（与洞见层的门槛同一个精神）。
        case insufficientEvidence

        public var title: String {
            switch self {
            case .improved: return "有效"
            case .notImproved: return "没看到改进"
            case .regressed: return "反而变差了"
            case .insufficientEvidence: return "还在观察"
            }
        }
    }

    /// 是否应当撤销这次改动（只有"确实变差"才撤，避免来回折腾）。
    public var shouldRevert: Bool { verdict == .regressed }
}

public enum Backtester {
    /// 回测所需的**最少观测数**。与洞见门槛同源：样本不够就不下结论。
    public static let minObservationsPerWindow = 5

    /// 「变差」的判定余量：超过这个幅度才算退步。
    ///
    /// 为什么需要余量：出错率本身有波动，0.31 → 0.33 这种差别是噪声。
    /// 若不做余量，系统会陷入"改了撤、撤了改"的抖动——那比不学更糟。
    public static let regressionMargin = 0.05

    /// 回测一条已应用的提案。
    ///
    /// - Parameters:
    ///   - events: 全部学习观察（含改动前后的）
    ///   - appliedAt: 该提案被应用的时刻（分界线）
    ///   - measuredField: 该提案针对的字段（nil = 不限字段，按整句算）
    ///   - target: 提案里的目标出错率
    public static func evaluate(
        insightID: String,
        events: [LearningEvent],
        appliedAt: Date,
        measuredField: String?,
        measuredModality: LearningEvent.Modality? = nil,
        target: Double
    ) -> BacktestResult {
        let relevant = events.filter { event in
            guard event.changes.contains(where: { $0.origin == .aiPrediction }) else { return false }
            // **按输入方式收窄**：一条"语音金额"的改动只影响语音。
            // 混入拍照/打字的同期数据会稀释结论（实测：语音 3/10 没达标，
            // 混入 4 笔拍照全对后变成 3/14，被算成"已达标"）。
            if let measuredModality, event.modality != measuredModality { return false }
            guard let measuredField else { return true }
            return event.changes.contains { $0.field == measuredField && $0.origin == .aiPrediction }
        }
        let before = relevant.filter { $0.occurredAt < appliedAt }
        let after = relevant.filter { $0.occurredAt >= appliedAt }

        func rate(_ window: [LearningEvent]) -> Double {
            guard !window.isEmpty else { return 0 }
            let bad = window.filter { event in
                if let measuredField {
                    return event.changes.contains {
                        $0.field == measuredField && $0.origin == .aiPrediction && $0.before != $0.after
                    }
                }
                return event.isCorrection
            }.count
            return Double(bad) / Double(window.count)
        }

        let beforeRate = rate(before)
        let afterRate = rate(after)

        let verdict: BacktestResult.Verdict
        if before.count < minObservationsPerWindow || after.count < minObservationsPerWindow {
            verdict = .insufficientEvidence
        } else if afterRate > beforeRate + regressionMargin {
            // **变差了要说出来，并建议撤销**——这是"允许出错但必须发现"
            verdict = .regressed
        } else if afterRate <= target {
            verdict = .improved
        } else {
            verdict = .notImproved
        }
        return BacktestResult(
            insightID: insightID, appliedAt: appliedAt, verdict: verdict,
            beforeRate: beforeRate, afterRate: afterRate, target: target,
            beforeObservations: before.count, afterObservations: after.count
        )
    }
}

extension Insight.Proposal.Action {
        /// 这个动作**现在真的能改变行为吗**。
        ///
        /// 存在的理由是诚实：用户选了"先攒数据、不接自动应用"，
        /// 于是"改路由/改提示/收窄学习"这些动作**还没接线**，点「采纳」只是记下这次改动。
        /// 不把这件事说清楚，回测就会给出**误导性结论**——它问"采纳之后出错率有没有下降"，
        /// 而行为根本没变 → 永远报"没看到改进"，用户会以为采纳白费了，实际是**还没生效**。
        ///
        /// 这份标记同时是**待办清单**：接线之后把对应分支改成 true，
        /// `InsightProposalEffectivenessTests` 会提醒到。
        public var isWiredUp: Bool {
            switch self {
            case .inform:
                // 唯一天然生效的：它只是把发现告诉用户，不依赖任何接线
                return true
            case .narrowLearnedMapping:
                // C6：采纳后会真的删除那条已学映射（App 的 adoptLearning 执行），
                // 所以它属于"会改变行为"的一类（可撤销：重新学回来即可）。
                return true
            case .adjustRouting, .adjustCapture, .proposeMemory:
                return false
            }
        }
    }

