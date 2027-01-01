import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 审计 §二.3 Personal Model：「部分置信度并不真正来自统计证据」。
///
/// 旧公式：`confidence = min(0.95, 0.5 + observedDays / 180)`——只看**观察了多久**，
/// 不看**看了多少样本**、样本有多稳。观察 300 天但只有 5 笔周末消费，置信度照样 0.95。
/// 本轮把置信度改成真实统计：
///   · 周末模式：窗口内周末日 vs 工作日**日总额**的 Welch t 检验（样本少/波动大 → 低）
///   · 发薪后模式：7 天支出占比 vs 均匀假设的单边检验
///   · 收入规律：按到账次数递增
/// 证据数与置信度都只用 **scopeDays 窗口内**的样本（此前证据数是全史、窗口写 90 天——口径不一）。
/// 另修两处：年付订阅按全价计入"月固定支出"（应归一化到月）；用户否决过的模式不再重新断言。
final class PersonalModelConfidenceTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!   // 周二
    }
    private var timeZone: TimeZone { TimeZone(identifier: "Asia/Shanghai")! }

    /// 一笔支出（daysAgo 可为小数；金额单位元）。
    private func expense(_ yuan: Int64, daysAgo: Double) -> Transaction {
        Transaction(accountID: AccountID(), type: .expense,
                    amount: Money(unchecked: yuan * 100, currency: cny),
                    occurredAt: reference.addingTimeInterval(-daysAgo * 86_400), source: .manual)
    }

    /// 确定性伪随机（SplitMix64 风格，按种子取模到区间内）：同输入同输出，跨进程稳定。
    private func deterministicJitter(_ seed: Int, in range: ClosedRange<Int64>) -> Int64 {
        var x = UInt64(bitPattern: Int64(seed)) &+ 0x9E37_79B9_7F4A_7C15
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        x ^= x >> 31
        let span = range.upperBound - range.lowerBound + 1
        return range.lowerBound + Int64(x % UInt64(span))
    }

    /// 造 N 周的样本：每个周末日花 weekend 元、每个工作日花 weekday 元（每天一笔，金额可加噪声）。
    /// `historyFrom`：从第几天开始补"更早的历史"（同样模式，每天一笔）——用来拉长 observedDays
    /// 而不增加 90 天窗口内的样本（所以要从 91 天起）。
    private func ledger(weeks: Int, weekday: Int64, weekend: Int64, noise: ClosedRange<Int64> = 0...0,
                        historyFrom: Int = 0, historyDays: Int = 0) -> [Transaction] {
        var txs: [Transaction] = []
        for day in 0..<(weeks * 7) {
            let date = calendar.date(byAdding: .day, value: -(day + 1), to: reference)!
            let wd = calendar.component(.weekday, from: date)
            let isWeekend = wd == 1 || wd == 7
            let base = isWeekend ? weekend : weekday
            // **确定性抖动**（不用 Int64.random）：测试必须每次都跑出同一组数——
            // 用系统随机数会让这条断言间歇性失败（审计「连续 20 次门禁无非确定性失败」）。
            let jitter = noise.lowerBound == noise.upperBound ? 0 : deterministicJitter(day, in: noise)
            txs.append(expense(base + jitter, daysAgo: Double(day) + 1))
        }
        if historyDays > historyFrom {   // 更早的历史：同样模式，用来拉长 observedDays
            for day in historyFrom..<historyDays {
                let date = calendar.date(byAdding: .day, value: -(day + 1), to: reference)!
                let wd2 = calendar.component(.weekday, from: date)
                let isWeekend = wd2 == 1 || wd2 == 7
                txs.append(expense(isWeekend ? weekend : weekday, daysAgo: Double(day) + 1))
            }
        }
        return txs
    }

    private func profile(intensity: Double?, postPayday: Double? = nil, top: [ProfileMerchant] = []) -> PersonalProfile {
        PersonalProfile(
            monthlyIncomeMinor: nil, monthlyFixedMinor: 0, monthlyAverageExpenseMinor: nil,
            savingsRatePercent: nil, dailyPaceMinor: 0, weekendIntensity: intensity,
            postPayday7dSharePercent: postPayday, topMerchants: top, sufficiency: "D4", insights: []
        )
    }

    private func build(_ txs: [Transaction], profile: PersonalProfile?, recurring: [RecurringSeries] = [],
                       memories: [MemoryItem] = [], income: IncomeModel? = nil) -> PersonalModel {
        PersonalModelEngine.build(
            transactions: txs, accounts: [], goals: [], recurring: recurring, incomeModel: income,
            forecast: nil, profile: profile, memories: memories, ledgerVersion: 7,
            reference: reference, currency: cny, timeZone: timeZone
        )
    }

    private func weekend(_ model: PersonalModel) -> BehavioralPattern? {
        model.patterns.first { $0.key == "pattern.spending.weekend" }
    }

    // MARK: 周末模式

    // 第 125 轮：窗口内样本太少 → **不输出**周末模式（观察再久也不行）。
    func testWeekendPatternRequiresEnoughSamplesInTheWindow() {
        let txs = ledger(weeks: 1, weekday: 100, weekend: 400)            // 窗口内只有 7 笔
        XCTAssertNil(weekend(build(txs, profile: profile(intensity: 2.0))), "7 笔样本不足以下结论")
        let longer = ledger(weeks: 1, weekday: 100, weekend: 400, historyFrom: 91, historyDays: 400)   // 历史拉长到 400 天
        XCTAssertNil(weekend(build(longer, profile: profile(intensity: 2.0))),
                     "旧公式：观察 400 天 → 置信度封顶；但窗口内有效样本没变")
    }

    // 第 126 轮：同样 8 周数据，置信度**不随历史长度**变化；样本翻倍 → 置信度上升。
    func testWeekendConfidenceTracksSamplesNotHistoryLength() {
        let eight = ledger(weeks: 8, weekday: 100, weekend: 300)
        let a = weekend(build(eight, profile: profile(intensity: 3.0)))!
        let b = weekend(build(ledger(weeks: 8, weekday: 100, weekend: 300, historyFrom: 91, historyDays: 365),
                              profile: profile(intensity: 3.0)))!
        XCTAssertEqual(a.confidence, b.confidence, accuracy: 1e-9, "历史更长不等于证据更多")
        let sixteen = weekend(build(ledger(weeks: 16, weekday: 100, weekend: 300),
                                    profile: profile(intensity: 3.0)))!
        XCTAssertGreaterThan(sixteen.confidence, a.confidence, "样本翻倍，置信度必须上升")
        XCTAssertEqual(sixteen.evidenceCount, 26, "窗口上限 90 天：16 周里只有前 90 天计入（26 个周末日）")
        XCTAssertEqual(a.evidenceCount, 16, "8 周全在窗口内：16 个周末日")
    }

    // 第 127 轮：同样的均值比例，日与日之间波动越大 → 置信度越低。
    func testWeekendConfidenceDropsWithNoise() {
        // 均值差同为 ¥20/天；"吵"的那组每天再加 0…900 的随机额——差值淹没在噪声里。
        let steady = weekend(build(ledger(weeks: 10, weekday: 100, weekend: 120),
                                   profile: profile(intensity: 3.0)))!
        let noisy = weekend(build(ledger(weeks: 10, weekday: 100, weekend: 120, noise: 0...900),
                                  profile: profile(intensity: 3.0)))!
        XCTAssertLessThan(noisy.confidence + 0.1, steady.confidence, "噪声组置信度要明显更低（\(noisy.confidence) vs \(steady.confidence)）")
    }

    // 第 128 轮：证据数只数窗口内的周末支出（此前数全史，与 scopeDays=90 不一致）。
    func testWeekendEvidenceCountIsWithinScopeWindow() {
        let txs = ledger(weeks: 8, weekday: 100, weekend: 300, historyFrom: 91, historyDays: 300)
        let pattern = weekend(build(txs, profile: profile(intensity: 3.0)))!
        XCTAssertEqual(pattern.scopeDays, 90)
        XCTAssertEqual(pattern.evidenceCount, 16, "8 周窗口内周末支出 16 笔；更早的不算")
    }

    // 第 129 轮：用户否决过的模式不得重新断言。
    func testRevokedPatternIsNotReasserted() {
        let txs = ledger(weeks: 8, weekday: 100, weekend: 300)
        let revoked = MemoryItem(
            id: MemoryID(), kind: .behavioralPattern, key: "pattern.spending.weekend",
            value: "周末日均消费是工作日的 3.0 倍", source: "observation",
            confidence: 0.8, evidenceCount: 16, scopeDays: 90, createdAt: reference,
            supersededBy: nil, isRevoked: true
        )
        XCTAssertNil(weekend(build(txs, profile: profile(intensity: 3.0), memories: [revoked])),
                     "用户收回了这条结论，模型不能再拿同一组证据把它学回来")
    }

    // MARK: 发薪后模式

    // 第 130 轮：发薪后占比 60%，但窗口内只有 4 笔支出 → 不足；样本充足时给中等置信度并随样本上升。
    func testPostPaydayConfidenceNeedsSamples() {
        let few = (0..<4).map { expense(50, daysAgo: Double($0) + 1) }
        let p1 = build(few, profile: profile(intensity: nil, postPayday: 60)).patterns
            .first { $0.key == "pattern.spending.postPayday" }
        XCTAssertNil(p1, "4 笔支出谈不上'发薪后花得多'")
        func many(_ n: Int) -> BehavioralPattern {
            let txs = (0..<n).map { expense(50, daysAgo: Double($0 % 80) + 1) }
            return build(txs, profile: profile(intensity: nil, postPayday: 60)).patterns
                .first { $0.key == "pattern.spending.postPayday" }!
        }
        XCTAssertLessThan(many(20).confidence, many(80).confidence)
        XCTAssertLessThanOrEqual(many(80).confidence, 0.9)
    }

    // MARK: 收入规律

    // 第 131 轮：收入规律的置信度按到账次数递增，不再是常数 0.9/0.65。
    func testIncomeConfidenceGrowsWithOccurrences() {
        func income(_ n: Int) -> IncomeModel {
            var txs: [Transaction] = []
            for i in 0..<n {
                txs.append(Transaction(accountID: AccountID(), type: .income,
                                       amount: Money(unchecked: 20_000_00, currency: cny),
                                       occurredAt: reference.addingTimeInterval(-Double(30 * (i + 1)) * 86_400),
                                       source: .manual))
            }
            return IncomeModelEngine.model(transactions: txs, currency: cny, reference: reference)!
        }
        func regular(_ n: Int) -> BehavioralPattern? {
            build([], profile: nil, income: income(n)).patterns.first { $0.key == "pattern.income.regular" }
        }
        let three = regular(3)!, twelve = regular(12)!
        XCTAssertLessThan(three.confidence, twelve.confidence)
        XCTAssertLessThan(three.confidence, 0.9, "见了 3 次不该拿 0.9")
        XCTAssertLessThanOrEqual(twelve.confidence, 0.95)
    }

    // MARK: 月归一化缺陷

    // 第 132 轮：年付 ¥1,200 的订阅 + 月付 ¥30 的账单 → 月固定支出 ¥130，不是 ¥1,230。
    func testRecurringCommitmentsAreNormalizedToMonthly() {
        let yearly = RecurringSeries(merchantID: MerchantID(), kind: .subscription, medianAmountMinor: 120_000,
                                     currency: cny, intervalDays: 365, occurrences: 2,
                                     lastOccurredAt: reference, nextExpectedAt: reference)
        let monthly = RecurringSeries(merchantID: MerchantID(), kind: .recurringBill, medianAmountMinor: 3_000,
                                      currency: cny, intervalDays: 30, occurrences: 6,
                                      lastOccurredAt: reference, nextExpectedAt: reference)
        let model = build([], profile: nil, recurring: [yearly, monthly])
        let expectedRecurring: Int64 = 120_000 * 30 / 365 + 3_000
        XCTAssertEqual(model.predictive.recurringCommitmentsMinor, expectedRecurring,
                       "年付要摊到月：\(model.predictive.recurringCommitmentsMinor)")
    }

    // 第 133 轮：模型版本号随之升级（置信度语义变了，旧快照不可比）。
    func testModelVersionBumped() {
        XCTAssertEqual(PersonalModelEngine.modelVersion, "personal-model-v2")
    }
}
