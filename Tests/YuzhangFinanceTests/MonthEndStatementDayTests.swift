import XCTest
import YuzhangDomain
import YuzhangFinance

/// 第 74-79 轮：月末账单日（29/30/31）的录入保真与日期夹取。
///
/// 缺陷（两条叠加）：
/// ① `LiabilityTerms` init 把 statementDay/dueDay **静默钳到 1…28**——
///    用户登记"31"（月末账单日，现实中常见），系统存成 28，条款被录入时篡改
///    （注释承诺"当月该日或最后一天"，行为自相矛盾）；
/// ② 若直接放开到 31，引擎用 `components.day = day` 构造日期会**滚位**
///    （2月31日 → 3月2/3日），账单周期错位一个月——归档器已用 min(28) hack 绕开，
///    主引擎（快照/还款日/提醒通知）没修。
///
/// 修法：init 放开到 1…31（保真），构造日期统一走"当月第 N 天、超长夹取到月末"。
final class MonthEndStatementDayTests: XCTestCase {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    private func terms(statementDay: Int, dueDay: Int) -> LiabilityTerms {
        LiabilityTerms(
            accountID: AccountID(), kind: .creditCard,
            creditLimitMinor: 1_000_000, aprBps: 1_800,
            statementDay: statementDay, dueDay: dueDay,
            createdAt: date(2026, 1, 1)
        )
    }

    // 第 74 轮：录入保真——31 不再被静默改成 28。
    func testStatementDay31SurvivesInit() {
        XCTAssertEqual(terms(statementDay: 31, dueDay: 31).statementDay, 31)
        XCTAssertEqual(terms(statementDay: 30, dueDay: 30).dueDay, 30)
        // 边界与越界值照旧钳制。
        XCTAssertEqual(terms(statementDay: 0, dueDay: 99).statementDay, 1)
        XCTAssertEqual(terms(statementDay: 0, dueDay: 99).dueDay, 31)
    }

    // 第 75 轮：31 日账单、now 在 2 月中 → 最近账单日 = 1月31日（不滚位）。
    func testDay31StatementPeriodWhenNowInFebruary() throws {
        let snapshot = LiabilityEngine.snapshot(
            terms: terms(statementDay: 31, dueDay: 31),
            balanceMinor: -200_000, now: date(2026, 2, 15), calendar: calendar
        )
        let period = try XCTUnwrap(snapshot.statementPeriod)
        XCTAssertEqual(calendar.dateComponents([.year, .month, .day], from: period.start),
                       DateComponents(year: 2026, month: 1, day: 31))
        XCTAssertEqual(calendar.dateComponents([.year, .month, .day], from: period.end),
                       DateComponents(year: 2026, month: 2, day: 28),
                       "结束 = 下个账单日（2月无31日 → 夹取到月末）")
    }

    // 第 76 轮：31 日账单、now 在 3 月上旬 → 最近账单日 = 2月28日（夹取，不是 3月3日）。
    func testDay31StatementPeriodClampsInMarch() throws {
        let snapshot = LiabilityEngine.snapshot(
            terms: terms(statementDay: 31, dueDay: 31),
            balanceMinor: -200_000, now: date(2026, 3, 10), calendar: calendar
        )
        let period = try XCTUnwrap(snapshot.statementPeriod)
        XCTAssertEqual(calendar.dateComponents([.year, .month, .day], from: period.start),
                       DateComponents(year: 2026, month: 2, day: 28))
    }

    // 第 77 轮：还款日 31（与账单日同号）→ 到期 = 2月28日（夹取），不是滚位到 3月。
    func testDueDay31ClampsToFebruaryEnd() throws {
        let snapshot = LiabilityEngine.snapshot(
            terms: terms(statementDay: 31, dueDay: 31),
            balanceMinor: -200_000, now: date(2026, 2, 15), calendar: calendar
        )
        let due = try XCTUnwrap(snapshot.paymentDueDate)
        XCTAssertEqual(calendar.dateComponents([.year, .month, .day], from: due),
                       DateComponents(year: 2026, month: 2, day: 28))
    }

    // 第 78 轮：还款日 30 < 账单日 31（次月还）→ 2月没有30日 → 夹取 2月28日。
    func testDueDay30InNextMonthClamps() throws {
        let snapshot = LiabilityEngine.snapshot(
            terms: terms(statementDay: 31, dueDay: 30),
            balanceMinor: -200_000, now: date(2026, 2, 15), calendar: calendar
        )
        let due = try XCTUnwrap(snapshot.paymentDueDate)
        XCTAssertEqual(calendar.dateComponents([.year, .month, .day], from: due),
                       DateComponents(year: 2026, month: 2, day: 28),
                       "次月（2月）无30日 → 夹取到月末，而不是滚到3月")
    }

    // 第 79 轮：闰年的 29 日 → 2月29日 真实存在，夹取不得提前到 28。
    func testDay29InLeapYearUsesFeb29() throws {
        let snapshot = LiabilityEngine.snapshot(
            terms: terms(statementDay: 29, dueDay: 29),
            balanceMinor: -200_000, now: date(2028, 3, 10), calendar: calendar
        )
        let period = try XCTUnwrap(snapshot.statementPeriod)
        XCTAssertEqual(calendar.dateComponents([.year, .month, .day], from: period.start),
                       DateComponents(year: 2028, month: 2, day: 29),
                       "闰年 2月29日 存在，夹取只能到 29 不能提前")
    }

    // 第 80 轮：归档器与引擎同一夹取口径（此前归档器 min(28) hack，29/30/31 的卡
    // 归档周期会与当期视图错位）。
    func testArchiverMatchesEngineClamping() throws {
        // 经 buildStatements 公开行为验证：statementDay=31 的卡，
        // 归档周期起点 = 2月28日（与引擎第 76 轮一致），而不是 min(28) 或滚位日。
        let terms = terms(statementDay: 31, dueDay: 31)
        let now = date(2026, 3, 10)
        let card = AccountID()
        let transactions = [
            Transaction(
                accountID: card, type: .expense,
                amount: Money(unchecked: 50_000, currency: .cny),
                occurredAt: date(2026, 2, 10), source: .manual
            ),
            Transaction(
                accountID: AccountID(), destinationAccountID: card, type: .transfer,
                amount: Money(unchecked: 20_000, currency: .cny),
                occurredAt: date(2026, 2, 20), source: .manual
            ),
        ]
        let statements = LiabilityStatementArchiver.buildStatements(
            terms: terms, transactions: transactions, now: now,
            calendar: calendar, count: 1
        )
        let first = try XCTUnwrap(statements.first)
        XCTAssertEqual(calendar.dateComponents([.year, .month, .day], from: first.periodStart),
                       DateComponents(year: 2026, month: 1, day: 31),
                       "已关账周期 = 1月31日 – 2月28日（夹取回步，不是 -1 month 的 1月28日）")
    }
}
