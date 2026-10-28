import Foundation
import YuzhangShared

// 小组件共享快照：App 把「可放心使用」写到 App Group 容器，小组件只读这一份 JSON。
//
// 为什么只共享快照、不共享数据库：
//   1) 小组件的读时限极短，开 SQLite + 重放账本会超时；快照是 O(1)；
//   2) 账本本体不出 App 沙盒（隐私承诺的最小暴露面）；
//   3) 快照写失败不影响主链路（小组件显示上次的值或引导态）。
//
// 放在 Product（可测层）而不是 App 壳里的原因：这份数据的**过期判定与向前兼容**
// 是纯逻辑，必须能被测试覆盖——小组件最忌讳的是"显示一个早就过期的数字，
// 用户以为那就是现在的余额"。

public struct WidgetSnapshot: Codable, Sendable, Equatable {
    /// 快照结构版本：**加字段时必须递增**，并保证旧版本仍能解码（见 decode）。
    public static let currentSchemaVersion = 2

    public let schemaVersion: Int
    public let safeToSpendText: String
    public let monthSpentText: String
    public let monthProgressPercent: Int
    public let healthText: String
    public let updatedAt: Date
    /// 预算偏快/超支的一句话（无则 nil）——小组件上最有行动价值的信息
    public let budgetAlert: String?
    /// "可放心使用"这个数字是不是近似值（C-04）。
    /// 修前 `.exact` 与 `.approximate` 走同一个格式化分支、都按"约"展示——
    /// 确定值与估算值在小组件上 indistinguishable，等于把估算当事实。
    public let safeToSpendIsApproximate: Bool?
    /// 写入这份快照时的账本版本与世代（C-03）。
    /// 小组件据此判断快照是否落后于账本（此前只有 `updatedAt`，无法与账本对齐）。
    public let ledgerVersion: Int64?
    public let ledgerGeneration: Int64?
    /// 写入这份快照时账本的完整性（B-43）。
    /// 小组件据此在数字旁标注"暂定/数据不完整"，而不是把不完整数据当确定值展示。
    /// 旧快照没有这个字段 → 解码为 nil（显示时按 unknown 处理）。
    public let dataCompleteness: String?

    /// 最近 7 天的「可放心花」（scheme v2 新增）。
    /// 小组件据此展示迷你趋势——只放**已经写过的历史点**，不回算。
    /// 旧快照没有这个字段 → 解码为 nil（小组件按"无趋势"处理）。
    public let safeToSpendTrend: [TrendPoint]?

    /// 一天一个点：金额文本 + 是否近似（与卡片同一口径，避免小组件自己换算）。
    public struct TrendPoint: Codable, Sendable, Equatable, Hashable {
        public let day: Date          // 当日零点（按写入时的日历）
        public let text: String
        public let approximate: Bool

        public init(day: Date, text: String, approximate: Bool) {
            self.day = day
            self.text = text
            self.approximate = approximate
        }
    }

    public static let fileName = "widget-snapshot.json"

    public init(
        safeToSpendText: String, monthSpentText: String, monthProgressPercent: Int,
        healthText: String, updatedAt: Date, budgetAlert: String?,
        dataCompleteness: String? = nil,
        safeToSpendIsApproximate: Bool? = nil,
        ledgerVersion: Int64? = nil,
        ledgerGeneration: Int64? = nil,
        safeToSpendTrend: [TrendPoint]? = nil,
        schemaVersion: Int = WidgetSnapshot.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.safeToSpendText = safeToSpendText
        self.monthSpentText = monthSpentText
        self.monthProgressPercent = monthProgressPercent
        self.healthText = healthText
        self.updatedAt = updatedAt
        self.budgetAlert = budgetAlert
        self.dataCompleteness = dataCompleteness
        self.safeToSpendIsApproximate = safeToSpendIsApproximate
        self.ledgerVersion = ledgerVersion
        self.ledgerGeneration = ledgerGeneration
        self.safeToSpendTrend = safeToSpendTrend
    }

    /// **向前兼容**：缺 `schemaVersion` 的旧快照按 1 处理；
    /// 其余字段缺失则解码失败（宁可显示引导态，也不显示半截数字）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        safeToSpendText = try container.decode(String.self, forKey: .safeToSpendText)
        monthSpentText = try container.decode(String.self, forKey: .monthSpentText)
        monthProgressPercent = try container.decode(Int.self, forKey: .monthProgressPercent)
        healthText = try container.decode(String.self, forKey: .healthText)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        budgetAlert = try container.decodeIfPresent(String.self, forKey: .budgetAlert)
        dataCompleteness = try container.decodeIfPresent(String.self, forKey: .dataCompleteness)
        safeToSpendIsApproximate = try container.decodeIfPresent(Bool.self, forKey: .safeToSpendIsApproximate)
        ledgerVersion = try container.decodeIfPresent(Int64.self, forKey: .ledgerVersion)
        ledgerGeneration = try container.decodeIfPresent(Int64.self, forKey: .ledgerGeneration)
        safeToSpendTrend = try container.decodeIfPresent([TrendPoint].self, forKey: .safeToSpendTrend)
    }
}

