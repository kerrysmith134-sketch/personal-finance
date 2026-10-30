import XCTest
@testable import YuzhangDomain
@testable import YuzhangFinance

/// **主动提醒**（TDD）：在用户没问的时候，说一句真正有用且能核对的话。
///
/// 用户举的三个例子就是验收标准：
/// "这个月外卖比上月多了 40%" / "额度还剩 3 天但已用 92%" / "2 笔待报销超过 30 天"。
///
/// 自动化"主动"最容易犯两个错，这组测试重点盯它们：
/// **编造数值** 与 **变成骚扰**。
final class ProactiveNudgeEngineTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    /// 月末视角：2026-09-30（则本月=9月、上月同期=8月同期）
    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }
    private func expense(_ minor: Int64, _ when: Date, category: CategoryID,
                         type: TransactionType = .expense) -> Transaction {
        Transaction(
            id: TransactionID(), accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: when, categoryID: category, source: .manual
        )
    }
    private func category(_ name: String) -> CategoryRecord {
        CategoryRecord(id: CategoryID(), name: name, kind: .expense)
    }

    // MARK: ① 分类环比

    /// 外卖比上月同期多 100%（¥1000 → ¥2000）→ 必须提示，且**说清两个数**。
    func testCategorySpikeIsReportedWithBothNumbers() {
        let dining = category("外卖")
        let now = date(2026, 9, 30)
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(100_000, date(2026, 8, 10), category: dining.id),
                expense(200_000, date(2026, 9, 10), category: dining.id),
            ],
            categories: [dining], budgetStatuses: [], now: now, calendar: calendar, currency: .cny
        )
        let spike = nudges.first { $0.kind == ProactiveNudge.Kind.categorySpike }
        XCTAssertNotNil(spike, "应当提示分类环比异常")
        XCTAssertTrue(spike!.headline.contains("外卖"), spike!.headline)
        XCTAssertTrue(spike!.headline.contains("100"), "要说清高了多少：\(spike!.headline)")
        // 细节里两个数都要能核对
        XCTAssertTrue(spike!.detail.contains("2,000"), spike!.detail)
        XCTAssertTrue(spike!.detail.contains("1,000"), spike!.detail)
    }

    /// **双门槛**：涨幅很大但金额极小 → 不提示（否则小额分类天天报警）。
    func testTinyAmountsDoNotNudge() {
        let snack = category("零食")
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(100, date(2026, 8, 10), category: snack.id),   // ¥1
                expense(300, date(2026, 9, 10), category: snack.id),   // ¥3
            ],
            categories: [snack], budgetStatuses: [], now: date(2026, 9, 30),
            calendar: calendar, currency: .cny
        )
        XCTAssertTrue(nudges.isEmpty, "涨了 200% 但金额只有 2 元——这是噪音，不该打扰用户")
    }

    /// **必须同期比较**：月初就拿"本月 1 天"比"上月整月"会让每个分类都像暴涨。
    func testMonthToDateComparesSameLengthWindow() {
        let dining = category("外卖")
        // 上月整月 ¥3000；本月 5 天 ¥500（日均相同）→ 不该报异常
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(300_000, date(2026, 8, 5), category: dining.id),
                expense(50_000, date(2026, 9, 3), category: dining.id),
            ],
            categories: [dining], budgetStatuses: [], now: date(2026, 9, 5),
            calendar: calendar, currency: .cny
        )
        XCTAssertTrue(nudges.isEmpty,
                      "本月 5 天 ¥500 vs 上月同期 5 天约 ¥500，不该报异常（否则月初人人报警）")
    }

    /// 退款要抵扣（否则退货多的分类会被报"暴涨"）。
    func testRefundsOffsetTheComparison() {
        let shopping = category("购物")
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(100_000, date(2026, 8, 10), category: shopping.id),
                expense(200_000, date(2026, 9, 10), category: shopping.id),
                expense(150_000, date(2026, 9, 12), category: shopping.id, type: .refund),
            ],
            categories: [shopping], budgetStatuses: [], now: date(2026, 9, 30),
            calendar: calendar, currency: .cny
        )
        // 本月净额 200000-150000 = 50000，比上月 100000 是**下降**
        XCTAssertTrue(nudges.isEmpty, "退款后净额下降，不该报暴涨")
    }

    /// 同一条提醒在本月内**id 稳定**（用于"别再提示这一条"）。
    func testNudgeIDIsStableWithinTheMonth() {
        let dining = category("外卖")
        func run(at now: Date) -> [ProactiveNudge] {
            ProactiveNudgeEngine.nudges(
                transactions: [
                    expense(100_000, date(2026, 8, 10), category: dining.id),
                    expense(200_000, date(2026, 9, 10), category: dining.id),
                ],
                categories: [dining], budgetStatuses: [], now: now, calendar: calendar, currency: .cny
            )
        }
        let early = run(at: date(2026, 9, 20)).first { $0.kind == ProactiveNudge.Kind.categorySpike }
        let late = run(at: date(2026, 9, 28)).first { $0.kind == ProactiveNudge.Kind.categorySpike }
        XCTAssertEqual(early?.id, late?.id, "同一条提醒在同一个月的 id 必须稳定，否则无法去重")
    }

    // MARK: ② 额度撑不到月底

    func testBudgetShortfallIsReportedWithProjectionCaveat() {
        let status = CategoryBudgetStatus(
            categoryName: "餐饮", categoryID: CategoryID(),
            budgetMinor: 100_000, spentMinor: 92_000, pace: .over,
            projectedMonthEndMinor: 150_000,
            suggestedDailyRemainingMinor: 0, monthProgressPercent: 0.67
        )
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [], categories: [], budgetStatuses: [status],
            now: date(2026, 9, 20), calendar: calendar, currency: .cny
        )
        let nudge = nudges.first { $0.kind == ProactiveNudge.Kind.budgetRunningOut }
        XCTAssertNotNil(nudge)
        XCTAssertTrue(nudge!.detail.contains("92"), "要说清已用百分比：\(nudge!.detail)")
        XCTAssertTrue(nudge!.detail.contains("推算"),
                      "必须标注'按当前节奏'是推算，不是已发生：\(nudge!.detail)")
    }

    /// 缺口太小不提示（差 1% 就报警会让人麻木）。
    func testTinyBudgetShortfallDoesNotNudge() {
        let status = CategoryBudgetStatus(
            categoryName: "餐饮", categoryID: CategoryID(),
            budgetMinor: 100_000, spentMinor: 50_000, pace: .onTrack,
            projectedMonthEndMinor: 101_000,
            suggestedDailyRemainingMinor: 5_000, monthProgressPercent: 0.5
        )
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [], categories: [], budgetStatuses: [status],
            now: date(2026, 9, 20), calendar: calendar, currency: .cny
        )
        XCTAssertTrue(nudges.isEmpty)
    }

    // MARK: ③ 垫款该报了

    func testStaleReimbursementIsReported() {
        let monitor: CategoryID = CategoryID()
        var purchase = expense(149_800, calendar.date(byAdding: .day, value: -40, to: date(2026, 9, 30))!,
                              category: monitor)
        purchase = Transaction(
            id: purchase.id, accountID: purchase.accountID, type: purchase.type,
            amount: purchase.amount, occurredAt: purchase.occurredAt,
            categoryID: purchase.categoryID, source: .manual,
            reimbursement: .pending
        )
        let recent = expense(5_000, calendar.date(byAdding: .day, value: -3, to: date(2026, 9, 30))!,
                            category: monitor)
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [purchase, recent], categories: [], budgetStatuses: [],
            now: date(2026, 9, 30), calendar: calendar, currency: .cny
        )
        let nudge = nudges.first { $0.kind == ProactiveNudge.Kind.staleReimbursement }
        XCTAssertNotNil(nudge)
        XCTAssertTrue(nudge!.headline.contains("1 笔"), nudge!.headline)
        XCTAssertTrue(nudge!.detail.contains("1,498"), "要给出合计金额：\(nudge!.detail)")
        XCTAssertTrue(nudge!.actionHint.contains("报销到账"), "要告诉用户怎么做：\(nudge!.actionHint)")
    }

    // MARK: 总量与排序

    /// 最多给 3 条（注意力有限），且按严重度排序。
    func testNudgetCountIsCappedAndSorted() {
        let now = date(2026, 9, 30)
        var categories: [CategoryRecord] = []
        var transactions: [Transaction] = []
        for index in 0..<5 {
            let c = category("分类\(index)")
            categories.append(c)
            transactions.append(expense(100_000, date(2026, 8, 10), category: c.id))
            transactions.append(expense(100_000 + Int64(index + 1) * 100_000,
                                        date(2026, 9, 10), category: c.id))
        }
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: transactions, categories: categories, budgetStatuses: [],
            now: now, calendar: calendar, currency: .cny
        )
        XCTAssertLessThanOrEqual(nudges.count, 3)
        for (lhs, rhs) in zip(nudges, nudges.dropFirst()) {
            XCTAssertGreaterThanOrEqual(lhs.severity, rhs.severity, "必须按严重度降序")
        }
    }

    /// **没有数据时不提醒**（新用户不该一打开就被"提醒"）。
    func testEmptyLedgerProducesNoNudges() {
        XCTAssertTrue(ProactiveNudgeEngine.nudges(
            transactions: [], categories: [], budgetStatuses: [],
            now: date(2026, 9, 30), calendar: calendar, currency: .cny
        ).isEmpty)
    }

    /// 外币交易不参与（避免把外币当本币报警）。
    func testForeignCurrencyIsExcluded() {
        let dining = category("外卖")
        let usd = Transaction(
            id: TransactionID(), accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 900_000, currency: .usd),
            occurredAt: date(2026, 9, 10), categoryID: dining.id, source: .manual
        )
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(100_000, date(2026, 8, 10), category: dining.id), usd,
            ],
            categories: [dining], budgetStatuses: [], now: date(2026, 9, 30),
            calendar: calendar, currency: .cny
        )
        XCTAssertTrue(nudges.isEmpty)
    }
}

