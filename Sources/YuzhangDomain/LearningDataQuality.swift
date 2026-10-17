import Foundation

// **学习数据的质量审查**。
//
// 为什么在"攒数据"阶段最该做这一层：
//
// 传感器有两种失败，而且**都是静默的**：
//   1. **根本没记**（依赖没接上、调用点漏了）——界面一切正常，只是永远学不到东西；
//   2. **记了但很脏**（把用户自己的操作算成 AI 的错、模态全落 unknown、字段名写错）——
//      会挖出错误的规律，而且**要等到错误率高到显眼才会被发现**。
//
// 两者都不会报错、不会崩、不会让任何账目出错。所以在还没有足够样本下结论之前，
// 唯一能做的就是**先把进料口本身量出来**：有多少条、覆盖哪些输入方式、有多少是真信号。

/// 一条**待形成**的假设：还在攒证据，尚未达到下结论的门槛。
///
/// 与 `Insight` 的区别：`Insight` 是"已达到门槛的结论"，
/// 这里回答的是"**离下结论还差多远**"。用户要靠它判断"再记几笔就够了"。
public struct HypothesisProgress: Hashable, Sendable, Identifiable {
    public let id: String
    /// 人话描述（例如"语音记账时「金额」经常要改"）。
    public let statement: String
    /// 已积累的观察数 / 出问题次数。
    public let observations: Int
    public let occurrences: Int
    /// 下结论所需的样本量（来自 `InsightEngine.minObservations`）。
    public let requiredObservations: Int

    public init(
        id: String, statement: String, observations: Int,
        occurrences: Int, requiredObservations: Int
    ) {
        self.id = id
        self.statement = statement
        self.observations = observations
        self.occurrences = occurrences
        self.requiredObservations = requiredObservations
    }

    /// 还差几次观察才能下结论。
    public var remaining: Int { max(0, requiredObservations - observations) }

    public var isReady: Bool { remaining == 0 }
}

/// 数据质量审查结果。
public struct DataQualityReview: Sendable {
    public let totalEvents: Int
    /// 含 AI 参与字段的事件数（= 真正的监督信号量）。
    public let signalEvents: Int
    /// 其中确实发生了修正的条数。
    public let correctedEvents: Int
    /// 按输入方式分布。
    public let byModality: [(modality: LearningEvent.Modality, total: Int, corrected: Int)]
    /// 观察不到的时间跨度（天）。跨度为 0 说明**全部集中在一瞬间**（多半是导入/测试数据）。
    public let spanDays: Double
    public let hypotheses: [HypothesisProgress]

    public init(
        totalEvents: Int, signalEvents: Int, correctedEvents: Int,
        byModality: [(modality: LearningEvent.Modality, total: Int, corrected: Int)],
        spanDays: Double, hypotheses: [HypothesisProgress]
    ) {
        self.totalEvents = totalEvents
        self.signalEvents = signalEvents
        self.correctedEvents = correctedEvents
        self.byModality = byModality
        self.spanDays = spanDays
        self.hypotheses = hypotheses
    }

    /// 进料口是否**根本没通**（最危险的静默失败）。
    public var looksDisconnected: Bool { signalEvents == 0 }

    /// 只在一种输入方式上有数据 —— 说明模态记录可能是错的（或用户真的只用一种）。
    public var modalityCoverageIsNarrow: Bool {
        byModality.filter { $0.total > 0 }.count <= 1 && signalEvents > 0
    }

    /// 观察是否**挤在很短时间里**（导入数据或测试数据，不是真实习惯）。
    public var looksBursty: Bool { signalEvents >= 8 && spanDays < 1 }
}

public enum LearningDataQuality {
    /// 审查观察数据。**纯函数**，只读不写。
    public static func review(events: [LearningEvent], now: Date = Date()) -> DataQualityReview {
        let signalEvents = events.filter { event in
            event.changes.contains { $0.origin == .aiPrediction }
        }
        let corrected = signalEvents.filter(\.isCorrection)

        var byModality: [LearningEvent.Modality: (total: Int, corrected: Int)] = [:]
        for event in signalEvents {
            var entry = byModality[event.modality] ?? (0, 0)
            entry.total += 1
            if event.isCorrection { entry.corrected += 1 }
            byModality[event.modality] = entry
        }

        let dates = events.map(\.occurredAt)
        let spanDays: Double
        if let earliest = dates.min(), let latest = dates.max() {
            spanDays = latest.timeIntervalSince(earliest) / 86_400
        } else {
            spanDays = 0
        }

        return DataQualityReview(
            totalEvents: events.count,
            signalEvents: signalEvents.count,
            correctedEvents: corrected.count,
            byModality: LearningEvent.Modality.allCases.compactMap { modality in
                guard let entry = byModality[modality] else { return nil }
                return (modality: modality, total: entry.total, corrected: entry.corrected)
            },
            spanDays: spanDays,
            hypotheses: hypotheses(events: signalEvents)
        )
    }

