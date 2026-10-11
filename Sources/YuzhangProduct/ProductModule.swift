import Foundation
import YuzhangFinance
import YuzhangShared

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
/// 每日简报的推送时点。
///
/// 为什么不能在"用户打开 App 之后 60 秒"推：那一刻用户**正看着 App**，
/// 屏幕上的「需要你注意」已经有同样的内容——这条通知纯属打扰，
/// 而且深夜打开也会在 1 分钟后弹出来。简报是"早上看一眼"的东西，
/// 时点应当稳定（默认 9:00），与用户何时打开 App 无关。
public enum DailyBriefSchedule {
    public static let hour = 9
    public static let minute = 0

    /// 下一个推送时刻：今天 9:00 还没到就是今天，否则明天。
    public static func nextFireDate(from now: Date, calendar: Calendar = .current) -> Date {
        var components = calendar.dateComponents([.year, .month, .day], from: now)
        components.hour = hour
        components.minute = minute
        components.second = 0
        if let today = calendar.date(from: components), today > now { return today }
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) ?? now
        var nextComponents = calendar.dateComponents([.year, .month, .day], from: tomorrow)
        nextComponents.hour = hour
        nextComponents.minute = minute
        nextComponents.second = 0
        return calendar.date(from: nextComponents) ?? now.addingTimeInterval(86_400)
    }

    public static func triggerComponents(calendar: Calendar = .current) -> DateComponents {
        var components = DateComponents()
        components.calendar = calendar
        components.hour = hour
        components.minute = minute
        return components
    }
}

/// 通知权限相关的用户可见错误。
///
/// 为什么要有它：排期用的是 `try?`，权限被拒时**静默失败**——
/// 开关显示"已开启每周摘要"，系统却永远不会送达（用户以为开了）。
/// 权限被拒必须说出来并给出路（这也是"不能静默失败"这条纪律）。
public enum NotificationPermissionError: LocalizedError, Equatable, Sendable {
    case denied

    public var errorDescription: String? {
        switch self {
        case .denied: return "系统通知权限被拒绝：请在「设置 → 通知 → 语账」里允许，再回来打开"
        }
    }
}

/// 每周摘要的排期口径（**纯逻辑，可测**）。
///
/// 为什么需要它：此前用"下一次周日 20:00 + repeats:false"排期，
/// 于是名为「每周摘要」的通知**一辈子只响一次**；而且标识符是随机 UUID，
/// 用户重复开启会排队多条、想关也关不掉（没有标识符可取消）。
/// 现在：固定的标识符 + 每周重复触发；开启即替换、关闭即取消。
public enum WeeklySummarySchedule {
    /// 固定标识符：这样"再开启"是替换而不是叠加，"关闭"也取消得掉。
    public static let identifier = "yuzhang.weekly-summary"
    /// 周日（Calendar 的 weekday=1）20:00。
    public static let weekday = 1
    public static let hour = 20

    public static func triggerComponents(calendar: Calendar = .current) -> DateComponents {
        var components = DateComponents()
        components.calendar = calendar
        components.weekday = weekday
        components.hour = hour
        components.minute = 0
        return components
    }
}

public enum ReportPeriod: String, CaseIterable, Sendable {
    case month = "本月"
    case last30 = "近 30 天"
    case year = "今年"

    public var interval: DateInterval {
        let cal = Calendar.current
        let now = Date()
        switch self {
        case .month:
            // 走**唯一实现**：右端点必须包含"此刻"这一刻记的账，
            // 否则账本页会漏掉刚记的那笔，而首页/Ask 计入——同一分钟两个数。
            return currentMonthToDateInterval(reference: now, calendar: cal)
        case .last30:
            return DateInterval(start: now.addingTimeInterval(-30 * 86_400), duration: 30 * 86_400)
        case .year:
            return currentYearToDateInterval(reference: now, calendar: cal)
        }
    }
}


