import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 周报与通知策略：**主动打扰类**功能的正确性。
///
/// 这类功能和别的不同——算错了不只是"看着不对"，而是**会打扰人**：
/// 周报数字离谱 → 用户不再信任摘要；通知超过预算/在半夜响 → 用户直接关掉权限，
/// 之后所有提醒都失效。所以这里重点测"该沉默时沉默"与"数字与账本一致"。
final class NotificationAndBriefStressTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        return calendar
    }()
    private let cny = CurrencyCode.cny
    private lazy var reference: Date = calendar.date(from: DateComponents(
        year: 2026, month: 10, day: 20, hour: 15
    ))!

    private func tx(_ type: TransactionType, _ minor: Int64, daysAgo: Int, hour: Int = 12) -> Transaction {
        let day = calendar.date(byAdding: .day, value: -daysAgo, to: reference)!
        let at = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day)!
        return Transaction(
            accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: cny), occurredAt: at, source: .manual
        )
    }

    private func review(_ transactions: [Transaction], goals: [GoalDefinition] = []) -> WeeklyReview {
        WeeklyReviewEngine.weekly(
            transactions: transactions, goals: goals, recurring: [],
            reference: reference, currency: cny, timeZone: calendar.timeZone
        )
    }

    // MARK: - 周报

    /// 空数据：不能崩、不能编数字；要有"这周没什么"的明确说明。
    func testEmptyWeekIsHonest() {
        let brief = review([])
        XCTAssertFalse(brief.sections.isEmpty, "没有数据也要有结构（哪怕一行说明）")
        let text = brief.sections.flatMap(\.lines).joined()
        XCTAssertTrue(text.contains("0") || brief.isAllClear, "空周应给出 0 或明确的『一切正常』，实际：\(text)")
    }

    /// 周报数字必须与账本一致（本周 = 近 7 天）。
    func testWeekNumbersMatchLedger() {
        let transactions = [
            tx(.expense, 12_000, daysAgo: 1),      // 本周
            tx(.expense, 8_000, daysAgo: 3),       // 本周
            tx(.income, 500_000, daysAgo: 2),      // 本周
            tx(.expense, 99_900, daysAgo: 10),     // 上周（不该算进本周）
        ]
        let brief = review(transactions)
        let text = brief.sections.flatMap(\.lines).joined(separator: " ")
        XCTAssertTrue(text.contains("200"), "本周支出应为 ¥200（120+80），实际：\(text)")
        XCTAssertFalse(text.contains("1,199") || text.contains("1199"), "上周的账不能算进本周：\(text)")
    }

    /// 周报要指出"比上周多/少了"——这是它存在的意义（30 秒知道趋势）。
    func testWeekComparesWithLastWeek() {
        let transactions = [
            tx(.expense, 20_000, daysAgo: 2),     // 本周 ¥200
            tx(.expense, 10_000, daysAgo: 9),     // 上周 ¥100
        ]
        let brief = review(transactions)
        let text = brief.sections.flatMap(\.lines).joined(separator: " ")
        XCTAssertTrue(text.contains("多") || text.contains("↑") || text.contains("高"),
                      "比上周翻倍应明确指出增加，实际：\(text)")
    }

    /// 有目标时要带进度；没目标时不能编出一个目标。
    func testGoalsAppearOnlyWhenPresent() {
        let goal = GoalDefinition(
            name: "旅行基金", targetMinor: 100_000_00, currency: cny,
            deadline: calendar.date(byAdding: .month, value: 6, to: reference),
            createdAt: reference.addingTimeInterval(-30 * 86_400)
        )
        let withGoal = review([tx(.expense, 1_000, daysAgo: 1)], goals: [goal])
        let withGoalText = withGoal.sections.flatMap(\.lines).joined(separator: " ")
        XCTAssertTrue(withGoalText.contains("旅行基金"), "有目标应出现在周报里：\(withGoalText)")

        let withoutGoal = review([tx(.expense, 1_000, daysAgo: 1)])
        let withoutGoalText = withoutGoal.sections.flatMap(\.lines).joined(separator: " ")
        XCTAssertFalse(withoutGoalText.contains("旅行基金"), "没目标就不该出现")
    }

    /// 周报不能出现负支出/负收入的荒谬数字。
    func testWeekNeverShowsNegativeAmounts() {
        let transactions = [
            tx(.expense, 1_000, daysAgo: 1),
            tx(.refund, 5_000, daysAgo: 2),        // 退款比支出还多
        ]
        let brief = review(transactions)
        let text = brief.sections.flatMap(\.lines).joined(separator: " ")
        XCTAssertFalse(text.contains("-¥") || text.contains("−¥"), "不该出现负金额：\(text)")
    }

    // MARK: - 免打扰时段

    /// 跨午夜的静默区间必须正确判定（22→8）。写成 `start < h < end` 就会漏掉整段夜间。
    func testQuietHoursAcrossMidnight() {
        let quiet = QuietHours(startHour: 22, endHour: 8)
        XCTAssertTrue(quiet.contains(hour: 22), "22 点（起点，含）")
        XCTAssertTrue(quiet.contains(hour: 23))
        XCTAssertTrue(quiet.contains(hour: 0), "午夜属于静默")
        XCTAssertTrue(quiet.contains(hour: 6))
        XCTAssertTrue(quiet.contains(hour: 7))
        XCTAssertFalse(quiet.contains(hour: 8), "8 点是终点（不含）")
        XCTAssertFalse(quiet.contains(hour: 12))
        XCTAssertFalse(quiet.contains(hour: 21))
    }

    /// 同一天内的静默区间（例如午休 12→14）。
    func testQuietHoursWithinSameDay() {
        let quiet = QuietHours(startHour: 12, endHour: 14)
        XCTAssertTrue(quiet.contains(hour: 12))
        XCTAssertTrue(quiet.contains(hour: 13))
        XCTAssertFalse(quiet.contains(hour: 14))
        XCTAssertFalse(quiet.contains(hour: 11))
        XCTAssertFalse(quiet.contains(hour: 23), "非跨午夜区间不该把夜间也算进去")
    }

    // MARK: - 注意力预算

    func testDailyAttentionBudgetIsEnforced() {
        var budget = AttentionBudget(dailyLimit: 3, highPriorityLimit: 2)
        XCTAssertEqual(budget.remaining, 3)
        XCTAssertTrue(budget.consume(for: .p3))
        XCTAssertTrue(budget.consume(for: .p3))
        XCTAssertTrue(budget.consume(for: .p3))
        XCTAssertEqual(budget.remaining, 0)
        XCTAssertFalse(budget.consume(for: .p2), "预算耗尽后普通候选应被拒（转为应用内）")
    }

    /// 高优先级不受预算限制：真正的风险不能因为"今天说满了"而沉默。
    func testHighPriorityBypassesAttentionBudget() {
        var budget = AttentionBudget(dailyLimit: 1, highPriorityLimit: 2)
        _ = budget.consume(for: .p3)
        XCTAssertFalse(budget.consume(for: .p3), "普通候选已用尽")
        XCTAssertTrue(budget.consume(for: .p0))
        XCTAssertTrue(budget.consume(for: .p1))
    }

    // MARK: - 推送闸门（四问：风险 + 可行动 + 置信 + 无重复）

    private func candidate(
        priority: PriorityLevel = .p0,
        materiality: Double = 0.9,
        requiresAction: Bool = true,
        evidenceCount: Int = 3,
        episodeKey: String = "cashflow"
    ) -> IntelligenceCandidate {
        IntelligenceCandidate(
            source: "test", title: "现金要击穿底线", detail: "3 天后余额低于底线",
            priority: priority, materiality: materiality, interventionValue: 0.8,
            requiresAction: requiresAction, evidenceCount: evidenceCount, episodeKey: episodeKey
        )
    }

    private func push(
        _ candidate: IntelligenceCandidate,
        history: [(episodeKey: String, at: Date)] = [],
        hour: Int = 12,
        policy: NotificationPolicy = NotificationPolicy()
    ) -> NotificationDecision {
        let now = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: reference)!
        return NotificationGate.canPush(candidate, policy: policy, history: history, now: now, calendar: calendar)
    }

    /// 满足四问才推。
    func testPushRequiresAllFourConditions() {
        XCTAssertTrue(push(candidate()).allowed, "该推的没推：\(push(candidate()).reason)")
        XCTAssertFalse(push(candidate(priority: .p2)).allowed, "非 P0 不该推送（应用内即可）")
        XCTAssertFalse(push(candidate(requiresAction: false)).allowed, "不需要用户动手的不该打扰")
        XCTAssertFalse(push(candidate(materiality: 0.3)).allowed, "重要度不足不该打扰")
        XCTAssertFalse(push(candidate(evidenceCount: 1)).allowed, "证据不足不该打扰")
    }

    /// 免打扰时段：普通风险不推，但 P0 也要守静默（半夜叫醒人是不可接受的）。
    func testQuietHoursBlockEvenCriticalAtNight() {
        let decision = push(candidate(), hour: 23)
        XCTAssertFalse(decision.allowed, "23 点不该推送")
        XCTAssertTrue(decision.reason.contains("免打扰"), "要说清原因：\(decision.reason)")
    }

    /// 同一话题在冷却期内只提醒一次（否则用户会被同一件事反复打扰）。
    func testSameTopicIsNotRepeatedWithinCooldown() {
        let now = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: reference)!
        let justNow = now.addingTimeInterval(-3_600)     // 1 小时前提醒过
        let decision = push(candidate(), history: [("cashflow", justNow)])
        XCTAssertFalse(decision.allowed, "1 小时前刚提醒过同一话题，不该再推")
        XCTAssertTrue(decision.reason.contains("重复") || decision.reason.contains("已提醒"), decision.reason)
    }

    /// 冷却期过了就可以再提醒（否则"提醒一次"会变成"永远不再提醒"）。
    func testSameTopicCanRepeatAfterCooldown() {
        let now = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: reference)!
        let longAgo = now.addingTimeInterval(-48 * 3_600)   // 两天前
        let decision = push(candidate(), history: [("cashflow", longAgo)], policy: NotificationPolicy(cooldownHours: 24))
        XCTAssertTrue(decision.allowed, "冷却期已过应能再提醒：\(decision.reason)")
    }

    /// 每日上限：当天推满就不推了。
    func testDailyNotificationCap() {
        let now = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: reference)!
        let history = (0..<3).map { (episodeKey: "other-\($0)", at: now.addingTimeInterval(-Double($0) * 7_200)) }
        let decision = push(candidate(episodeKey: "newTopic"), history: history)
        XCTAssertFalse(decision.allowed, "当天已达上限（3 条）不该再推")
        XCTAssertTrue(decision.reason.contains("上限"), decision.reason)
    }

    /// 新的一天额度重置（否则"今天不打扰"会变成"永远不打扰"）。
    func testDailyCapResetsNextDay() {
        let yesterday = calendar.date(byAdding: .day, value: -1, to: reference)!
        let history = (0..<3).map { (episodeKey: "other-\($0)", at: yesterday) }
        XCTAssertTrue(push(candidate(), history: history).allowed, "昨天的推送不该占今天的额度")
    }
}
