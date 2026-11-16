import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// S2：动作信封 → 注意力仲裁（唯一入口）。
///
/// 断言三件事：
/// 1. 信封能变成塔候选（P1、需动手、证据数来自信封、24h 过期）；
/// 2. 塔排序时动作候选**先于**普通洞察（需要决定的事优先）；
/// 3. 预算耗尽时普通洞察转 silent 留档，而动作候选（P1，高优先级）仍浮出来
///    ——"要你做决定"不该被"今日 2 条洞察"挤掉，反过来也不该挤掉安全类 P0。
final class ActionAttentionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }

    private func envelope(state: EnvelopeState = .proposed) throws -> ActionEnvelope {
        var envelope = try ActionEnvelope.propose(
            capability: .budgetAdjust,
            intent: "把餐饮预算调到 ¥1,500",
            evidence: [
                EvidenceRef(kind: .fact, id: "f1", label: "近 3 个月均超支"),
                EvidenceRef(kind: .fact, id: "f2", label: "预算缺口 ¥120"),
            ],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: 30_000, summary: "餐饮预算 +¥300"),
            previewText: "把「餐饮」月度预算调到 ¥1,500",
            autonomyLevel: "confirm",
            payloadJSON: "{}",
            idempotencyKey: "attention-budget",
            at: now
        )
        if state != .proposed {
            envelope = try ActionEnvelopeMachine.transition(envelope, to: .authorized, at: now)
        }
        return envelope
    }

    func testEnvelopeMapsToTowerCandidate() throws {
        let candidate = IntelligenceCandidate.fromActionEnvelope(try envelope(), now: now)
        XCTAssertEqual(candidate.priority, .p1, "需要人决定：P1")
        XCTAssertTrue(candidate.requiresAction)
        XCTAssertEqual(candidate.evidenceCount, 2, "证据数来自信封（INV-16）")
        XCTAssertTrue(candidate.isActionEnvelopeCandidate)
        XCTAssertEqual(candidate.episodeKey, "action:\(candidate.id.dropFirst("action:".count))")
        XCTAssertEqual(candidate.expiresAt, now.addingTimeInterval(86_400), "24 小时未处理自动过期")
    }

    func testActionCandidateRanksBeforeInsight() throws {
        let action = IntelligenceCandidate.fromActionEnvelope(try envelope(), now: now)
        let insight = IntelligenceCandidate(
            source: "nudge", title: "餐饮环比上涨", detail: "比上月高 20%",
            priority: .p3, materiality: 0.7, interventionValue: 0.5,
            requiresAction: false, evidenceCount: 2, episodeKey: "categorySpike:1"
        )
        let result = ControlTower.evaluate(
            trigger: .appLaunch, candidates: [insight, action],
            budget: AttentionBudget(dailyLimit: 2, highPriorityLimit: 2),
            notificationHistory: [], now: now, calendar: calendar
        )
        XCTAssertEqual(result.plans.first?.candidate.id, action.id, "P1 动作候选必须排在 P3 洞察之前")
    }

    func testBudgetExhaustionSilencesInsightsButNotDecision() throws {
        let action = IntelligenceCandidate.fromActionEnvelope(try envelope(), now: now)
        let insight = IntelligenceCandidate(
            source: "nudge", title: "周末花得偏多", detail: "比上月高 20%",
            priority: .p2, materiality: 0.6, interventionValue: 0.5,
            requiresAction: false, evidenceCount: 2, episodeKey: "weekendPattern"
        )
        let result = ControlTower.evaluate(
            trigger: .appLaunch, candidates: [insight, action],
            budget: AttentionBudget(dailyLimit: 0, highPriorityLimit: 0, consumed: 0),
            notificationHistory: [], now: now, calendar: calendar
        )
        let actionPlan = result.plans.first { $0.candidate.id == action.id }
        let insightPlan = result.plans.first { $0.candidate.id == insight.id }
        XCTAssertNotEqual(actionPlan?.channel, .silent, "要人做决定的事不能被今日洞察预算挤掉")
        XCTAssertEqual(insightPlan?.channel, .silent, "预算耗尽 → 普通洞察静默留档")
        XCTAssertTrue(insightPlan?.reason.contains("预算") ?? false, insightPlan?.reason ?? "")
    }

    /// 过期的动作候选会被塔直接剔除（信封 state 还停在 proposed 也不能再弹卡）。
    func testExpiredActionCandidateIsDropped() throws {
        let old = try ActionEnvelope.propose(
            capability: .budgetAdjust, intent: "x",
            evidence: [EvidenceRef(kind: .fact, id: "f", label: "l")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: 0, summary: ""),
            previewText: "y", autonomyLevel: "confirm", payloadJSON: "{}",
            idempotencyKey: "old-envelope", at: now.addingTimeInterval(-2 * 86_400)
        )
        let candidate = IntelligenceCandidate.fromActionEnvelope(old, now: now)
        let result = ControlTower.evaluate(
            trigger: .appLaunch, candidates: [candidate],
            budget: AttentionBudget(dailyLimit: 2, highPriorityLimit: 2),
            notificationHistory: [], now: now, calendar: calendar
        )
        XCTAssertTrue(result.plans.isEmpty, "过期候选不该再出现")
    }
}
