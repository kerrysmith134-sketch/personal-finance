import Foundation

// Product 包：SwiftUI 视图层（Home / Ledger / Ask / Me 四 Tab，冻结不加第五个）。
// iOS App target 在 Xcode 工程中创建；本包当前仅承载跨平台可编译的产品层类型。
// View 禁止直接接触 Finance/AI/Data 类型（INV-04），一律经 Financial API / ViewModelState。

public enum AppTab: String, CaseIterable, Sendable {
    case home
    case ledger
    case ask
    case me
}

/// 记账目标：输入→解析→Draft→确认→入账 < 10 秒（docs/05 §2）。
public enum PerformanceBudget {
    public static let recordFlowSeconds: TimeInterval = 10
    public static let voiceToCardSeconds: TimeInterval = 1.5
    public static let localParseMilliseconds: Int = 500
    public static let coldStartSeconds: TimeInterval = 60 - 53 // Time to Financial Value < 60s
}


/// 报表周期（PRD §9.4：周/月/年/自定义 → v1.2 三档）。表现层逻辑，随 UI 层走。
public enum ReportPeriod: String, CaseIterable, Sendable {
    case month = "本月"
    case last30 = "近 30 天"
    case year = "今年"

    public var interval: DateInterval {
        let cal = Calendar.current
        let now = Date()
        switch self {
        case .month:
            let start = cal.date(from: cal.dateComponents([.year, .month], from: now))!
            return DateInterval(start: start, duration: now.timeIntervalSince(start))
        case .last30:
            return DateInterval(start: now.addingTimeInterval(-30 * 86_400), duration: 30 * 86_400)
        case .year:
            let start = cal.date(from: cal.dateComponents([.year], from: now))!
            return DateInterval(start: start, duration: now.timeIntervalSince(start))
        }
    }
}


/// 金额展示策略（冻结规格：禁止假精确）。
/// - 精确值：有分则显示两位，否则整数
/// - 近似值：取整到百元（¥12,062.74 → ¥12,100），永不显示分
public enum YZMoney {
    /// 金额展示。**负数的符号在 ¥ 之前**（`-¥15` 而不是 `¥-15`）——
    /// 首页净值、退款冲减、变化量都会出现负数，`¥-15` 不是中文/会计里的写法。
    public static func format(minor: Int64, approximate: Bool = false) -> String {
        if minor < 0 {
            return "-" + format(minor: -minor, approximate: approximate)
        }
        if approximate {
            let yuan = Double(minor) / 100
            let rounded = (yuan / 100).rounded() * 100
            return "¥" + grouped(Int64(rounded))
        }
        let hasCents = minor % 100 != 0
        if hasCents {
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            formatter.groupingSeparator = ","
            formatter.minimumFractionDigits = 2
            formatter.maximumFractionDigits = 2
            let yuan = Double(minor) / 100
            return "¥" + (formatter.string(from: NSNumber(value: yuan)) ?? String(format: "%.2f", yuan))
        }
        return "¥" + grouped(minor / 100)
    }

    private static func grouped(_ value: Int64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    /// 图表坐标轴用的紧凑金额（≥1 万按「万」，否则整数元），避免轴标签挤占画布。
    public static func compactYuan(_ yuan: Double) -> String {
        if abs(yuan) >= 10_000 {
            let wan = yuan / 10_000
            return (wan == wan.rounded() ? String(format: "%.0f", wan) : String(format: "%.1f", wan)) + "万"
        }
        return String(format: "%.0f", yuan)
    }
}