    /// 列出**正在积累证据**的假设（含还差多少次）。
    ///
    /// 与 `InsightEngine.mine` 用**同一套分组键**，只是门槛换成"还差多远"。
    /// 刻意复用分组的写法则会漂移，所以这里也集中在这一处。
    public static func hypotheses(events: [LearningEvent]) -> [HypothesisProgress] {
        var items: [HypothesisProgress] = []

        // 输入方式 × 字段：与洞见层的 modalityWeakness 同一口径
        var byModality: [LearningEvent.Modality: (total: Int, bad: Int, fields: [String: (Int, Int)])] = [:]
        for event in events {
            var entry = byModality[event.modality] ?? (0, 0, [:])
            entry.total += 1
            if event.isCorrection { entry.bad += 1 }
            for change in event.changes where change.origin == .aiPrediction {
                var field = entry.fields[change.field] ?? (0, 0)
                field.0 += 1
                if change.before != change.after { field.1 += 1 }
                entry.fields[change.field] = field
            }
            byModality[event.modality] = entry
        }
        for (modality, entry) in byModality {
            // 只列"已经出现过错"的，否则会给用户一堆"目前一切正常"的噪声
            for (field, counts) in entry.fields where counts.1 > 0 {
                items.append(HypothesisProgress(
                    id: "modality.\(modality.rawValue).\(field)",
                    statement: "\(modality.title)记账时「\(InsightEngine.humanField(field))」可能要改",
                    observations: counts.0,
                    occurrences: counts.1,
                    requiredObservations: InsightEngine.minObservations
                ))
            }
        }

        // 字段级：与 fieldWeakness 同一口径
        var byField: [String: (total: Int, bad: Int)] = [:]
        for event in events {
            // 按字段去重（与 `InsightEngine` 同口径）：同一字段在一条观察里只算一次，
            // 否则观察数会虚高、把没攒够证据的假设显示成"可以下结论"。
            var seen: Set<String> = []
            for change in event.changes where change.origin == .aiPrediction {
                guard seen.insert(change.field).inserted else { continue }
                var entry = byField[change.field] ?? (0, 0)
                entry.total += 1
                if change.before != change.after { entry.bad += 1 }
                byField[change.field] = entry
            }
        }
        for (field, entry) in byField where entry.bad > 0 {
            items.append(HypothesisProgress(
                id: "field.\(field)",
                statement: "「\(InsightEngine.humanField(field))」可能需要手动改",
                observations: entry.total,
                occurrences: entry.bad,
                requiredObservations: InsightEngine.minObservations
            ))
        }
        // 差得最少的排前面（用户最可能先看到结果的那条）
        return items.sorted {
            $0.remaining == $1.remaining ? $0.occurrences > $1.occurrences : $0.remaining < $1.remaining
        }
    }

    /// 给用户看的一句话：现在该做什么。
    ///
    /// **分支顺序是刻意的**，按"信息对用户的价值"从高到低：
    ///   1. 没接上（bug，必须报）——最严重且完全静默；
    ///   2. **没有出错**（"不用学什么"）——比"换着用试试"更该先说，
    ///      否则用户会去改自己的习惯，而其实没有需要改的东西；
    ///   3. 只有一种输入方式（给可行动建议）；
    ///   4. 数据太集中（解释为什么还不能下结论）；
    ///   5. 假设进度（还差几笔）。
    /// （实测踩到：把 3、4 排在 2 前面，会在"一切正常"时对用户喊"换着用试试"。）
    public static func guidance(for review: DataQualityReview) -> String {
        if review.looksDisconnected {
            return "还没有记录到任何观察。这不正常——请把这个问题报给开发者（观察记录可能没接上）。"
        }
        if review.correctedEvents == 0, review.hypotheses.isEmpty {
            return "目前 \(review.signalEvents) 笔都没有需要修改的——分类和金额都挺准，暂不需要学什么。"
        }
        // 「数据集中」要**先于**「只有一种输入方式」：前者让**所有**结论都不可信，
        // 后者只是"比较不出哪种输入更差"。严重性不同，顺序不能反。
        if review.looksBursty {
            return "观察都集中在很短时间里，像是导入或测试数据；真实习惯的规律需要跨几天使用才能看出来。"
        }
        if review.modalityCoverageIsNarrow {
            return "目前只有一种输入方式的记录。换几次语音/打字/拍照记，我才能比较哪种更容易出错。"
        }
        if let nearest = review.hypotheses.first {
            if nearest.isReady {
                return "已经够了，可以下结论。"
            }
            return "再记 \(nearest.remaining) 笔类似的情况，我就能判断「\(nearest.statement)」是不是真的规律。"
        }
        return "继续正常记账就行。我不会在小样本上下结论。"
    }
}
