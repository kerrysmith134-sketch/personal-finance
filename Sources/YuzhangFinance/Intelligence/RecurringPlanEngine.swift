import Foundation
import YuzhangDomain
import YuzhangShared

// 重复记账引擎：把「用户声明的计划」变成「到期待确认的草稿」。
//
// 三条设计红线：
//   1. 只产出 Draft，不写 Ledger（Draft ≠ Transaction）；
//   2. 幂等：同一计划同一账期只生成一次（periodKey 去重），进程被杀/重复启动都不会重复记账；
//   3. 可解释：识别到"每月15号"要说清是**文本里明确写的**还是**根据订阅特征猜的**，
//      猜的要标注出来让用户改。

/// 从一句话里识别出的重复节奏。
public struct DetectedRecurrence: Hashable, Sendable {
    public let cadence: RecurrenceCadence
    /// 文本里有明确的重复表达（"每个月15号"）→ true；
    /// 只是根据"会员/订阅"这类词推测 → false，界面必须标注"已按…设置，可改"。
    public let isExplicit: Bool
    /// 命中的原文片段，给用户核对。
    public let evidence: String
}

public enum RecurringPlanEngine {
    // MARK: - 自然语言 → 节奏

    /// 中文数字（只覆盖日期场景会用到的）。
    static let chineseDigits: [Character: Int] = [
        "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7,
        "八": 8, "九": 9, "十": 10,
    ]

    /// 解析 "15" / "十五" / "三十一" 这类日子/数量。
    static func parseSmallNumber(_ text: String) -> Int? {
        if let value = Int(text) { return value }
        guard !text.isEmpty else { return nil }
        var total = 0
        var pendingDigit: Int?
        for character in text {
            guard let digit = chineseDigits[character] else { return nil }
            if character == "十" {
                total += (pendingDigit ?? 1) * 10
                pendingDigit = nil
            } else {
                pendingDigit = digit
            }
        }
        if let pendingDigit { total += pendingDigit }
        return total == 0 ? nil : total
    }

    /// 订阅/自动续费等"虽然没有明确说每月，但基本就是月付"的线索词。
    static let subscriptionCues = ["订阅", "会员", "包月", "自动续费", "续费", "月费", "年费", "按年", "按月"]

    /// 从输入文本里识别重复节奏。识别不出返回 nil（那就是一笔普通支出）。
    public static func detectRecurrence(
        in text: String,
        reference: Date,
        calendar: Calendar = .current
    ) -> DetectedRecurrence? {
        let calendar = calendar
        let day = calendar.component(.day, from: reference)

        func firstMatch(_ pattern: String, options: NSRegularExpression.Options = []) -> (String, [String])? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
            let range = NSRange(text.startIndex..., in: text)
            guard let match = regex.firstMatch(in: text, range: range) else { return nil }
            let whole = Range(match.range, in: text).map { String(text[$0]) } ?? ""
            var groups: [String] = []
            for index in 1..<match.numberOfRanges {
                if let groupRange = Range(match.range(at: index), in: text) {
                    groups.append(String(text[groupRange]))
                } else {
                    groups.append("")
                }
            }
            return (whole, groups)
        }

