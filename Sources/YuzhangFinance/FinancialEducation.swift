import Foundation

// YuZhang 2.0 §3.6：**财务教育**（浅白、可执行、不推销）。
//
// 纪律：
// - 只做通识教育，不构成投资/税务/法律建议；不出现买卖指令、收益率承诺、产品推荐；
// - 推荐随「财务阶段 + 成长等级」变化（渐进披露：月光族不会先看到净值管理）；
// - 一条内容对应一个可立即做的小动作（看完就能动手，而不是「知道了很多道理」）。

public struct EducationLesson: Hashable, Sendable, Identifiable {
    public let id: String
    public let title: String
    /// 一句话说明为什么现在值得看。
    public let summary: String
    public let paragraphs: [String]
    /// 看完可以立刻做的小动作（nil = 纯概念）。
    public let action: String?
    /// 只在某个阶段优先推荐（nil = 通用）。
    public let stage: FinancialStage?
    /// 需要的最低成长等级（更晚的阶段才讲更进阶的内容）。
    public let minLevel: JourneyLevel

    public init(
        id: String, title: String, summary: String, paragraphs: [String],
        action: String?, stage: FinancialStage?, minLevel: JourneyLevel
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.paragraphs = paragraphs
        self.action = action
        self.stage = stage
        self.minLevel = minLevel
    }
}

public enum FinancialEducationCatalog {
    public static let disclaimer = "以上是财务常识，不构成投资、税务或法律建议；具体决定请结合自身情况。"

