import XCTest
@testable import YuzhangDomain
@testable import YuzhangFinance

/// **习惯级洞察**（U1，主动式财务秘书的"眼"）：
/// 发薪节奏 / 周末强度 / 异常日——这些信号画像页早已算出（ProfileAndTimeline /
/// LedgerAnalytics），但从没变成"主动提醒"。`habitNudges` 把它们升级成
/// 可核对、可去重、可闭嘴的 nudge（与环比异常同一套纪律）。
///
/// 纪律与 ProactiveNudgeEngine 三约束一致：数字全部可核对、双门槛防噪音、
/// 稳定 id 防重复打扰；另加**冷启动守卫**（观察不足 14 天不出习惯判断）。
final class HabitNudgeTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private func date(_ y: Int, _ m: Int, _ d: Int, _ hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: hour))!
    }
    private func tx(_ minor: Int64, _ when: Date, type: TransactionType = .expense,
                    note: String? = nil) -> Transaction {
        Transaction(
            id: TransactionID(), accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: when, note: note, source: .manual
        )
    }

    /// 铺垫一段 40 天的历史（每周工作日少量 + 周末大额），满足冷启动守卫。
    private func history(startDate: Date, weekdayMinor: Int64, weekendMinor: Int64) -> [Transaction] {
        var out: [Transaction] = []
        for dayOffset in 0..<40 {
            let day = calendar.date(byAdding: .day, value: -dayOffset, to: startDate)!
            let weekday = calendar.component(.weekday, from: day)
            out.append(tx(weekday == 1 || weekday == 7 ? weekendMinor : weekdayMinor, day))
        }
        return out
    }

    // MARK: ① 周末强度

    /// 周末日均是工作日 3 倍 → 提示，且数字可核对（说清"几倍"）。
    func testHeavyWeekendIsReported() {
        let now = date(2026, 9, 30)
        let nudges = ProactiveNudgeEngine.habitNudges(
            transactions: history(startDate: now, weekdayMinor: 3_000, weekendMinor: 12_000),
            now: now, calendar: calendar, currency: .cny
        )
        let weekend = nudges.first { $0.kind == ProactiveNudge.Kind.weekendPattern }
        XCTAssertNotNil(weekend, "周末强度 4 倍应当提示：\(nudges.map(\.kind))")
        XCTAssertTrue(weekend!.detail.contains("3"), "细节要说清倍数：\(weekend!.detail)")
        XCTAssertEqual(weekend!.id, "weekendPattern:2026-9", "月度稳定 id（同月不重复打扰）")
    }

    /// 轻度差异（1.2 倍）不算习惯——只有显著偏高才值得开口。
    func testMildWeekendDifferenceIsSilent() {
        let now = date(2026, 9, 30)
        let nudges = ProactiveNudgeEngine.habitNudges(
            transactions: history(startDate: now, weekdayMinor: 10_000, weekendMinor: 12_000),
            now: now, calendar: calendar, currency: .cny
        )
        XCTAssertFalse(nudges.contains { $0.kind == .weekendPattern },
                       "1.2 倍是正常生活，不是洞见")
    }

    // MARK: ② 异常日

    /// 单日支出远超中位数且就发生在近几天 → 提示，带**逐笔**证据。
    func testRecentAnomalousDayCarriesItemizedEvidence() {
        let now = date(2026, 9, 30)
        var txs = history(startDate: now, weekdayMinor: 3_000, weekendMinor: 4_500)
        // 昨天一笔大出：¥3,000（中位数 3,000 分的 10 倍）
        txs.append(tx(300_000, date(2026, 9, 29), note: "相机镜头"))
        txs.append(tx(30_000, date(2026, 9, 29), note: "晚饭"))
        let nudges = ProactiveNudgeEngine.habitNudges(
            transactions: txs, now: now, calendar: calendar, currency: .cny
        )
        let anomaly = nudges.first { $0.kind == ProactiveNudge.Kind.anomalousDay }
        XCTAssertNotNil(anomaly, "近期异常日应当提示")
        // 9/29 当天 = 大额两笔 + 例行那笔（history 覆盖到 9/29），证据应恰好是这三笔
        XCTAssertEqual(anomaly!.evidence.count, 3, "证据就是当天那几笔：\(anomaly!.evidence)")
        XCTAssertTrue(anomaly!.evidence.contains { $0.contains("相机镜头") },
                      "逐笔证据要带备忘：\(anomaly!.evidence)")
    }

    /// 异常日太旧（超过 7 天）不再提——提了用户也改不了什么。
    func testStaleAnomalyIsNotReported() {
        let now = date(2026, 9, 30)
        var txs = history(startDate: now, weekdayMinor: 3_000, weekendMinor: 4_500)
        txs.append(tx(300_000, date(2026, 9, 10), note: "二十天前的大额"))
        let nudges = ProactiveNudgeEngine.habitNudges(
            transactions: txs, now: now, calendar: calendar, currency: .cny
        )
        XCTAssertFalse(nudges.contains { $0.kind == .anomalousDay }, "旧异常不是'现在该知道的事'")
    }

    // MARK: ③ 发薪节奏

    /// 稳定月薪 + 发薪后 7 天花掉本周期一半以上 → 提示。
    func testPostPaydaySplurgeIsReported() {
        // 三笔工资：7/1、8/1、9/1（间隔 31 天，构成稳定节奏）；发薪后立刻大买
        let txs = [
            tx(1_000_000, date(2026, 7, 1), type: .income),
            tx(1_000_000, date(2026, 8, 1), type: .income),
            tx(1_000_000, date(2026, 9, 1), type: .income),
            tx(250_000, date(2026, 9, 2), note: "发薪日购物"),
            tx(250_000, date(2026, 9, 4), note: "继续买"),
        ]
        // 视角 = 9/15：头 7 天窗口已走完（daysSince=14 > 7），占比才有意义
        let nudges = ProactiveNudgeEngine.habitNudges(
            transactions: txs, now: date(2026, 9, 15), calendar: calendar, currency: .cny
        )
        let payday = nudges.first { $0.kind == ProactiveNudge.Kind.paydayPattern }
        XCTAssertNotNil(payday, "发薪后 7 天花掉周期 100% 应当提示：\(nudges.map(\.kind))")
        XCTAssertTrue(payday!.detail.contains("100"), "要说清占比：\(payday!.detail)")
        // id 内嵌发薪日：下个周期是新的提醒，本周期不重复
        XCTAssertTrue(payday!.id.hasPrefix("paydayPattern:"), payday!.id)
    }

    /// 收入无节奏（<3 笔或不规律）→ 不猜发薪日，绝不编造"发薪后"。
    func testNoIncomeRhythmMeansNoPaydayNudge() {
        let txs = [
            tx(250_000, date(2026, 9, 2), note: "大买"),
            tx(30_000, date(2026, 9, 3)),
        ]
        let nudges = ProactiveNudgeEngine.habitNudges(
            transactions: txs, now: date(2026, 9, 8), calendar: calendar, currency: .cny
        )
        XCTAssertFalse(nudges.contains { $0.kind == .paydayPattern },
                       "没有可核对的发薪节奏，就不能说'发薪后'")
    }

    // MARK: 冷启动守卫

    /// 观察不足 14 天：周末/异常日都闭嘴（样本太少，"习惯"是猜的）。
    func testColdStartStaysSilent() {
        let now = date(2026, 9, 30)
        var short: [Transaction] = []
        for dayOffset in 0..<10 {
            short.append(tx(20_000, calendar.date(byAdding: .day, value: -dayOffset, to: now)!))
        }
        short.append(tx(500_000, date(2026, 9, 29), note: "大额"))
        let nudges = ProactiveNudgeEngine.habitNudges(
            transactions: short, now: now, calendar: calendar, currency: .cny
        )
        XCTAssertTrue(nudges.isEmpty, "10 天数据不该下'习惯'结论：\(nudges.map(\.kind))")
    }

    /// 上限：习惯洞察一次最多 2 条，别把首页占满。
    func testHabitNudgesCappedAtTwo() {
        let now = date(2026, 9, 30)
        var txs = history(startDate: now, weekdayMinor: 3_000, weekendMinor: 12_000)
        // 两个近 7 天的异常日
        txs.append(tx(300_000, date(2026, 9, 29), note: "大买一"))
        txs.append(tx(300_000, date(2026, 9, 27), note: "大买二"))
        let nudges = ProactiveNudgeEngine.habitNudges(
            transactions: txs, now: now, calendar: calendar, currency: .cny
        )
        XCTAssertLessThanOrEqual(nudges.count, 2, "习惯洞察 ≤2 条：\(nudges.map(\.kind))")
    }
}

