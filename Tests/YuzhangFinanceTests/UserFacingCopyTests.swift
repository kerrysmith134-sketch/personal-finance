import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

/// 第 4 轮 TDD：**面向用户的文案里不能漏出机器格式**。
///
/// 缺陷来源：Ask 的证据行写的是 `"区间：\(monthStart) 起"`，直接插值 `Date`，
/// 于是界面上出现「区间：2026-10-01 00:00:00 +0000 起」。
/// 这类问题靠人眼扫代码很难发现（要正好答到那一条），所以把它变成检查。
final class UserFacingCopyTests: XCTestCase {

    // MARK: 源码级：引擎文案不许直接插值日期

    /// 引擎文案里出现 `\(` 紧跟这些"日期类"标识符 = 机器格式即将漏到界面上。
    func testEngineCopyDoesNotInterpolateRawDates() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dir = root.appendingPathComponent("Sources/YuzhangFinance/Intelligence")
        let files = (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL } ?? []).filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty, "没扫到引擎文件，检查路径")

        // 允许的写法：DateText.xxx(...)、自己已格式化好的字符串
        let dateish = ["monthStart", "weekStart", "dayStart", "reference", "now", "startedAt",
                       "occurredAt", "date", "dueDate", "deadline", "nextExpectedAt", "payday"]
        var offenders: [String] = []
        for file in files {
            let relative = file.path.replacingOccurrences(of: root.path + "/", with: "")
            for (index, line) in try String(contentsOf: file, encoding: .utf8)
                .components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                guard line.contains("\"") else { continue }        // 只看带字符串字面量的行
                guard !line.contains("DateFormatter") else { continue }
                for name in dateish where line.contains("\\(\(name))") || line.contains("\\(\(name).") {
                    // DateText 已包装的不算
                    if line.contains("DateText") { continue }
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "文案里直接插值了日期（会漏出 2026-10-01 00:00:00 +0000 这种机器格式），请用 DateText：\n"
                      + offenders.joined(separator: "\n"))
    }

    // MARK: 行为级：回答里真的没有机器格式

    private func context(now: Date) -> AskContext {
        let cny = CurrencyCode.cny
        let dining = CategoryRecord(name: "餐饮")
        return AskContext(
            transactions: [
                Transaction(accountID: AccountID(), type: .income,
                            amount: Money(unchecked: 1_800_000, currency: cny),
                            occurredAt: now.addingTimeInterval(-86_400), source: .manual),
                Transaction(accountID: AccountID(), type: .expense,
                            amount: Money(unchecked: 4_900, currency: cny),
                            occurredAt: now.addingTimeInterval(-3600),
                            categoryID: dining.id, source: .manual),
            ],
            categories: [dining],
            currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            safeToSpendMinor: nil
        )
    }

    /// 问「收入多少」这条回答之前就带着机器格式的日期。
    func testIncomeAnswerHasNoMachineFormatDate() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!

        let answer = AskEngine.answer("这个月收入多少", context: context(now: now), reference: now, calendar: calendar)
        let all = [answer.headline] + answer.evidence + answer.calculations + answer.caveats
        for line in all {
            XCTAssertFalse(line.contains("+0000"), "漏出时区后缀：\(line)")
            XCTAssertFalse(line.contains("00:00:00"), "漏出时间戳：\(line)")
            XCTAssertFalse(line.range(of: #"\d{4}-\d{2}-\d{2}"#, options: .regularExpression) != nil,
                           "漏出 ISO 日期：\(line)")
        }
        XCTAssertTrue(answer.evidence.contains { $0.contains("10月1日") },
                      "区间应写成用户看得懂的日期：\(answer.evidence)")
    }

    /// 所有意图的回答都不能出现机器格式（一次覆盖全部意图）。
    func testNoIntentLeaksMachineFormatDate() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
        let ctx = context(now: now)

        let questions = ["这个月花了多少", "这个月收入多少", "结余多少", "这个月为什么花这么多",
                         "这个月还能花多少", "今天天气怎么样"]
        for question in questions {
            let answer = AskEngine.answer(question, context: ctx, reference: now, calendar: calendar)
            for line in [answer.headline] + answer.evidence + answer.calculations + answer.caveats {
                XCTAssertFalse(line.contains("+0000"), "\(question) 漏出时区后缀：\(line)")
                XCTAssertFalse(line.contains("00:00:00"), "\(question) 漏出时间戳：\(line)")
                XCTAssertFalse(line.contains("¥¥"), "\(question) 双货币符号：\(line)")
                XCTAssertFalse(line.contains("Optional("), "\(question) 漏出调试描述：\(line)")
            }
        }
    }

    /// DateText 本身的口径。
    func testDateTextFormatting() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let date = calendar.date(from: DateComponents(year: 2026, month: 10, day: 1))!
        XCTAssertEqual(DateText.monthDay(date, timeZone: calendar.timeZone), "10月1日")
        XCTAssertEqual(DateText.yearMonth(date, timeZone: calendar.timeZone), "2026年10月")
    }
}
