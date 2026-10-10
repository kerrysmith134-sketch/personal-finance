import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 第 8 轮 TDD：**同一个数字在不同页面必须一致**——尤其"恰好发生在这一刻"的账。
///
/// 发现：五处各写了一遍"本月区间"，右端点还分成两派：
/// Ask / 可放心使用用 `now - monthStart + 1`（含此刻），首页 HomeState 用 `now - monthStart`（不含）。
/// 于是刚刚记的那一笔在首页不计、在 Ask 里计，两个页面同一分钟说出两个数。
/// 本项目已经栽过两次"同一件事两处各算一遍"，所以这一轮把它收敛成一处并钉住。
final class MonthWindowConsistencyTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
    }

    private func expense(at date: Date, minor: Int64 = 3_500) -> Transaction {
        Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: minor, currency: cny),
            occurredAt: date, source: .manual
        )
    }

    /// 区间本身：起点是本月 1 号 0 点，且**右端点包含"此刻"**。
    func testIntervalIncludesTheCurrentInstant() {
        let interval = currentMonthToDateInterval(reference: reference, calendar: calendar)
        let monthStart = calendar.date(from: DateComponents(year: 2026, month: 10, day: 1))!
        XCTAssertEqual(interval.start, monthStart)
        XCTAssertGreaterThan(interval.end, reference, "右端点要在 reference 之后（半开区间才含此刻）")
        XCTAssertTrue(containsHalfOpen(reference, interval), "此刻发生的交易必须落在区间内")
    }

    /// 恰好"此刻"记的账要计入本月支出（此前首页会漏掉它）。
    func testTransactionAtThisInstantCountsTowardThisMonth() {
        let now = expense(at: reference)
        let flow = CashflowEngine.cashflow(
            transactions: [now], period: currentMonthToDateInterval(reference: reference, calendar: calendar),
            currency: cny
        )
        XCTAssertEqual(flow.expenseMinor, 3_500)
    }

    /// 上个月最后一刻的账不算本月（边界另一侧）。
    func testTransactionFromLastMonthDoesNotCount() {
        let lastMoment = reference.addingTimeInterval(-20 * 86_400)   // 9/30
        let flow = CashflowEngine.cashflow(
            transactions: [expense(at: lastMoment)],
            period: currentMonthToDateInterval(reference: reference, calendar: calendar), currency: cny
        )
        XCTAssertEqual(flow.expenseMinor, 0)
    }

    /// Ask 与「可放心使用」用同一套区间：同一份账本，两个口径给出的本月支出必须相等。
    func testAskAndSafeToSpendAgreeOnThisMonthSpend() {
        let transactions = [
            expense(at: reference),                                   // 此刻
            expense(at: reference.addingTimeInterval(-3_600)),        // 1 小时前
            expense(at: reference.addingTimeInterval(-20 * 86_400)),  // 上月（不该算）
        ]
        let context = AskContext(
            transactions: transactions, categories: [], currency: cny,
            timeZone: calendar.timeZone, safeToSpendMinor: nil
        )
        let answer = AskEngine.answer("这个月花了多少", context: context, reference: reference, calendar: calendar)
        let askSpend = answer.keyMetrics.first { $0.label == "本月支出" }?.valueMinor

        // 与引擎直接按同一区间算出来的值比对（首页/Siri 也走这条区间）
        let flow = CashflowEngine.cashflow(
            transactions: transactions,
            period: currentMonthToDateInterval(reference: reference, calendar: calendar), currency: cny
        )
        XCTAssertEqual(askSpend, flow.expenseMinor, "Ask 与卡片口径必须一致")
        XCTAssertEqual(askSpend, 7_000, "此刻与前 1 小时的账都要算进来（上月的不算）")
    }

    // MARK: 源码级：区间只有一处实现

    /// 别再手写"本月区间"了——`now - monthStart` 这种写法少一秒钟就会让两个页面不一致。
    func testMonthIntervalIsNotHandRolledElsewhere() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let allowed = [
            "Sources/YuzhangFinance/Intelligence/FinancialEngines.swift",
            // 基线区间（"前 3 个月"）的右端点是**当前区间的起点**，不是"此刻"——
            // 这是合法的 from-A-to-B，不属于"漏掉此刻"那一类。
            "Sources/YuzhangFinance/Intelligence/AskEngine.swift",
        ]
        var offenders: [String] = []
        for dir in ["Sources/YuzhangFinance", "Sources/YuzhangProduct", "App"] {
            let base = root.appendingPathComponent(dir)
            let files = (FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL } ?? []).filter { $0.pathExtension == "swift" }
            for file in files {
                let relative = file.path.replacingOccurrences(of: root.path + "/", with: "")
                if allowed.contains(relative) { continue }
                for (index, line) in try String(contentsOf: file, encoding: .utf8)
                    .components(separatedBy: .newlines).enumerated() {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("//") { continue }
                    // 任何"从某时刻到现在"的手写区间都属于同一类错误（右端点漏掉此刻）。
                    // 判据：同一行里出现 DateInterval(start: 与 timeIntervalSince(。
                    // （`duration: 30 * 86_400` 这类固定长度不算。）
                    if trimmed.contains("DateInterval(start:") && trimmed.contains("timeIntervalSince(") {
                        offenders.append("\(relative):\(index + 1)  \(trimmed)")
                    }
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "本月区间请用 currentMonthToDateInterval（手写会漏掉「此刻」、导致页面间数字不一致）：\n"
                      + offenders.joined(separator: "\n"))
    }
}