    public static let all: [EducationLesson] = [
        EducationLesson(
            id: "lesson.baseline.track",
            title: "先看清钱去哪了",
            summary: "记录不是为了省钱，是为了让下一步有依据。",
            paragraphs: [
                "记账真正的价值不在数字本身，而在它让「这个月为什么紧」变成可以回答的问题。",
                "刚开始时，先保证记录连续：每天只要有一笔真实记录就够，不必追求完美分类。",
            ],
            action: "今天记一笔，哪怕只有金额和一句备注。",
            stage: nil, minLevel: .recorder
        ),
        EducationLesson(
            id: "lesson.cashflow.minimum",
            title: "先把可放心花算对",
            summary: "现金流紧张时，先稳住这个月能不能过，别急着做长期规划。",
            paragraphs: [
                "可放心花 = 现在能花的钱 − 已经承诺的固定支出 − 需要留出的缓冲。先把固定支出（房租、订阅、还款）列出来。",
                "固定支出是每月一定会发生的那些，临时消费不算。把它们加总后，你的自由空间才真实。",
            ],
            action: "在账本里找出 3 笔每月都出现的固定支出，看有没有已经不用了的。",
            stage: .cashflowTight, minLevel: .recorder
        ),
        EducationLesson(
            id: "lesson.subscription.audit",
            title: "订阅是最容易砍的支出",
            summary: "每月自动扣款的东西，往往最容易被忘记、也最容易砍。",
            paragraphs: [
                "订阅的麻烦在于它不疼：每月自动扣，金额不大，但一年下来常常抵得上一次旅行。",
                "判断标准很简单：过去一个月你主动用过它吗？没有，就先停掉，需要时再开。",
            ],
            action: "让语账把重复扣款列为候选，逐个决定留还是停。",
            stage: .cashflowTight, minLevel: .observer
        ),
        EducationLesson(
            id: "lesson.savings.rate",
            title: "储蓄率比省了多少更重要",
            summary: "有结余但存不下来，问题通常在结构而不是自控力。",
            paragraphs: [
                "储蓄率 =（收入 − 支出）÷ 收入。它不看你省了多少钱，只看每月是否稳定留下了一部分。",
                "常见的泄漏点：小额高频消费、季节性冲动、订阅叠购。它们单笔都不大，但会吃掉结余。",
            ],
            action: "先设一个很小的自动储蓄（哪怕收入的 5%），把先存后花变成默认。",
            stage: .leaking, minLevel: .observer
        ),
        EducationLesson(
            id: "lesson.debt.interest",
            title: "先还哪一笔债",
            summary: "债务的处理顺序由利率决定，不由金额大小决定。",
            paragraphs: [
                "同样一万块，年化 18% 的信用卡欠款和年化 3% 的分期，成本差了好几倍。",
                "先还利率最高的那笔，同时保证其它债的最低还款不断——这是最省总利息的顺序。",
            ],
            action: "列出每笔负债的利率与最低还款额，标出最高利率那笔。",
            stage: .debtHeavy, minLevel: .recorder
        ),
        EducationLesson(
            id: "lesson.buffer.emergency",
            title: "应急金到底存多少",
            summary: "应急金的作用不是赚，是让意外不变成新债务。",
            paragraphs: [
                "常见口径是 3–6 个月的必要支出。刚起步时先按 3 个月，稳定后再加。",
                "它应该放在随取随用、不会波动的地方；不要为了多一点点收益把它锁起来。",
            ],
            action: "把应急金目标写成一个具体数字（3 × 月必要支出），并按月看进度。",
            stage: .buildingBuffer, minLevel: .observer
        ),
        EducationLesson(
            id: "lesson.networth.track",
            title: "看净资产，不只看单月收支",
            summary: "有结余的日子不等于在变富；净资产才能回答我是不是在积累。",
            paragraphs: [
                "净资产 = 资产（现金、存款等）− 负债（欠款、分期余额）。它按月比较，才有趋势。",
                "单月收支受偶发消费影响很大；净值趋势更稳，能帮你看清长期方向。",
            ],
            action: "把主要账户与负债补进账本，让净值趋势跑满 3 个月。",
            stage: .growing, minLevel: .manager
        ),
        EducationLesson(
            id: "lesson.category.habit",
            title: "分类不是形式主义",
            summary: "分类是让钱去哪了从感觉变成数据的最小成本。",
            paragraphs: [
                "不需要一开始就分类到完美：先把吃、住、行、娱乐分开，已经能回答大部分问题。",
                "分类真正的收益在复盘——同一类的月度变化比总额更早暴露问题。",
            ],
            action: "把最近 10 笔未分类的记录归一下类。",
            stage: nil, minLevel: .observer
        ),
        EducationLesson(
            id: "lesson.statement.read",
            title: "每月花 10 分钟看懂账单",
            summary: "复盘不是自责，是给下个月做一次校准。",
            paragraphs: [
                "看三件事就够：这个月最大的三笔支出是什么、有没有重复扣款、有没有让你意外的分类增长。",
                "复盘的目标不是下个月更省，而是找出一个具体可改的点。",
            ],
            action: "用周结算或月分析看一次最大的三笔支出。",
            stage: nil, minLevel: .observer
        ),
        EducationLesson(
            id: "lesson.goal.small",
            title: "把目标拆成能完成的小步",
            summary: "长期目标失败，通常不是钱不够，而是中间没有可完成的步骤。",
            paragraphs: [
                "目标要同时有金额和期限，再拆成每月或每周的小步；没有期限的目标等于愿望。",
                "先定一个 3 个月内能完成的小目标，完成后再加难度——这比一次性定大目标更容易坚持。",
            ],
            action: "建一个 3 个月内可完成的小目标，并写下每月要存多少。",
            stage: nil, minLevel: .manager
        ),
    ]
}

public struct EducationRecommendation: Hashable, Sendable {
    public let lessons: [EducationLesson]
    public let disclaimer: String
}

public enum FinancialEducationEngine {
    /// 按阶段 + 等级推荐（已读的不再推；阶段相关的优先；最多 `limit` 条）。
    public static func recommend(
        stage: FinancialStage, journey: JourneyLevel,
        readIDs: Set<String>, limit: Int = 3
    ) -> EducationRecommendation {
        let candidates = FinancialEducationCatalog.all.filter { lesson in
            guard !readIDs.contains(lesson.id) else { return false }
            guard lesson.minLevel <= journey else { return false }
            if let lessonStage = lesson.stage, lessonStage != stage { return false }
            return true
        }
        let ordered = candidates.sorted { lhs, rhs in
            let lhsStage = lhs.stage != nil ? 1 : 0
            let rhsStage = rhs.stage != nil ? 1 : 0
            if lhsStage != rhsStage { return lhsStage > rhsStage }
            return lhs.id < rhs.id
        }
        return EducationRecommendation(
            lessons: Array(ordered.prefix(max(0, limit))),
            disclaimer: FinancialEducationCatalog.disclaimer
        )
    }
}