/// 金额展示策略（冻结规格：禁止假精确）。
/// - 精确值：有分则显示两位，否则整数
/// - 近似值：取整到百元（¥12,062.74 → ¥12,100），永不显示分
public enum YZMoney {
    /// 金额展示统一走 Shared 的 `MoneyText`（唯一实现）。
    /// 保留本类型是为了不破坏既有调用点；**不要**在这里重新实现格式逻辑。
    public static func format(minor: Int64, approximate: Bool = false) -> String {
        MoneyText.format(minor: minor, approximate: approximate)
    }

    public static func format(yuan: Double, approximate: Bool = false) -> String {
        MoneyText.format(yuan: yuan, approximate: approximate)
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

// MARK: - 密钥存储（API Key 不该躺在 UserDefaults 里）

/// 密钥存取抽象。生产用 Keychain（见 App 的 `KeychainSecretStore`），
/// 测试与降级用内存实现。
public protocol SecretStoring: AnyObject, Sendable {
    /// 返回是否写入成功。**失败必须能被上层看到**——密钥写不进安全存储时
    /// 不能让用户以为"存好了"。
    @discardableResult func save(_ value: String, for key: String) -> Bool
    func read(_ key: String) -> String?
    func delete(_ key: String)
}

/// 内存实现：测试用；也作为**无法访问 Keychain 时的降级**（此时必须如实告知）。
public final class InMemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    public init() {}
    @discardableResult
    public func save(_ value: String, for key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        storage[key] = value
        return true
    }
    public func read(_ key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return storage[key]
    }
    public func delete(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        storage.removeValue(forKey: key)
    }
}

/// 把历史版本的密钥从 UserDefaults 搬进安全存储。
///
/// 背景：云端 AI 的 API Key 原先存在 `UserDefaults` 里——那只是容器中的一个**明文 plist**，
/// 任何能读到文件的人（越狱设备、备份提取）都能拿到。密钥属于钥匙串该管的东西。
/// 这里做一次性搬迁：读到旧值 → 写进安全存储 → **把旧位置抹掉**（否则"搬了"没有意义）。
public enum SecretMigration {
    /// 云端 API Key 的存储键（历史上它在 UserDefaults 里，现在应在 Keychain）。
    public static let defaultsKey = "yuzhang.cloudAI.key"

    /// 返回是否发生了搬迁。
    @discardableResult
    public static func migrateToSecureStore(
        key: String,
        secureStore: SecretStoring,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard let legacy = defaults.string(forKey: key), !legacy.isEmpty else { return false }
        guard secureStore.save(legacy, for: key) else { return false }
        // 只有确认安全存储里读得回来，才敢删旧值——否则就变成"两边都没了"
        guard secureStore.read(key) == legacy else { return false }
        defaults.removeObject(forKey: key)
        return true
    }
}

// MARK: - 导出文件名（可测，且必须能一眼看出是什么、什么时候导的）

public enum ExportKind: String, Sendable {
    case transactionsCSV = "账目"
    case fullBackup = "完整备份"

    public var fileExtension: String {
        switch self {
        case .transactionsCSV: return "csv"
        case .fullBackup: return "json"
        }
    }
}

public enum ExportNaming {
    /// `语账-账目-2026-10-10.csv`：带日期是为了**多份导出能共存**，
    /// 也为了用户日后在「文件」里一眼认出来（此前是固定名 yuzhang-backup.json，导出两次互相覆盖）。
    public static func fileName(kind: ExportKind, date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 0
        let month = components.month ?? 0
        let day = components.day ?? 0
        return String(format: "语账-%@-%04d-%02d-%02d.%@", kind.rawValue, year, month, day, kind.fileExtension)
    }

    /// 写入导出文件，返回**文件 URL**（分享文件而不是分享字符串：
    /// 字符串在分享面板里只能复制文本，存不成 .csv，也打不开 Numbers/Excel）。
    public static func write(
        _ contents: Data,
        kind: ExportKind,
        date: Date = Date(),
        directory: URL? = nil
    ) throws -> URL {
        let base = directory ?? FileManager.default.temporaryDirectory
        let url = base.appending(path: fileName(kind: kind, date: date))
        try contents.write(to: url, options: .atomic)
        return url
    }
}
