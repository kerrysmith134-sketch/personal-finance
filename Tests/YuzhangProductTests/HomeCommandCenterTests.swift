import XCTest
@testable import YuzhangProduct

/// UX 重构（docs/47 §2）：「首页 = Agent Command Center」。
///
/// 首页不再是财务仪表盘：先回答「语账今天做了什么、需要我决定什么」，再给静态财务指标。
/// 这些断言锁住三件事：
///   1. **区块顺序**与设计文档一致（今日简报 → 已验证成果 → 待决策 → 关注事项 → 可放心使用 → 最近记录）；
///   2. 没有内容的区块**不占位**（安静状态由简报自己说清楚，不用空卡片填满）；
///   3. 代理状态诚实（不可用 > 数据不全 > 有待办 > 已更新），不造假「正在思考」。
final class HomeCommandCenterTests: XCTestCase {
    private func input(
        bootstrapFailure: Bool = false,
        review: Bool = false,
        decision: Bool = false,
        verified: Bool = false,
        today: Bool = false,
        watch: Bool = false,
        safeToSpend: Bool = false,
        recent: Bool = false,
        incomplete: Bool = false
    ) -> HomeCommandCenterInput {
        HomeCommandCenterInput(
            hasBootstrapFailure: bootstrapFailure, hasReview: review, hasPendingDecision: decision,
            hasVerifiedOutcome: verified, hasTodayItems: today, hasWatchItems: watch,
            hasSafeToSpend: safeToSpend, hasRecentActivity: recent, isLedgerIncomplete: incomplete
        )
    }

    // 第 218 轮：有内容的首页按设计文档的顺序排——代理工作在前，静态指标在后。
    func testSectionsFollowCommandCenterOrder() {
        let sections = HomeCommandCenter.sections(for: input(
            review: true, decision: true, verified: true, today: true, watch: true, safeToSpend: true, recent: true
        ))
        XCTAssertEqual(sections, [.todayBrief, .verifiedOutcome, .decisionInbox, .watchlist, .safeToSpend, .recentActivity])
    }

    // 第 219 轮：没有内容的区块不占位；今日简报永远在（安静状态由它说清楚）。
    func testEmptySectionsAreOmittedButBriefAlwaysStays() {
        let quiet = HomeCommandCenter.sections(for: input(safeToSpend: true))
        XCTAssertEqual(quiet, [.todayBrief, .safeToSpend], "无成果/无决策/无关注/无最近记录 → 只剩简报与可放心使用")
        XCTAssertEqual(HomeCommandCenter.sections(for: input()), [.todayBrief], "什么都没有时只剩简报（不堆空卡片）")
    }

    // 第 220 轮：待核对也算待决策收件箱（它需要用户动手结案）。
    func testReviewCountsAsDecisionInbox() {
        let sections = HomeCommandCenter.sections(for: input(review: true))
        XCTAssertTrue(sections.contains(.decisionInbox))
        XCTAssertEqual(sections.firstIndex(of: .decisionInbox), 1, "简报 → 待决策（无已验证成果时紧接简报）")
    }

    // 第 221 轮：代理状态优先级——不可用 > 数据不全 > 有待办 > 已更新。
    func testAgentStatusPriorityIsHonest() {
        XCTAssertEqual(HomeCommandCenter.agentStatus(for: input(bootstrapFailure: true, decision: true, incomplete: true)), .unavailable)
        XCTAssertEqual(HomeCommandCenter.agentStatus(for: input(decision: true, incomplete: true)), .degraded)
        XCTAssertEqual(HomeCommandCenter.agentStatus(for: input(decision: true)), .active)
        XCTAssertEqual(HomeCommandCenter.agentStatus(for: input(today: true)), .active)
        XCTAssertEqual(HomeCommandCenter.agentStatus(for: input(review: true)), .active)
        XCTAssertEqual(HomeCommandCenter.agentStatus(for: input(verified: true)), .idle, "只有已完成成果、没有待办 = 已更新")
        XCTAssertEqual(HomeCommandCenter.agentStatus(for: input()), .idle)
    }

    // 第 222 轮：状态文案与语义等级可被 UI 直接使用（中文、不造假）。
    func testAgentStatusCopyAndLevel() {
        XCTAssertEqual(HomeAgentStatus.idle.title, "已更新")
        XCTAssertEqual(HomeAgentStatus.active.title, "有待办")
        XCTAssertEqual(HomeAgentStatus.degraded.title, "数据不全")
        XCTAssertEqual(HomeAgentStatus.unavailable.title, "暂不可用")
        XCTAssertEqual(HomeAgentStatus.idle.level, .healthy)
        XCTAssertEqual(HomeAgentStatus.active.level, .attention)
        XCTAssertEqual(HomeAgentStatus.degraded.level, .attention)
        XCTAssertEqual(HomeAgentStatus.unavailable.level, .risk)
        for status in HomeAgentStatus.allCases {
            XCTAssertFalse(status.detail.isEmpty, "\(status.rawValue) 需要一句人话说明")
        }
    }

    // 第 223 轮：安静状态诚实——有可比基线说"没有需要你处理的事"，否则说"还在积累"。
    func testQuietCopyIsHonest() {
        let settled = HomeCommandCenter.quietCopy(hasComparableBaseline: true)
        XCTAssertTrue(settled.contains("没有需要你处理"), settled)
        let building = HomeCommandCenter.quietCopy(hasComparableBaseline: false)
        XCTAssertTrue(building.contains("积累"), building)
        XCTAssertNotEqual(settled, building)
    }

    // 第 224 轮：决策收件箱注意力预算——主 1 + 次 2，多出来的折叠成"还有 N 条"。
    func testInboxBudgetCapsPrimaryAndSecondary() {
        let budget = HomeCommandCenter.inboxBudget(primaryCount: 3, secondaryCount: 5)
        XCTAssertEqual(budget.primary, 1)
        XCTAssertEqual(budget.secondary, 2)
        XCTAssertEqual(budget.hidden, 5, "3-1 + 5-2 = 5 条折叠")
        let under = HomeCommandCenter.inboxBudget(primaryCount: 1, secondaryCount: 1)
        XCTAssertEqual(under.hidden, 0)
    }
}