// MARK: - U2 收编：nudge → 控制塔候选

final class NudgeCandidateMappingTests: XCTestCase {
    private func nudge(_ severity: Int, kind: ProactiveNudge.Kind,
                       evidence: [String] = []) -> ProactiveNudge {
        ProactiveNudge(
            id: "kind-x:\(kind.rawValue)", kind: kind,
            headline: "标题", detail: "细节", actionHint: "做法",
            severity: severity, evidence: evidence
        )
    }

    /// 收编后身份不变：candidate id 与 episodeKey 都用 nudge 稳定 id——
    /// 「已表态不再提」靠它承载，刷新后重算仍是同一个 Episode。
    func testMappingPreservesStableIdentity() {
        let candidate = ProactiveNudgeEngine.candidates(from: [
            nudge(60, kind: .categorySpike, evidence: ["10/03 ¥68 烧烤"])
        ]).first!
        XCTAssertEqual(candidate.id, "kind-x:categorySpike")
        XCTAssertEqual(candidate.episodeKey, "kind-x:categorySpike")
        XCTAssertEqual(candidate.evidenceCount, 1, "证据数随 nudge 带过去")
        XCTAssertEqual(candidate.source, "nudge.categorySpike")
    }

    /// 优先级与可行动性按 kind 分派：真危险类高优且 requiresAction；
    /// 观察类（周末/已验证节省）不打扰但可见。
    func testPriorityAndActionability() {
        let candidates = ProactiveNudgeEngine.candidates(from: [
            nudge(75, kind: .budgetRunningOut),
            nudge(55, kind: .categorySpike),
            nudge(45, kind: .weekendPattern),
            nudge(70, kind: .verifiedSaving),
        ])
        let byKind = Dictionary(uniqueKeysWithValues: candidates.map {
            ($0.source, $0)
        })
        XCTAssertEqual(byKind["nudge.budgetRunningOut"]?.priority, .p1)
        XCTAssertEqual(byKind["nudge.budgetRunningOut"]?.requiresAction, true)
        XCTAssertEqual(byKind["nudge.categorySpike"]?.priority, .p2)
        XCTAssertEqual(byKind["nudge.weekendPattern"]?.priority, .p3)
        XCTAssertEqual(byKind["nudge.weekendPattern"]?.requiresAction, false,
                       "观察类不该占注意力预算的高优先名额")
        XCTAssertEqual(byKind["nudge.verifiedSaving"]?.requiresAction, false,
                       "已验证节省是好消息，不是要动手的任务")
    }

    /// severity 永远够不到 P0——P0 只留给现金击穿这类真危险（O2 红线）。
    func testNudgesNeverReachP0() {
        let candidates = ProactiveNudgeEngine.candidates(from: [nudge(100, kind: .staleReimbursement)])
        XCTAssertNotEqual(candidates.first?.priority, .p0)
    }
}
