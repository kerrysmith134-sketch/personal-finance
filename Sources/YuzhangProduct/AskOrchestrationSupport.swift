import Foundation
import YuzhangDomain
import YuzhangFinance

// Ask 域可测逻辑（AppModel 拆分第二梯队第三批，范式同 AIAssistantSupport）。
//
// 为什么下沉：App target 没有单元测试入口——这两块原来长在 AppModel 里
// （`parseWhatIf` 与 V4 方案式建议的内联接线块），**永远测不到**。
// 下沉的只有**接线口径**（关键词表、符号语义、当期区间、目标钳制常数）；
// 引擎本体（ScenarioEngine / RecommendationEngine / SpendingEngine）在
// Finance 测试里已覆盖，这里不重复造。

// MARK: - what-if 路由

/// 「如果每月少花 500」「每月多存 1000 会怎样」→（月度支出变化, 30 天）。
///
/// 行为从 `AppModel.parseWhatIf` **逐字迁移**（符号语义是产品决策，不改）：
/// - 触发词：如果 / 假如 / 少花 / 多存 / 省下 / 少存——普通问题不劫持；
/// - 方向：默认「省钱方向」（delta 为负 = 支出减少），出现「多花 / 多消费」翻正；
/// - Fail Closed：读不出金额就返回 nil，宁可走后面的普通问答，
///   也不猜一个 delta 去做推演（编造的推演比不推演更糟）。
public enum AskWhatIf {
    public static func parse(_ question: String) -> (deltaMinor: Int64, horizonDays: Int)? {
        guard question.contains("如果") || question.contains("假如") || question.contains("少花")
                || question.contains("多存") || question.contains("省下") || question.contains("少存") else { return nil }
        let parsed = ChineseRuleParser.parse(question)
        guard let amount = parsed.extraction.amount else { return nil }
        let isSaving = !(question.contains("多花") || question.contains("多消费"))
        return (isSaving ? -amount.minorUnits : amount.minorUnits, 30)
    }
}

// MARK: - V4 方案式建议的接线

/// 问「怎么省/降/减」时的 A/B/C 削减选项接线（V4 范式的产品面入口）。
///
/// 原来是 AppModel.ask() 里的内联块，三段口径全部是产品决策、原来不可测：
/// 1. **关键词表**——匹配才计算（不匹配不白算，也不劫持其他问题）；
/// 2. **当期区间**——按注入时区取月首、右端点含此刻（刚记的账不能漏，
///    与唯一实现 `currentMonthToDateInterval` 同口径）；
/// 3. **目标钳制**——最大类支出的 1/10，下限 ¥100、上限 ¥500
///    （选项太多 = 让用户重新做决策；太少 = 凑不够目标）。
public enum AskReductionSupport {
    /// 触发关键词（产品决策：改表 = 改产品语义，测试钉死）。
    public static let triggerKeywords = ["省", "降低", "减少", "砍", "少花"]

    public static func matches(_ question: String) -> Bool {
        triggerKeywords.contains { question.contains($0) }
    }

    /// 目标节省额 = 最大类支出 / 10，钳在 [¥100, ¥500]。
    public static func targetSavingMinor(largestMinor: Int64) -> Int64 {
        min(50_000, max(10_000, largestMinor / 10))
    }

    /// 本月区间（注入时区，不读 Calendar.current——时钟卫生，同 80a63b9 的口径）。
    public static func currentMonthPeriod(timeZone: TimeZone, now: Date) -> DateInterval {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: now)) ?? now
        return DateInterval(
            start: monthStart,
            end: min(now, cal.date(byAdding: .day, value: 31, to: monthStart) ?? now)
        )
    }

    /// 产出削减选项；不匹配 / 无视图 → 空数组（与原内联块的
    /// `if 关键词, let view` 语义逐字一致——包括"什么都不做"）。
    public static func options(
        question: String,
        view: VerifiedLedgerView?,
        timeZone: TimeZone,
        now: Date
    ) -> [ReductionOption] {
        guard matches(question), let view else { return [] }
        let spending = SpendingEngine.byCategory(
            transactions: view.transactions, categories: view.categories,
            period: currentMonthPeriod(timeZone: timeZone, now: now), currency: .cny
        )
        let largest = spending.first?.totalMinor ?? 0
        return RecommendationEngine.reductionOptions(
            categorySpending: spending, targetSavingMinor: targetSavingMinor(largestMinor: largest)
        )
    }
}
