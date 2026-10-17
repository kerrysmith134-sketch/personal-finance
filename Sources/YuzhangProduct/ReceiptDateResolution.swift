import Foundation

/// **票面日期**的采纳规则。
///
/// ## 为什么需要它
///
/// 小票判读层（`ReceiptInterpreter`）一直会返回 `dateISO`——**花了 token 算出来，却没有任何消费者**
/// （`grep dateISO App/` 为 0）。于是"昨天买的东西今天才扫码记账"只能记成今天，
/// 而日期错了会让**月度统计串期**（这正是用户提过的补记问题）。
///
/// 所以这里把"票面日期能不能采纳"写成**可测的纯函数**，而不是散在视图里判断。
///
/// ## 什么情况下**不采纳**
///
/// - 解析不出来（模型给的格式不对）；
/// - **未来日期**：小票不可能开在未来，多数是模型读错了年份（票面印着"2026"而实际是别的字段）；
/// - 过于久远：多半是把编号/电话当成了日期。
///
/// 宁可退回今天（用户能看见并自己改），也不要静默写一个错的日期。
public enum ReceiptDateResolution {

    /// 采纳的最早年份（早于此的一律视为误读）。
    public static let earliestYear = 2000

    /// 解析票面日期。
    ///
    /// - Parameters:
    ///   - dateISO: 模型返回的 ISO 日期字符串（`yyyy-MM-dd` 或完整 ISO8601）
    ///   - now: 参考时刻（用于拒绝未来日期）
    ///   - calendar: 注入以便可测
    /// - Returns: 该日期**当天零点**；不可采纳则 nil。
    public static func resolve(
        dateISO: String?, now: Date, calendar: Calendar
    ) -> Date? {
        guard let dateISO, !dateISO.isEmpty else { return nil }
        guard let parsed = parse(dateISO) else { return nil }

        // 未来日期不可采纳：小票不会开在未来。
        // 用"当天零点"比较，避免"今天的票在下午扫码"被误判为未来。
        let day = calendar.startOfDay(for: parsed)
        let today = calendar.startOfDay(for: now)
        guard day <= today else { return nil }

        guard let earliest = calendar.date(from: DateComponents(year: earliestYear, month: 1, day: 1)),
              day >= earliest else { return nil }
        return day
    }

    /// 是否**采纳了**（用于给用户一句说明——采纳与不采纳都要能解释）。
    public static func note(dateISO: String?, now: Date, calendar: Calendar) -> String? {
        guard let resolved = resolve(dateISO: dateISO, now: now, calendar: calendar) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "M月d日"
        return "已按票面日期（\(formatter.string(from: resolved))）记账。"
    }

    static func parse(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 纯日期（`yyyy-MM-dd`）按**本地日历**解释——`ISO8601DateFormatter` 会当 UTC，
        // 于是"2026-10-13"在东八区变成 10-13 08:00，跨时区时可能落到前一天/后一天。
        let dateOnly = DateFormatter()
        dateOnly.locale = Locale(identifier: "en_US_POSIX")
        dateOnly.timeZone = TimeZone(identifier: "UTC")
        dateOnly.dateFormat = "yyyy-MM-dd"
        if let parsed = dateOnly.date(from: String(trimmed.prefix(10))), trimmed.count >= 10 {
            return parsed
        }
        return ISO8601DateFormatter().date(from: trimmed)
    }
}