        // 每年 M 月 D 日
        if let (whole, groups) = firstMatch("每年\\s*([0-9一二两三四五六七八九十]{1,3})\\s*月\\s*([0-9一二两三四五六七八九十]{1,3})\\s*[日号]"),
           let month = parseSmallNumber(groups[0]), let day0 = parseSmallNumber(groups[1]),
           (1...12).contains(month), (1...31).contains(day0) {
            return DetectedRecurrence(cadence: .yearly(month: month, day: day0), isExplicit: true, evidence: whole)
        }
        // 每月 / 每个月 [D 号|日]
        // 分两步：**先找带具体日号的**。否则"每月还款，每月20日"会先命中前面那个
        // 不带日号的形式，把日子猜成"今天"，用户看到的就是错的。
        if let (whole, groups) = firstMatch("每\\s*个?\\s*月\\s*([0-9一二两三四五六七八九十]{1,3})\\s*[日号]"),
           let parsed = parseSmallNumber(groups[0]) {
            return DetectedRecurrence(cadence: .monthly(day: max(1, min(31, parsed))), isExplicit: true, evidence: whole)
        }
        if let (whole, _) = firstMatch("每\\s*个?\\s*月") {
            return DetectedRecurrence(cadence: .monthly(day: day), isExplicit: true, evidence: whole)
        }
        // 每季度
        if let (whole, _) = firstMatch("每\\s*个?\\s*季(度)?") {
            return DetectedRecurrence(cadence: .quarterly(day: day), isExplicit: true, evidence: whole)
        }
        // 每周X / 每星期X / 每礼拜X
        if let (whole, groups) = firstMatch("每\\s*[个]?\\s*(?:周|星期|礼拜)\\s*([一二三四五六日天0-9]{1,2})?") {
            let weekday = groups.first.flatMap { parseSmallNumber($0) }
            let mapped: Int? = weekday.map { value in
                // 中文习惯：周一=1 … 周日/天=7；日历 weekday：周日=1 … 周六=7
                value >= 1 && value <= 7 ? (value == 7 ? 1 : value + 1) : value
            }
            return DetectedRecurrence(cadence: .weekly(weekday: mapped), isExplicit: true, evidence: whole)
        }
        // 每 N 周（没有具体星期几 → 换算成天）
        if let (whole, groups) = firstMatch("每\\s*([0-9一二两三四五六七八九十]{1,2})\\s*(?:周|星期|礼拜)"),
           let weeks = parseSmallNumber(groups[0]), weeks >= 1 {
            return DetectedRecurrence(cadence: .daily(every: weeks * 7), isExplicit: true, evidence: whole)
        }
        // 每 N 天 / 每天
        if let (whole, groups) = firstMatch("每\\s*([0-9一二两三四五六七八九十]{1,2})?\\s*天") {
            let every = groups.first.flatMap { parseSmallNumber($0) } ?? 1
            return DetectedRecurrence(cadence: .daily(every: max(1, every)), isExplicit: true, evidence: whole)
        }
        // 只说了"都还""固定"，或命中订阅线索词 → 按月，但要标注是推测
        if let cue = subscriptionCues.first(where: { text.contains($0) }) {
            return DetectedRecurrence(cadence: .monthly(day: day), isExplicit: false, evidence: cue)
        }
        if text.contains("都还") || text.contains("每月都要") || text.contains("固定支出") {
            return DetectedRecurrence(cadence: .monthly(day: day), isExplicit: false,
                                      evidence: text.contains("都还") ? "都还" : "固定支出")
        }
        return nil
    }

    // MARK: - 日期推进

    static func daysInMonth(year: Int, month: Int, calendar: Calendar) -> Int {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = 1
        guard let first = calendar.date(from: components),
              let range = calendar.range(of: .day, in: .month, for: first) else { return 30 }
        return range.count
    }

    static func makeDate(year: Int, month: Int, day: Int, calendar: Calendar) -> Date? {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = min(day, daysInMonth(year: year, month: month, calendar: calendar))
        components.hour = 0
        components.minute = 0
        components.second = 0
        return calendar.date(from: components)
    }

    /// 下一次应记日期（严格晚于 `date`）。
    ///
    /// 月末夹取是这里唯一容易错的地方：每月 31 号在 2 月应落到 2/28（或闰年 2/29），
    /// 但**再下一个月必须回到 31**，不能停在 28 —— 所以要每次都从 cadence 里保存的
    /// 原始 day 重新夹取，而不是从上一个（已被夹取的）日期推算。
    public static func nextDue(after date: Date, cadence: RecurrenceCadence, calendar: Calendar = .current) -> Date {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = components.year, let month = components.month, let day = components.day else { return date }

        switch cadence {
        case .daily(let every):
            return calendar.date(byAdding: .day, value: max(1, every), to: date) ?? date
        case .weekly(let weekday):
            var candidate = calendar.date(byAdding: .day, value: 7, to: date) ?? date
            if let weekday {
                // 落到目标星期几（可能还要往前挪，所以从 +7 之后按周微调）
                var guard_ = 0
                while calendar.component(.weekday, from: candidate) != weekday && guard_ < 7 {
                    candidate = calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate
                    guard_ += 1
                }
            }
            return candidate
        case .monthly(let targetDay):
            var nextMonth = month + 1
            var nextYear = year
            if nextMonth > 12 { nextMonth = 1; nextYear += 1 }
            return makeDate(year: nextYear, month: nextMonth, day: targetDay, calendar: calendar) ?? date
        case .quarterly(let targetDay):
            var nextMonth = month + 3
            var nextYear = year
            while nextMonth > 12 { nextMonth -= 12; nextYear += 1 }
            return makeDate(year: nextYear, month: nextMonth, day: targetDay, calendar: calendar) ?? date
        case .yearly(let targetMonth, let targetDay):
            return makeDate(year: year + 1, month: targetMonth, day: targetDay, calendar: calendar) ?? date
        }
    }

    /// 首次应记日期：从 `reference` 起（含当天）第一个 >= reference 的账期日。
    public static func firstDue(
        cadence: RecurrenceCadence,
        from reference: Date,
        calendar: Calendar = .current
    ) -> Date {
        let today = calendar.startOfDay(for: reference)
        switch cadence {
        case .monthly(let targetDay):
            let components = calendar.dateComponents([.year, .month], from: today)
            if let year = components.year, let month = components.month,
               let thisMonth = makeDate(year: year, month: month, day: targetDay, calendar: calendar),
               thisMonth >= today {
                return thisMonth
            }
            return nextDue(after: today, cadence: cadence, calendar: calendar)
        case .quarterly(let targetDay):
            let components = calendar.dateComponents([.year, .month], from: today)
            if let year = components.year, let month = components.month,
               let thisMonth = makeDate(year: year, month: month, day: targetDay, calendar: calendar),
               thisMonth >= today {
                return thisMonth
            }
            return nextDue(after: today, cadence: cadence, calendar: calendar)
        case .yearly(let month, let day):
            let components = calendar.dateComponents([.year], from: today)
            if let year = components.year,
               let thisYear = makeDate(year: year, month: month, day: day, calendar: calendar),
               thisYear >= today {
                return thisYear
            }
            return nextDue(after: today, cadence: cadence, calendar: calendar)
        case .weekly(let weekday):
            guard let weekday else { return today }
            var candidate = today
            var guardCount = 0
            while calendar.component(.weekday, from: candidate) != weekday && guardCount < 7 {
                candidate = calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate
                guardCount += 1
            }
            return candidate
        case .daily:
            return today
        }
    }

    /// 距离 `date` **最近的那个账期**。
    ///
    /// 用来判定"这笔交易算哪一期"。真实场景里人不会正好在账期当天记账：
    ///   - 提前几天交（今天 10 号，账期 15 号）→ 应算作本月这一期；
    ///   - 拖几天才记（今天 20 号，账期 15 号）→ 同样应算作本月这一期。
    /// 只看"最近"这一个判据，两种情况都自然落在本期，不需要额外的宽限期参数。
    public static func closestPeriod(
        cadence: RecurrenceCadence,
        near date: Date,
        calendar: Calendar = .current
    ) -> Date {
        let candidates = [firstDue(cadence: cadence, from: date, calendar: calendar),
                          previousDue(cadence: cadence, before: date, calendar: calendar)]
        return candidates.min { abs($0.timeIntervalSince(date)) < abs($1.timeIntervalSince(date)) } ?? date
    }

    /// 严格早于 `date` 的最近一个账期。
    public static func previousDue(
        cadence: RecurrenceCadence,
        before date: Date,
        calendar: Calendar = .current
    ) -> Date {
        let components = calendar.dateComponents([.year, .month], from: date)
        guard let year = components.year, let month = components.month else { return date }

        /// 往前第 `back` 个月的账期日（日期用 **cadence 自己的账期日**，
        /// 而不是当前日期的"日"——用后者会把"账期 15 号"算成"上月 20 号"）。
        func monthsBack(_ back: Int, day: Int) -> Date? {
            var targetMonth = month - back
            var targetYear = year
            while targetMonth < 1 { targetMonth += 12; targetYear -= 1 }
            return makeDate(year: targetYear, month: targetMonth, day: day, calendar: calendar)
        }

        switch cadence {
        case .monthly(let targetDay):
            // 本月账期日还没到 → 上一个就是上个月的
            if let thisMonth = makeDate(year: year, month: month, day: targetDay, calendar: calendar),
               thisMonth < date {
                return thisMonth
            }
            return monthsBack(1, day: targetDay) ?? date
        case .quarterly(let targetDay):
            for back in [0, 3, 6] {
                if let value = monthsBack(back, day: targetDay), value < date { return value }
            }
        case .yearly(let targetMonth, let targetDay):
            if let thisYear = makeDate(year: year, month: targetMonth, day: targetDay, calendar: calendar),
               thisYear < date {
                return thisYear
            }
            if let lastYear = makeDate(year: year - 1, month: targetMonth, day: targetDay, calendar: calendar) {
                return lastYear
            }
        case .weekly(let weekday):
            var value = calendar.date(byAdding: .day, value: -7, to: date) ?? date
            if let weekday {
                var guardCount = 0
                while calendar.component(.weekday, from: value) != weekday && guardCount < 7 {
                    value = calendar.date(byAdding: .day, value: -1, to: value) ?? value
                    guardCount += 1
                }
            }
            return value
        case .daily(let every):
            return calendar.date(byAdding: .day, value: -max(1, every), to: date) ?? date
        }
        return cadencePeriodFallback(cadence: cadence, date: date, calendar: calendar)
    }

    private static func cadencePeriodFallback(cadence: RecurrenceCadence, date: Date, calendar: Calendar) -> Date {
        calendar.date(byAdding: .month, value: -1, to: date) ?? date
    }

    // MARK: - 到期生成

    public struct Materialization: Sendable {
        public let occurrences: [RecurringOccurrence]
        /// 推进后的计划（nextDueAt 已更新、generatedCount 已累加）。
        public let updatedPlans: [RecurringPlan]
    }

    /// 计算到期该生成的期数。**纯函数**，不触碰账本——写入由调用方负责。
    ///
    /// - `existingPeriodKeys`：已经生成过的期次（幂等去重，避免重复记账）。
    /// - `maxPerPlan`：单个计划一次性最多补记几期（长期没用 App 时不至于一次冒出 36 笔）。
    public static func materialize(
        plans: [RecurringPlan],
        now: Date,
        existingPeriodKeys: Set<String>,
        maxPerPlan: Int = 6,
        calendar: Calendar = .current,
        periodKeyFor: (RecurringPlanID, Date) -> String
    ) -> Materialization {
        let today = calendar.startOfDay(for: now)
        var occurrences: [RecurringOccurrence] = []
        var updated: [RecurringPlan] = []

        for plan in plans {
            guard plan.isActive, plan.amountMinor > 0 else { updated.append(plan); continue }
            var due = plan.nextDueAt
            var count = plan.generatedCount
            var produced = 0
            // 从 nextDueAt 起把已经到期的期次都补上（可解释：用户看得见"补了哪几期"）
            while due <= today && produced < maxPerPlan {
                let key = periodKeyFor(plan.id, due)
                if !existingPeriodKeys.contains(key) {
                    occurrences.append(RecurringOccurrence(
                        planID: plan.id, name: plan.name, amountMinor: plan.amountMinor,
                        currency: plan.currency, categoryID: plan.categoryID, accountID: plan.accountID,
                        dueDate: due, periodKey: key,
                        nextDueAfter: nextDue(after: due, cadence: plan.cadence, calendar: calendar)
                    ))
                }
                produced += 1
                count += 1
                due = nextDue(after: due, cadence: plan.cadence, calendar: calendar)
            }
            var done = plan
            done.nextDueAt = due
            done.generatedCount = count
            updated.append(done)
        }
        return Materialization(occurrences: occurrences, updatedPlans: updated)
    }

    /// 幂等键：同一计划同一账期。按**本地日历**取年月日，避免时区导致跨天。
    public static func periodKey(planID: RecurringPlanID, dueDate: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: dueDate)
        let year = components.year ?? 0
        let month = components.month ?? 0
        let day = components.day ?? 0
        return String(format: "%@@%04d-%02d-%02d", planID.rawValue, year, month, day)
    }
}
