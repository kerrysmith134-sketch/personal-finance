import Foundation
import YuzhangDomain

// DateResolver：把 dateExpression（「昨天晚上」「今天中午」「10月12日」）确定性解析为 Date。
// LLM 永远不直接产生日期（INV-17：时间必须可 Replay）。
// 规则冻结：早上/上午=08:00，中午=12:00，下午=15:00，晚上=20:00，半夜=23:00，
// 仅日期无时段=12:00，无时间词=reference 本身。

public enum DateResolverError: Error, Equatable, Sendable {
    case unresolvable(String)
}

public enum DateResolver {
    static let hourMap: [(keyword: String, hour: Int)] = [
        ("半夜", 23), ("早上", 8), ("上午", 8), ("中午", 12), ("下午", 15), ("晚上", 20),
    ]

    public static func resolve(
        expression: String?,
        reference: Date,
        timeZone: TimeZone = .current
    ) -> Date? {
        guard let expression, !expression.isEmpty else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        // 相对天数偏移
        var dayOffset = 0
        var base = expression
        if expression.hasPrefix("大前天") { dayOffset = -3; base = String(expression.dropFirst(3)) }
        else if expression.hasPrefix("前天") { dayOffset = -2; base = String(expression.dropFirst(2)) }
        else if expression.hasPrefix("昨天") || expression == "昨晚" { dayOffset = -1; base = expression == "昨晚" ? "晚上" : String(expression.dropFirst(2)) }
        else if expression.hasPrefix("今天") || expression == "今早" { dayOffset = 0; base = expression == "今早" ? "早上" : String(expression.dropFirst(2)) }
        else if expression.hasPrefix("明天") { dayOffset = 1; base = String(expression.dropFirst(2)) }
        else if expression.hasPrefix("后天") { dayOffset = 2; base = String(expression.dropFirst(2)) }
        else if expression.hasPrefix("大后天") { dayOffset = 3; base = String(expression.dropFirst(3)) }
        else if expression == "去年" { return calendar.date(byAdding: .year, value: -1, to: reference) }
        else if expression == "上周" || expression == "本周" || expression == "这周" {
            return calendar.date(byAdding: .day, value: expression == "上周" ? -7 : 0, to: reference)
        } else if expression == "上个月" {
            return calendar.date(byAdding: .month, value: -1, to: reference)
        } else if expression == "这个月" {
            return reference
        }

        // 周几词（v1.3）：语义裁决——
        //   「周六」= 最近一次（含今天；记账语境以已发生为主）
        //   「上周六」= 最近一次再 -7 天；「下周三」= 严格未来
        //   「周末」= 最近一次周六
        if let weekdayDate = resolveWeekday(expression, reference: reference, calendar: calendar) {
            return weekdayDate
        }

        // X月X日 / X号
        if let dateMatch = firstMatch(pattern: "(\\d{1,2})月(\\d{1,2})[日号]", in: expression) {
            return makeDate(month: dateMatch.0, day: dateMatch.1, hour: 12, minute: 0, reference: reference, calendar: calendar)
        }
        if let dayMatch = firstMatch(pattern: "^(\\d{1,2})[日号]$", in: expression) {
            var comps = calendar.dateComponents([.year, .month], from: reference)
            comps.day = dayMatch.0
            comps.hour = 12; comps.minute = 0
            return calendar.date(from: comps)
        }

        // 时段
        var hour: Int? = nil
        for (keyword, h) in hourMap where base.contains(keyword) {
            hour = h
            break
        }

        guard let date = calendar.date(byAdding: .day, value: dayOffset, to: reference) else { return nil }
        var comps = calendar.dateComponents([.year, .month, .day], from: date)
        comps.hour = hour ?? 12
        comps.minute = 0
        return calendar.date(from: comps)
    }

    /// 周几词 → 日期（Calendar 约定：1=周日 … 7=周六）。
    static func resolveWeekday(_ expression: String, reference: Date, calendar: Calendar) -> Date? {
        var prefix = 0 // 0=最近一次 1=上周 -1=下周
        var rest = expression
        if expression.hasPrefix("上周") { prefix = 1; rest = String(expression.dropFirst(2)) }
        else if expression.hasPrefix("本周") || expression.hasPrefix("这周") { prefix = 0; rest = String(expression.dropFirst(2)) }
        else if expression.hasPrefix("下周") { prefix = -1; rest = String(expression.dropFirst(2)) }

        let weekdayNumber: Int?
        if expression == "周末" {
            weekdayNumber = 7 // 周六
        } else {
            // 剥离「周/星期」词干（「上周六」的 rest 已是「六」，无需再剥）
            var dayPart = rest
            if dayPart.hasPrefix("星期") { dayPart = String(dayPart.dropFirst(2)) }
            else if dayPart.hasPrefix("周") { dayPart = String(dayPart.dropFirst(1)) }
            guard let ch = dayPart.first else { return nil }
            switch ch {
            case "日", "天": weekdayNumber = 1
            case "一": weekdayNumber = 2
            case "二": weekdayNumber = 3
            case "三": weekdayNumber = 4
            case "四": weekdayNumber = 5
            case "五": weekdayNumber = 6
            case "六": weekdayNumber = 7
            default: weekdayNumber = nil
            }
        }
        guard let target = weekdayNumber else { return nil }

        let today = calendar.startOfDay(for: reference)
        let current = calendar.component(.weekday, from: today)
        var delta = target - current
        if prefix == 1 {
            delta -= 7 // 上周X：最近一次再往前一周
        } else if prefix == -1 {
            if delta <= 0 { delta += 7 } // 下周X：严格未来
        } else {
            if delta > 0 { delta -= 7 } // 最近一次（含今天）
        }
        guard let day = calendar.date(byAdding: .day, value: delta, to: today) else { return nil }
        var comps = calendar.dateComponents([.year, .month, .day], from: day)
        var hour = 12
        for (keyword, h) in hourMap where expression.contains(keyword) {
            hour = h
            break
        }
        comps.hour = hour
        comps.minute = 0
        return calendar.date(from: comps)
    }

    private static func firstMatch(pattern: String, in text: String) -> (Int, Int)? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges >= 3,
              let m1 = Range(match.range(at: 1), in: text), let m2 = Range(match.range(at: 2), in: text)
        else { return nil }
        return (Int(text[m1]) ?? 0, Int(text[m2]) ?? 0)
    }

    private static func makeDate(
        month: Int, day: Int, hour: Int, minute: Int,
        reference: Date, calendar: Calendar
    ) -> Date? {
        var comps = calendar.dateComponents([.year], from: reference)
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        guard let date = calendar.date(from: comps) else { return nil }
        // 往返校验：2月30日 这类不存在日期会被 Calendar 归一化滚动，必须拒绝（R2 TDD）
        let roundTrip = calendar.dateComponents([.year, .month, .day], from: date)
        if roundTrip.month != comps.month || roundTrip.day != comps.day { return nil }
        // 未来日期取去年（「最近一次」语义：10 月说「5月20日」指今年 5 月）
        if date > reference {
            comps.year = (comps.year ?? calendar.component(.year, from: reference)) - 1
            guard let rolled = calendar.date(from: comps) else { return nil }
            let r2 = calendar.dateComponents([.month, .day], from: rolled)
            if r2.month != comps.month || r2.day != comps.day { return nil }
            return rolled
        }
        return date
    }
}
