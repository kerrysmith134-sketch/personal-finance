import XCTest
import YuzhangTrust
@testable import YuzhangFinance

/// Chief-of-Staff Runtime：Episode 状态机 / 优先级仲裁 / 注意力预算 / 通知门槛 / Silent Correctness。
/// 冻结原则：大部分事件应 Silent；一切打扰计入 Attention Cost；Notification ≠ Intervention。
final class ChiefOfStaffTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    /// 工作日下午 3 点（非免打扰时段）。
    private var afternoon: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 15))!
    }
    private var night: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 23))!
    }

    private func candidate(
        _ title: String, priority: PriorityLevel, materiality: Double = 0.8,
        value: Double = 0.8, requiresAction: Bool = true, evidence: Int = 3,
        expires: Date? = nil, episode: String = "ep-1"
    ) -> IntelligenceCandidate {
        IntelligenceCandidate(
            source: "test", title: title, detail: "详情", priority: priority,
            materiality: materiality, interventionValue: value,
            requiresAction: requiresAction, evidenceCount: evidence,
            expiresAt: expires, episodeKey: episode
        )
    }

    // MARK: 触发（避免每次交易全量重算）

    func testTriggerWorthiness() {
        XCTAssertTrue(ControlTowerTrigger.appLaunch.warrantsEvaluation)
        XCTAssertTrue(ControlTowerTrigger.scheduledReview.warrantsEvaluation)
        XCTAssertFalse(ControlTowerTrigger.transactionRecorded.warrantsEvaluation,
                       "记账后不重跑所有系统（合并到下次评估）")
        XCTAssertFalse(ControlTowerTrigger.stateChanged.warrantsEvaluation)
    }

    // MARK: Episode 状态机

    func testEpisodeHappyPath() {
        var episode = FinancialEpisode(key: "goal-drift", title: "目标偏离",
                                      state: .detected, priority: .p1,
                                      openedAt: afternoon, lastTransitionAt: afternoon)
        XCTAssertTrue(episode.transition(to: .evaluating, at: afternoon))
        XCTAssertTrue(episode.transition(to: .material, at: afternoon))
        XCTAssertTrue(episode.transition(to: .surfaced, at: afternoon))
        XCTAssertTrue(episode.transition(to: .acknowledged, at: afternoon))
        XCTAssertTrue(episode.transition(to: .monitoring, at: afternoon))
        XCTAssertTrue(episode.transition(to: .resolved, at: afternoon))
        XCTAssertEqual(episode.updates, 6)
    }

    func testIllegalEpisodeTransitionIsRejected() {
        var episode = FinancialEpisode(key: "k", title: "t", state: .detected, priority: .p1,
                                      openedAt: afternoon, lastTransitionAt: afternoon)
        XCTAssertFalse(episode.transition(to: .resolved, at: afternoon), "不能跳过评估直接解决")
        XCTAssertEqual(episode.state, .detected, "非法迁移不改变状态（Fail Closed）")
    }

    func testResolvedEpisodeCanReopen() {
        var episode = FinancialEpisode(key: "k", title: "t", state: .resolved, priority: .p1,
                                      openedAt: afternoon, lastTransitionAt: afternoon)
        XCTAssertTrue(episode.transition(to: .reopened, at: afternoon), "已解决的问题可能复活")
        XCTAssertTrue(episode.transition(to: .evaluating, at: afternoon))
    }

    // MARK: 仲裁与注意力预算

    func testPriorityArbitrationOrdersByPriorityThenScore() {
        let result = ControlTower.evaluate(
            trigger: .appLaunch,
            candidates: [
                candidate("低分 P2", priority: .p2, materiality: 0.3, value: 0.5, episode: "a"),
                candidate("高分 P0", priority: .p0, materiality: 0.9, value: 0.9, episode: "b"),
                candidate("P2 更高分", priority: .p2, materiality: 0.9, value: 0.9, episode: "c"),
            ],
            budget: AttentionBudget(dailyLimit: 3, highPriorityLimit: 2),
            notificationHistory: [], now: afternoon, calendar: calendar
        )
        XCTAssertEqual(result.decisions.first?.rank, 1)
        let first = result.plans.first?.candidate.title
        XCTAssertEqual(first, "高分 P0", "P0 优先于 P2")
        XCTAssertEqual(result.decisions[1].competingCandidates.count, 2, "记录与谁比较过（可审计）")
    }

    func testAttentionBudgetOnlyAllowsThreeNonCritical() {
        let many = (1...5).map { candidate("洞察\($0)", priority: .p3, episode: "e\($0)") }
        let result = ControlTower.evaluate(
            trigger: .scheduledReview, candidates: many,
            budget: AttentionBudget(dailyLimit: 3, highPriorityLimit: 2),
            notificationHistory: [], now: afternoon, calendar: calendar
        )
        let surfaced = result.plans.filter { $0.channel != .silent }
        XCTAssertEqual(surfaced.count, 3, "注意力预算 3 条/天（INV-19）")
        XCTAssertEqual(result.plans.filter { $0.channel == .silent }.count, 2,
                       "超出预算的降级为 Silent 而不是丢弃（仍留档）")
        XCTAssertEqual(result.attentionConsumed, 3)
    }

    func testCriticalPriorityIsNotBlockedByBudget() {
        let critial = candidate("流动性击穿", priority: .p0, episode: "c")
        let fillers = (1...5).map { candidate("洞察\($0)", priority: .p3, episode: "f\($0)") }
        let result = ControlTower.evaluate(
            trigger: .scheduledReview, candidates: [critial] + fillers,
            budget: AttentionBudget(dailyLimit: 1, highPriorityLimit: 1, consumed: 0),
            notificationHistory: [], now: afternoon, calendar: calendar
        )
        let p0plan = result.plans.first { $0.candidate.priority == .p0 }
        XCTAssertNotEqual(p0plan?.channel, .silent, "P0 不受日常预算限制")
    }

    // MARK: 通知门槛

    func testPushRequiresCriticalActionableEvidence() {
        // 非 P0 → 不推送
        XCTAssertFalse(NotificationGate.canPush(
            candidate("目标偏离", priority: .p1), policy: NotificationPolicy(),
            history: [], now: afternoon, calendar: calendar).allowed)
        // P0 但无需行动 → 不推送
        XCTAssertFalse(NotificationGate.canPush(
            candidate("P0 无需行动", priority: .p0, requiresAction: false),
            policy: NotificationPolicy(), history: [], now: afternoon, calendar: calendar).allowed)
        // P0 证据不足 → 不推送
        XCTAssertFalse(NotificationGate.canPush(
            candidate("P0 证据不足", priority: .p0, evidence: 1),
            policy: NotificationPolicy(), history: [], now: afternoon, calendar: calendar).allowed)
        // 合格 → 推送
        XCTAssertTrue(NotificationGate.canPush(
            candidate("流动性击穿", priority: .p0, materiality: 0.9, evidence: 3),
            policy: NotificationPolicy(), history: [], now: afternoon, calendar: calendar).allowed)
    }

    func testQuietHoursSuppressPush() {
        let decision = NotificationGate.canPush(
            candidate("流动性击穿", priority: .p0), policy: NotificationPolicy(),
            history: [], now: night, calendar: calendar
        )
        XCTAssertFalse(decision.allowed)
        XCTAssertTrue(decision.reason.contains("免打扰"))
    }

    /// 免打扰按**调用方注入的日历**判，绝不读机器本地时区（时钟卫生）。
    ///
    /// 背景（2026-11-07 真实红灯）：本测试文件此前不传 calendar，
    /// `canPush` 落到默认 `.current`——夹具 night 是上海 23:00，
    /// 机器时区一变（上海→耶路撒冷）就变成当地 16:00，门放行，断言崩。
    /// 同一时刻两个日历给出相反结论 = 参数真的被用上了，不是摆设。
    func testQuietHoursJudgedByInjectedCalendarNotMachineTimezone() {
        let shanghaiNight = night   // 上海 23:00（免打扰）= 耶路撒冷 16:00（非免打扰）
        var jerusalem = Calendar(identifier: .gregorian)
        jerusalem.timeZone = TimeZone(identifier: "Asia/Jerusalem")!

        XCTAssertFalse(
            NotificationGate.canPush(
                candidate("流动性击穿", priority: .p0), policy: NotificationPolicy(),
                history: [], now: shanghaiNight, calendar: calendar
            ).allowed,
            "上海日历下 23:00 必须被判为免打扰"
        )
        XCTAssertTrue(
            NotificationGate.canPush(
                candidate("流动性击穿", priority: .p0), policy: NotificationPolicy(),
                history: [], now: shanghaiNight, calendar: jerusalem
            ).allowed,
            "同一时刻、耶路撒冷日历下是 16:00，必须放行——证明判定用的是注入的日历"
        )
    }

    func testQuietHoursSpanMidnight() {
        let quiet = QuietHours(startHour: 22, endHour: 8)
        XCTAssertTrue(quiet.contains(hour: 23))
        XCTAssertTrue(quiet.contains(hour: 2))
        XCTAssertTrue(quiet.contains(hour: 7))
        XCTAssertFalse(quiet.contains(hour: 8))
        XCTAssertFalse(quiet.contains(hour: 15))
    }

    func testSameTopicDeduplicatedWithinCooldown() {
        let history = [("liquidity-break", afternoon.addingTimeInterval(-3_600))]
        let decision = NotificationGate.canPush(
            candidate("流动性击穿", priority: .p0, episode: "liquidity-break"),
            policy: NotificationPolicy(), history: history, now: afternoon, calendar: calendar
        )
        XCTAssertFalse(decision.allowed)
        XCTAssertTrue(decision.reason.contains("去重"))
    }

    func testDailyPushCap() {
        let history = (0..<3).map { ("other-\($0)", afternoon.addingTimeInterval(-Double($0) * 3_600)) }
        let decision = NotificationGate.canPush(
            candidate("流动性击穿", priority: .p0, episode: "new"),
            policy: NotificationPolicy(), history: history, now: afternoon, calendar: calendar
        )
        XCTAssertFalse(decision.allowed)
        XCTAssertTrue(decision.reason.contains("上限"))
    }

    // MARK: Negative Assurance 与 Silent Correctness

    func testNoActionHeadlineWhenNothingWorthSurfacing() {
        let result = ControlTower.evaluate(
            trigger: .appLaunch,
            candidates: [candidate("有趣但无关", priority: .p4, requiresAction: false, episode: "x")],
            budget: AttentionBudget(dailyLimit: 3, highPriorityLimit: 2),
            notificationHistory: [], now: afternoon, calendar: calendar
        )
        XCTAssertEqual(result.status, .idle)
        XCTAssertNotNil(result.noActionHeadline, "没有重要的事要明确说出来（Negative Assurance）")
        XCTAssertEqual(result.noActionHeadline, "目前没有需要你处理的重要财务问题。")
        XCTAssertEqual(ControlTower.silentCorrectness(result), 1.0, accuracy: 0.0001)
    }

    func testExpiredCandidatesAreDropped() {
        let expired = candidate("已过期", priority: .p0,
                                expires: afternoon.addingTimeInterval(-60), episode: "e")
        let live = candidate("有效", priority: .p2, episode: "l")
        let result = ControlTower.evaluate(
            trigger: .appLaunch, candidates: [expired, live],
            budget: AttentionBudget(dailyLimit: 3, highPriorityLimit: 2),
            notificationHistory: [], now: afternoon, calendar: calendar
        )
        XCTAssertEqual(result.candidates.count, 1)
        XCTAssertEqual(result.candidates.first?.title, "有效")
    }

    func testPushDowngradesToInAppWhenGateFails() {
        // 深夜的 P0：不推送，但仍在应用内展示（不是丢弃）
        let result = ControlTower.evaluate(
            trigger: .appLaunch,
            candidates: [candidate("流动性击穿", priority: .p0, materiality: 0.95, episode: "lb")],
            budget: AttentionBudget(dailyLimit: 3, highPriorityLimit: 2),
            notificationHistory: [], now: night, calendar: calendar
        )
        XCTAssertEqual(result.plans.first?.channel, .insight, "降级为应用内展示")
        XCTAssertTrue(result.plans.first?.reason.contains("降级") == true)
    }
}