// MARK: - V6 证据链（点开提醒要能看到构成它的那几笔）

extension ProactiveNudgeEngineTests {
    /// 分类环比提醒必须带上**本月该分类的逐笔摘要**（日期 + 金额 + 备注），
    /// 否则用户看到"外卖高了 100%"却无法核对是哪几笔。
    func testCategorySpikeCarriesEvidenceOfSourceTransactions() {
        let dining = category("外卖")
        let now = date(2026, 9, 30)

        func notedExpense(_ minor: Int64, _ when: Date, note: String) -> Transaction {
            Transaction(
                id: TransactionID(), accountID: AccountID(), type: .expense,
                amount: Money(unchecked: minor, currency: .cny),
                occurredAt: when, categoryID: dining.id, note: note, source: .manual
            )
        }

        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(3_000, date(2026, 8, 10), category: dining.id),   // 上月：¥30
                notedExpense(6_800, date(2026, 9, 5), note: "烧烤"),       // 本月合计 ¥188（涨 527%）
                notedExpense(12_000, date(2026, 9, 12), note: "麻辣烫"),
            ],
            categories: [dining], budgetStatuses: [], now: now, calendar: calendar, currency: .cny
        )

        let spike = nudges.first { $0.kind == .categorySpike }
        XCTAssertNotNil(spike, "应该产生分类环比提醒")
        let evidence = spike?.evidence ?? []
        XCTAssertFalse(evidence.isEmpty, "分类环比提醒没有证据链——用户无法核对是哪几笔")

        // 证据必须指向**本月的那两笔**（不是上月那笔 8/10）
        XCTAssertTrue(evidence.contains { $0.contains("烧烤") }, "证据里没有「烧烤」：\(evidence)")
        XCTAssertTrue(evidence.contains { $0.contains("麻辣烫") }, "证据里没有「麻辣烫」：\(evidence)")
        XCTAssertFalse(evidence.contains { $0.contains("8/10") }, "证据混入了上月的交易：\(evidence)")
        // 金额要能对上（¥68.00 / ¥120.00）
        XCTAssertTrue(evidence.contains { $0.contains("68") }, "证据里没有 ¥68：\(evidence)")
    }

    /// 证据条数有上限：提醒不该把整个月的流水都塞进去
    func testEvidenceIsCapped() {
        let dining = category("外卖")
        let now = date(2026, 9, 30)
        // 上月一笔 + 本月 12 笔（远超 5 条上限）
        var txs = [expense(1_000, date(2026, 8, 10), category: dining.id)]   // 上月：¥10
        for day in 1...12 {
            txs.append(expense(3_000, date(2026, 9, day), category: dining.id))
        }
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: txs, categories: [dining], budgetStatuses: [],
            now: now, calendar: calendar, currency: .cny
        )
        let evidence = nudges.first { $0.kind == .categorySpike }?.evidence ?? []
        XCTAssertLessThanOrEqual(evidence.count, 5, "证据超过 5 条，会把提醒卡撑爆：\(evidence.count)")
        XCTAssertFalse(evidence.isEmpty)
    }
}