extension WidgetSnapshot {
    /// 这份快照的数字是否可以当作**确定值**展示（数据完整才算）。
    public var isVerified: Bool { dataCompleteness == "complete" }
    /// 需要挂在数字旁的说明（nil = 无需说明）。
    public var completenessNote: String? {
        switch dataCompleteness {
        case "complete": return nil
        case "degraded": return "暂定"
        case "unknown", nil: return "数据不完整"
        default: return "数据不完整"
        }
    }
}

/// 小组件读到的结果——把"有没有数据、是不是过期"变成**显式状态**，
/// 让界面能如实表达，而不是把过期数字当现值显示。
public enum WidgetSnapshotReadResult: Sendable, Equatable {
    case missing                                  // 从未写过（或容器不可用）
    case fresh(WidgetSnapshot)                    // 可用
    case stale(WidgetSnapshot, age: TimeInterval) // 过了保鲜期，应标注"数据较旧"

    public var snapshot: WidgetSnapshot? {
        switch self {
        case .missing: return nil
        case .fresh(let s), .stale(let s, _): return s
        }
    }

    public var needsRefreshHint: Bool {
        switch self {
        case .missing: return true
        case .stale: return true
        case .fresh: return false
        }
    }
}

public enum WidgetSnapshotStore {
    public static let appGroup = "group.app.yuzhang.shared"
    /// 保鲜期：超过就标注"数据较旧"。
    /// 6 小时的理由：小组件展示的是"本月可放心花"，半天前的值与现在的差别通常不足以误导；
    /// 再旧就该提示用户打开 App 同步。
    public static let freshnessWindow: TimeInterval = 6 * 3_600

    public static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }

    public static var fileURL: URL? {
        containerURL?.appending(path: WidgetSnapshot.fileName)
    }

    /// **App Group 容器当前是否真的可用**。
    ///
    /// ## 为什么要有这个显式信号
    ///
    /// 本轮实测发现一件危险的事：**带上 App Groups entitlement 真机构建会成功**，
    /// 但签名里其实**没有** application-groups（`com.yuzhang.app` 的 profile 未包含该能力，
    /// Xcode **静默丢弃**了它）。也就是说"构建通过"完全不代表"功能生效"。
    ///
    /// 在没有这个信号之前，小组件快照表现为"已实现"——写不进去只有一行日志，
    /// 而将来做小组件的人会以为通道已经通了。现在可以显式问它。
    public static var isAvailable: Bool { containerURL != nil }

    /// 给设置页看的**一句话状态**：小组件到底能不能更新，以及为什么。
    ///
    /// 为什么必须写出来：App Groups 未启用时小组件永远显示"打开 App 同步"，
    /// 用户会以为小组件坏了；而真正原因（签名里没有 application-groups）只有日志里有。
    public static var availabilitySummary: String {
        isAvailable
            ? "可用（小组件会随记账更新）"
            : "不可用：签名里没有 App Groups（需在开发者后台为 App ID 启用 group.app.yuzhang.shared）"
    }

    /// App 侧：刷新/退后台时写快照。
    /// App Group 不可用时（未配置签名、或未在开发者后台创建该 Group）跳过并留日志——
    /// 小组件显示引导态，问题在日志里可见，而不是"悄悄没有数据"。
    @discardableResult
    public static func write(_ snapshot: WidgetSnapshot, to directory: URL? = nil) -> Bool {
        guard let url = directory.map({ $0.appending(path: WidgetSnapshot.fileName) }) ?? fileURL else {
            YuzhangLog.info("App Group 容器不可用（\(appGroup)）——小组件快照未写入")
            return false
        }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(snapshot).write(to: url, options: .atomic)
            return true
        } catch {
            // 增强能力，失败不影响记账主链路——但要可诊断（别静默成谜）
            YuzhangLog.info("小组件快照写入失败：\(error)")
            return false
        }
    }

    /// 清掉快照文件。**清空数据时必须调用**：
    /// 否则"已清空全部本地数据"之后磁盘上还留着一份金额与最近交易，
    /// 小组件/快照读到的就是已删除的数据（隐私承诺就成了半句真话）。
    @discardableResult
    public static func clear(in directory: URL? = containerURL) -> Bool {
        guard let directory else { return false }
        let url = directory.appendingPathComponent(WidgetSnapshot.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        return (try? FileManager.default.removeItem(at: url)) != nil
    }

    /// 小组件侧：读快照并判定新鲜度。
    public static func read(
        now: Date = Date(),
        from directory: URL? = nil,
        freshnessWindow: TimeInterval = WidgetSnapshotStore.freshnessWindow
    ) -> WidgetSnapshotReadResult {
        let url = directory.map { $0.appending(path: WidgetSnapshot.fileName) } ?? fileURL
        guard let url, let data = try? Data(contentsOf: url) else { return .missing }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(WidgetSnapshot.self, from: data) else {
            // 解不出来就当没有（宁可引导用户打开 App，也不显示半截数据）
            return .missing
        }
        let age = now.timeIntervalSince(snapshot.updatedAt)
        // 时间倒流（用户改过系统时间）也算"旧"，否则会永远显示为最新
        return age <= freshnessWindow && age >= 0 ? .fresh(snapshot) : .stale(snapshot, age: age)
    }
}


