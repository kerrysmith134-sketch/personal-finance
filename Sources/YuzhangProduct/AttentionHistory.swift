import Foundation
import YuzhangFinance

// 注意力口径（打扰 vs 留档）的**唯一消费侧事实源**（task-2：silent 留档不得
// 计入预算 / 推送门槛）。
//
// 为什么必须单独成文件（根因）：系统文档自相矛盾、代码违反自己的契约——
// `LedgerStore.recordIntervention` 写明「Silent 也记录：留档不等于打扰」
// （决策透明要留档，写入侧故意不过滤），但消费侧 `AppModel.consumedToday`
// 只按同日过滤、**没排 silent**，且喂给它的 history 在映射时把 channel 丢了
// （断链点 `pastInterventions.map { (episodeKey, at) }`——下游盲算）：
//   1. silent 记录吃注意力预算：P4 的 defaultChannel 就是 .silent，每评估一次
//      落一条 → 当天真实 P2/P3 的预算位被静默项偷走（INV-19「一切打扰计入
//      Attention Cost」——silent 不是打扰）；
//   2. silent 记录进 NotificationGate.canPush：被当成「同一话题 24h 内已提醒过」
//      （去重误杀，用户根本没看过）+ 被计入「今日推送已达上限」（silent 不是推送）。
//
// 两种口径**不能混用**（回归防点，改错方向会修出更糟的 bug）：
//   - 打扰口径（consumedToday / disturbanceOnly）：排除 silent——静默不是打扰；
//   - 录制去重（recentlyRecorded）：silent 计划查**全部**记录（含 silent，
//     防同一话题每次启动都「没见过」→ 重复落档 → interventions 表被刷爆
//     （fetchInterventions limit 50）→ 真实推送记录被挤出窗口 → 去重失效、
//     重复推送）；非 silent 计划只查**非 silent** 记录（旧 silent 不能挡住
//     一次真实推送的落档）。
//
// 时钟卫生：consumedToday / recentlyRecorded 的 now、calendar 全部由调用方注入，
// 不读 `Calendar.current` / `Date()`——生产函数不注入时钟 = 测试只能赌机器
// 时区（同 commit 80a63b9 那轮修的类别；这里轮到生产函数自己）。

/// 一条历史干预（Product 入口用自带 struct，**不碰 YuzhangData 的
/// InterventionRecord**——依赖方向：Product 不引 Data，通道在这里只是字符串）。
public struct AttentionEvent: Sendable, Equatable {
    public let episodeKey: String
    public let at: Date
    /// `InterventionType.rawValue`（调用方传 `plan.channel.rawValue` / 记录的 channel）。
    public let channel: String

    public init(episodeKey: String, at: Date, channel: String) {
        self.episodeKey = episodeKey
        self.at = at
        self.channel = channel
    }
}

public enum AttentionHistory {
    /// 打扰口径（「留档不等于打扰」的消费侧落实）：非 silent 才算打扰。
    /// 保序——下游 canPush 的同话题判定依赖时间序可读性，filter 天然保序。
    public static func disturbanceOnly(_ events: [AttentionEvent]) -> [(episodeKey: String, at: Date)] {
        events
            .filter { $0.channel != InterventionType.silent.rawValue }
            .map { (episodeKey: $0.episodeKey, at: $0.at) }
    }

    /// 今日已消耗的注意力：排除 silent + 注入 now/calendar（时钟卫生）。
    ///
    /// 为什么排 silent：`recordIntervention` 文档「Silent 也记录：留档不等于
    /// 打扰」——写入侧故意留档（决策透明），但消费侧（预算）只认**打扰**。
    /// P4 的 defaultChannel 就是 .silent，每评估一次落一条，不排掉它当天
    /// 真实 P2/P3 的预算位就被静默项偷走（INV-19「一切打扰计入 Attention
    /// Cost」——silent 不是打扰）。
    ///
    /// 为什么注入 now/calendar：原实现内部读 `Calendar.current` + `Date()`，
    /// 生产函数不注入时钟 = 测试只能赌机器时区（同 80a63b9 那轮修的类别，
    /// 这轮轮到生产函数自己）。`now` 必须与调用方喂给 ControlTower 的 now
    /// 同源，否则预算与门槛用两个"今天"。
    public static func consumedToday(
        _ events: [AttentionEvent], now: Date, calendar: Calendar
    ) -> Int {
        events.filter {
            $0.channel != InterventionType.silent.rawValue
                && calendar.isDate($0.at, inSameDayAs: now)
        }.count
    }

    /// 录制去重：这个 episode 最近是否已经落过档（在 cooldownHours 窗口内）。
    ///
    /// 口径按**计划自己的通道**分家（回归防点，见文件头）：
    ///   - silent 计划 → 查全部记录（含 silent）：silent 话题每次启动评估都会
    ///     再次浮出，不查 silent 记录就会重复落档、刷爆 interventions 窗口；
    ///   - 非 silent 计划 → 只查非 silent 记录：用户没看过的静默留档不能
    ///     冒充「已提醒过」，否则一次真实推送永远落不了档。
    ///
    /// 最新一条比对（取该 episodeKey 过滤后记录里最大的 at），与原
    /// `seenRecently` 的 `now.timeIntervalSince(at) < window` 语义一致。
    public static func recentlyRecorded(
        episodeKey: String, channel: String,
        events: [AttentionEvent], now: Date, cooldownHours: Int
    ) -> Bool {
        let isSilentPlan = channel == InterventionType.silent.rawValue
        let relevant = events.filter { event in
            guard event.episodeKey == episodeKey else { return false }
            return isSilentPlan || event.channel != InterventionType.silent.rawValue
        }
        guard let last = relevant.map(\.at).max() else { return false }
        return now.timeIntervalSince(last) < Double(cooldownHours) * 3600
    }
}
