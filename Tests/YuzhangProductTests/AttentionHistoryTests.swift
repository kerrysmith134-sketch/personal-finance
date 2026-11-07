import XCTest
import YuzhangFinance
@testable import YuzhangProduct

/// 注意力口径（task-2）：silent 留档**不得**计入注意力预算与推送门槛，
/// 但录制去重必须**查得到** silent（否则 interventions 被刷爆 → 重复推送）。
///
/// 第 1 条测试是 bug 的化身：先按现状语义（不排除 silent）写实现 → 红；
/// 加 silent 过滤 → 绿（TDD 真红再绿）。
final class AttentionHistoryTests: XCTestCase {
    private var shanghai: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var losAngeles: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return c
    }

    /// 上海同一天（2026-10-20）上午 10 点。
    private var shanghaiDay: Date {
        shanghai.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 10))!
    }
    private var now: Date { shanghaiDay.addingTimeInterval(3_600) } // 同日 11:00

    private func event(
        _ key: String, at date: Date, channel: InterventionType
    ) -> AttentionEvent {
        AttentionEvent(episodeKey: key, at: date, channel: channel.rawValue)
    }

    // MARK: 1. 打扰口径——consumedToday 排除 silent（bug 的化身）

    /// **真红测试**：3 条同日记录里 2 条是 silent →今日已消耗的注意力应为 1。
    ///
    /// 现状（AppModel.consumedToday）只按同日过滤、没排 silent → 会返回 2：
    /// P4 的 defaultChannel 就是 .silent，每评估一次落一条 silent，当天真实
    /// P2/P3 的预算位被静默项偷走（INV-19：一切打扰计入 Attention Cost——
    /// silent 不是打扰）。
    func testConsumedTodayExcludesSilentRecords() {
        let events = [
            event("p4-noise-1", at: shanghaiDay, channel: .silent),
            event("p4-noise-2", at: shanghaiDay.addingTimeInterval(60), channel: .silent),
            event("p2-real", at: shanghaiDay.addingTimeInterval(120), channel: .insight),
        ]
        XCTAssertEqual(
            AttentionHistory.consumedToday(events, now: now, calendar: shanghai), 1,
            "silent 留档不等于打扰：2 条 silent 不该吃掉当天真实 P2/P3 的预算位"
        )
    }

    /// 昨天的非 silent 记录不算今日消耗（同日过滤仍然生效，别把过滤修没了）。
    func testConsumedTodayStillFiltersByDay() {
        let yesterday = shanghaiDay.addingTimeInterval(-86_400)
        let events = [
            event("yesterday-real", at: yesterday, channel: .insight),
            event("today-real", at: shanghaiDay, channel: .homeBrief),
        ]
        XCTAssertEqual(AttentionHistory.consumedToday(events, now: now, calendar: shanghai), 1)
    }

    // MARK: 2. disturbanceOnly：排除 silent、保序、全 silent → 空

    func testDisturbanceOnlyExcludesSilentPreservesOrder() {
        let events = [
            event("a-silent", at: shanghaiDay, channel: .silent),
            event("b-insight", at: shanghaiDay.addingTimeInterval(60), channel: .insight),
            event("c-urgent", at: shanghaiDay.addingTimeInterval(120), channel: .urgentAlert),
            event("d-silent", at: shanghaiDay.addingTimeInterval(180), channel: .silent),
            event("e-brief", at: shanghaiDay.addingTimeInterval(240), channel: .homeBrief),
        ]
        let result = AttentionHistory.disturbanceOnly(events)
        XCTAssertEqual(result.map(\.episodeKey), ["b-insight", "c-urgent", "e-brief"],
                       "只留非 silent，且保持原顺序（下游按时间判同话题去重）")
        XCTAssertEqual(result.map(\.at), [
            shanghaiDay.addingTimeInterval(60),
            shanghaiDay.addingTimeInterval(120),
            shanghaiDay.addingTimeInterval(240),
        ])
    }

    func testDisturbanceOnlyAllSilentIsEmpty() {
        let events = [
            event("a", at: shanghaiDay, channel: .silent),
            event("b", at: shanghaiDay.addingTimeInterval(60), channel: .silent),
        ]
        XCTAssertTrue(AttentionHistory.disturbanceOnly(events).isEmpty,
                      "全是留档 → 打扰口径下一条都不算（否则 canPush 的今日上限被静默项灌满）")
        XCTAssertTrue(AttentionHistory.disturbanceOnly([]).isEmpty)
    }

    // MARK: 3. 时钟卫生：注入 now/calendar，不是 Calendar.current

    /// 上海 23:00 的记录（now 同为上海同日 23:30）→ 注入上海日历下计入；
    /// 同一绝对时刻对注入美西日历（跨日：上海 10-20 23:00 = 洛杉矶 10-20 08:00，
    /// now 上海 10-20 23:30 = 洛杉矶 10-20 08:30 —— 若 now 取次日凌晨则跨日）
    /// 下不计入。钉住「用注入日历不是 .current」（风格参考
    /// ChiefOfStaffTests.testQuietHoursJudgedByInjectedCalendarNotMachineTimezone）。
    func testConsumedTodayJudgedByInjectedCalendarNotMachineTimezone() {
        let shanghaiNight = shanghai.date(
            from: DateComponents(year: 2026, month: 10, day: 20, hour: 23)
        )!
        // now 取上海次日 01:00：上海日历下与记录不同日；美西日历下
        // 记录=10-20 08:00 PDT、now=10-20 10:00 PDT 同日。
        // 同一绝对时刻对，两个日历给出相反结论 = 判定真的用了注入日历。
        let shanghaiNextDay01 = shanghai.date(
            from: DateComponents(year: 2026, month: 10, day: 21, hour: 1)
        )!
        let events = [event("night-brief", at: shanghaiNight, channel: .insight)]

        XCTAssertEqual(
            AttentionHistory.consumedToday(events, now: shanghaiNextDay01, calendar: shanghai), 0,
            "上海日历：23:00 的记录在 10-20，now 是 10-21 → 跨日不计入"
        )
        XCTAssertEqual(
            AttentionHistory.consumedToday(events, now: shanghaiNextDay01, calendar: losAngeles), 1,
            "美西日历：同一对绝对时刻是 10-20 08:00 与 10-20 10:00 → 同日计入——"
                + "证明判定用的是注入日历，不是机器时区/Calendar.current"
        )
    }

    // MARK: 4. recentlyRecorded 四象限（录制去重的回归防点）

    /// silent 计划 + 近期仅 silent 记录 → **true**。
    /// 回归防点：若把 silent 从历史里滤掉，silent 话题每次启动评估都「没见过」
    /// → 每次启动重复落一条 → interventions 表被刷爆（limit 50）→ 真实推送
    /// 记录被挤出窗口 → 去重失效、重复推送。
    func testRecentlyRecordedSilentPlanSeesSilentHistory() {
        XCTAssertTrue(AttentionHistory.recentlyRecorded(
            episodeKey: "p4-topic", channel: InterventionType.silent.rawValue,
            events: [event("p4-topic", at: shanghaiDay, channel: .silent)],
            now: now, cooldownHours: 24
        ), "silent 计划必须查得到 silent 记录，否则同一话题每次启动重复落档")
    }

    /// 非 silent 计划 + 近期仅 silent 记录 → **false**。
    /// 旧 silent 不能挡住一次真实推送的落档（用户从没看过，不是「已提醒过」）。
    func testRecentlyRecordedNonSilentPlanIgnoresSilentHistory() {
        XCTAssertFalse(AttentionHistory.recentlyRecorded(
            episodeKey: "p2-topic", channel: InterventionType.insight.rawValue,
            events: [event("p2-topic", at: shanghaiDay, channel: .silent)],
            now: now, cooldownHours: 24
        ), "静默留档不能冒充「已提醒过」——真实推送必须落得了档")
    }

    /// 非 silent 计划 + 近期非 silent 记录 → true（真实提醒在冷却内不重复打扰）。
    func testRecentlyRecordedNonSilentPlanSeesRealHistory() {
        XCTAssertTrue(AttentionHistory.recentlyRecorded(
            episodeKey: "p2-topic", channel: InterventionType.insight.rawValue,
            events: [event("p2-topic", at: shanghaiDay, channel: .insight)],
            now: now, cooldownHours: 24
        ))
        // silent 计划查全部：非 silent 记录同样算「已落过档」。
        XCTAssertTrue(AttentionHistory.recentlyRecorded(
            episodeKey: "p2-topic", channel: InterventionType.silent.rawValue,
            events: [event("p2-topic", at: shanghaiDay, channel: .insight)],
            now: now, cooldownHours: 24
        ))
    }

    /// 无记录 → false；超出 cooldownHours → false；别的 episode 的记录不算。
    func testRecentlyRecordedNoRecordOrExpiredCooldown() {
        XCTAssertFalse(AttentionHistory.recentlyRecorded(
            episodeKey: "p2-topic", channel: InterventionType.insight.rawValue,
            events: [], now: now, cooldownHours: 24
        ), "没落过档 → 必须能落")
        XCTAssertFalse(AttentionHistory.recentlyRecorded(
            episodeKey: "p2-topic", channel: InterventionType.insight.rawValue,
            events: [event("p2-topic", at: shanghaiDay, channel: .insight)],
            now: shanghaiDay.addingTimeInterval(25 * 3_600), cooldownHours: 24
        ), "超出冷却窗口 → 可以再落档")
        XCTAssertFalse(AttentionHistory.recentlyRecorded(
            episodeKey: "other-topic", channel: InterventionType.insight.rawValue,
            events: [event("p2-topic", at: shanghaiDay, channel: .insight)],
            now: now, cooldownHours: 24
        ), "别的 episode 的记录不算本 topic 的落档")
    }

    // MARK: 5. 集成钉子：NotificationGate.canPush 的用户可见面

    /// bug 的用户可见面：同话题**只有 silent 记录**时，未过滤的 history 会被
    /// canPush 当成「同一话题 24h 内已提醒过」→ 去重误杀（用户根本没看过）。
    /// 过 disturbanceOnly 后 → 不被拦截。
    func testSilentOnlyHistoryDoesNotDedupBlockPush() {
        let candidate = IntelligenceCandidate(
            source: "cashFlowTimeline", title: "现金可能击穿安全底线",
            detail: "预计触底", priority: .p0, materiality: 0.9, interventionValue: 0.8,
            requiresAction: true, evidenceCount: 3, episodeKey: "buffer-breach"
        )
        let policy = NotificationPolicy()
        let afternoon = shanghai.date(
            from: DateComponents(year: 2026, month: 10, day: 20, hour: 15)
        )!
        let events = [event("buffer-breach", at: afternoon.addingTimeInterval(-3_600),
                            channel: .silent)]

        // 未过滤（现状）：silent 留档被当成「已提醒过」→ 去重误杀。
        let unfilteredHistory = [(episodeKey: "buffer-breach",
                                  at: afternoon.addingTimeInterval(-3_600))]
        let blocked = NotificationGate.canPush(
            candidate, policy: policy, history: unfilteredHistory,
            now: afternoon, calendar: shanghai
        )
        XCTAssertFalse(blocked.allowed, "对照组：未过滤的 silent 记录会误杀真实推送（bug 现状）")
        XCTAssertTrue(blocked.reason.contains("去重"))

        // 过了打扰口径 → silent 不算「提醒过」→ 放行。
        let allowed = NotificationGate.canPush(
            candidate, policy: policy, history: AttentionHistory.disturbanceOnly(events),
            now: afternoon, calendar: shanghai
        )
        XCTAssertTrue(allowed.allowed,
                      "同话题只有 silent 留档 → 用户没被提醒过 → 不得被去重拦截：\(allowed.reason)")
    }

    /// silent 记录也不得灌满「今日推送已达上限」（silent 不是推送）。
    func testSilentOnlyHistoryDoesNotConsumeDailyPushQuota() {
        let candidate = IntelligenceCandidate(
            source: "cashFlowTimeline", title: "现金可能击穿安全底线",
            detail: "预计触底", priority: .p0, materiality: 0.9, interventionValue: 0.8,
            requiresAction: true, evidenceCount: 3, episodeKey: "buffer-breach"
        )
        // 当日已有 3 条（默认 maxDailyNotifications=3）silent 留档、别的 topic。
        let afternoon = shanghai.date(
            from: DateComponents(year: 2026, month: 10, day: 20, hour: 15)
        )!
        let events = (0..<3).map { i in
            AttentionEvent(episodeKey: "silent-topic-\(i)",
                           at: afternoon.addingTimeInterval(-Double(i + 1) * 600),
                           channel: InterventionType.silent.rawValue)
        }
        let policy = NotificationPolicy()

        let blocked = NotificationGate.canPush(
            candidate, policy: policy,
            history: events.map { (episodeKey: $0.episodeKey, at: $0.at) },
            now: afternoon, calendar: shanghai
        )
        XCTAssertFalse(blocked.allowed, "对照组：silent 灌满今日上限会误杀真实推送（bug 现状）")
        XCTAssertTrue(blocked.reason.contains("上限"))

        let allowed = NotificationGate.canPush(
            candidate, policy: policy, history: AttentionHistory.disturbanceOnly(events),
            now: afternoon, calendar: shanghai
        )
        XCTAssertTrue(allowed.allowed,
                      "silent 留档不占推送配额：\(allowed.reason)")
    }
}
