import Foundation

// 追问建议：**只给真的能答的问法**。
//
// 为什么要把这件事单独管起来：追问气泡是"一句话点下去就要有答案"的承诺。
// 之前这些建议是手写的字符串数组，其中一大半在路由里落到 `.unknown`——
// 用户点「和上月比怎么样」「多久能恢复」，得到的却是"换个问法试试"。承诺与能力不符。
//
// 这里定一条不变量并由测试守着：**`followUps` 里的每一条都必须能落到一个意图上**。
// 答不了的问题宁可不提出，也不要让用户点出一个死胡同。

public enum AskSuggestions {
    /// 该问法是否能被确定性引擎回答（决策/场景类由 App 层另行路由，不在此列）。
    public static func isAnswerable(_ question: String) -> Bool {
        // 贷款计算类问题由专门的引擎答，不在这里判可答性（它不需要账本数据）
        AskEngine.route(question) != .unknown
    }

    /// 某个意图之后的追问建议（全部保证可回答）。
    public static func followUps(after intent: AskIntent) -> [String] {
        let candidates: [String]
        switch intent {
        case .howMuchSpent:
            candidates = ["和上月比怎么样", "哪个分类花得最多", "这个月还能花多少"]
        case .whySpendingMore:
            candidates = ["哪个分类花得最多", "这个月花了多少", "这个月还能花多少"]
        case .howMuchIncome:
            candidates = ["这个月结余多少", "这个月花了多少", "这个月还能花多少"]
        case .netFlow:
            candidates = ["这个月还能花多少", "这个月花了多少", "哪个分类花得最多"]
        case .safeToSpend:
            candidates = ["这个月花了多少", "哪个分类花得最多", "和上月比怎么样"]
        case .debtCalculation, .unknown:
            candidates = ["这个月花了多少", "这个月还能花多少", "和上月比怎么样"]
        }
        return candidates.filter(isAnswerable)
    }

    /// 决策/场景回答之后的追问。
    ///
    /// 之前这里给的是「多久能恢复」「这个方案安全吗」「目标会推迟多久」等——
    /// 这些需要新的引擎能力，当前答不了，所以**不再提出**（提出即是死胡同）。
    /// 换成本地引擎确实能答的问题，让用户能顺着问下去。
    public static var followUpsAfterDecisionOrScenario: [String] {
        ["这个月花了多少", "这个月还能花多少", "和上月比怎么样"].filter(isAnswerable)
    }
}