public extension WidgetSnapshot {
    /// 趋势的一句话描述（VoiceOver / 无障碍用，也是可测的纯逻辑）。
    ///
    /// 为什么放在 Product 而不是小组件视图里：方向判断要能被测试覆盖；
    /// 而小组件视图在单元测试里跑不起来（需要 WidgetKit 上下文）。
    /// 解析不出数字的点会被跳过（降级点不该参与比较）。
    public static func trendSummary(_ points: [TrendPoint]?) -> String? {
        guard let points, points.count >= 2 else { return nil }
        let values = points.compactMap { point -> Double? in
            let digits = point.text.filter { $0.isNumber || $0 == "." || $0 == "-" }
            return Double(digits)
        }
        guard values.count >= 2, let first = values.first, let last = values.last else { return nil }
        let delta = last - first
        let tolerance = max(abs(first) * 0.02, 0.01)   // 2% 以内算持平（避免抖动被读成趋势）
        let direction: String
        if abs(delta) <= tolerance {
            direction = "基本持平"
        } else {
            direction = delta > 0 ? "在上升" : "在下降"
        }
        return "最近 \(points.count) 天可放心花\(direction)"
    }

    /// 换一份趋势数组（保留其他字段）。读写路径用：先沿用历史点，再追加当天点。
    func replacingTrend(_ points: [TrendPoint]?) -> WidgetSnapshot {
        WidgetSnapshot(
            safeToSpendText: safeToSpendText,
            monthSpentText: monthSpentText,
            monthProgressPercent: monthProgressPercent,
            healthText: healthText,
            updatedAt: updatedAt,
            budgetAlert: budgetAlert,
            dataCompleteness: dataCompleteness,
            safeToSpendIsApproximate: safeToSpendIsApproximate,
            ledgerVersion: ledgerVersion,
            ledgerGeneration: ledgerGeneration,
            safeToSpendTrend: points
        )
    }

    /// 追加一个趋势点并返回新快照（**纯函数**，便于测试）。
    ///
    /// 规则：
    ///   · 同一天只保留一个点（后写覆盖先写——当天的"可放心花"会被重算）；
    ///   · 只保留最近 7 个点，按日期升序；
    ///   · 降级/无数字的快照不进入趋势（趋势里不该出现"—"）。
    func appendingTrendPoint(
        _ point: TrendPoint,
        calendar: Calendar = .current,
        maxPoints: Int = 7
    ) -> WidgetSnapshot {
        var points = (safeToSpendTrend ?? []).filter {
            !calendar.isDate($0.day, inSameDayAs: point.day)
        }
        points.append(point)
        points.sort { $0.day < $1.day }
        if points.count > maxPoints {
            points.removeFirst(points.count - maxPoints)
        }
        return WidgetSnapshot(
            safeToSpendText: safeToSpendText,
            monthSpentText: monthSpentText,
            monthProgressPercent: monthProgressPercent,
            healthText: healthText,
            updatedAt: updatedAt,
            budgetAlert: budgetAlert,
            dataCompleteness: dataCompleteness,
            safeToSpendIsApproximate: safeToSpendIsApproximate,
            ledgerVersion: ledgerVersion,
            ledgerGeneration: ledgerGeneration,
            safeToSpendTrend: points
        )
    }

    /// **账本不完整时的降级快照**：只写"发生了什么"，不写任何金额。
    ///
    /// 为什么不保留上一次的数字：小组件上的数字会被当成"现在有多少钱"，
    /// 而账本不干净时那个数已经不可信（B-23/B-43 的同一原则）。
    /// 版本/世代仍然写出去——恢复干净后能判断"这份降级快照对应哪一版"。
    static func degraded(
        ledgerVersion: Int64,
        ledgerGeneration: Int64,
        updatedAt: Date
    ) -> WidgetSnapshot {
        WidgetSnapshot(
            safeToSpendText: "—",
            monthSpentText: "—",
            monthProgressPercent: 0,
            healthText: "账本数据不完整，打开 App 查看",
            updatedAt: updatedAt,
            budgetAlert: nil,
            // 与 `FinancialSnapshot.Completeness.degraded.rawValue` 一致。
            // Product 不依赖 Finance（小组件只读 JSON），所以这里写字面量并注释来源。
            dataCompleteness: "degraded",
            safeToSpendIsApproximate: nil,
            ledgerVersion: ledgerVersion,
            ledgerGeneration: ledgerGeneration
        )
    }
}
