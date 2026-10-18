import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 英文记账黄金语料（i18n 起步，2026-10）。
///
/// 范围刻意收窄并如实标注：
///   ✓ 类型（expense/income）、金额（含 $ → USD）、相对时间（yesterday/tonight/…）、序数日（10th）；
///   ✗ 英文**分类**（"coffee" → 咖啡饮品）不在此列——分类关键词表是随语种走的领域数据，
///     要等语言分层（LLM 优先抽取 + 地区词表）落地，不能靠往中文词典里塞英文单词；
///   ✗ 币种小数位仍是 ×100（日元/韩元会错，审阅确认过的已知缺口，全球版前必须修）。
///     所以语料只用 CNY/USD。
final class EnglishParsingCorpusTests: XCTestCase {
    private let timeZone = TimeZone(identifier: "Asia/Shanghai")!
    /// 2026-10-08 12:00 +08:00（与 DateResolverTests 同一参考日）
    private var reference: Date {
        var comps = DateComponents()
        comps.year = 2026; comps.month = 10; comps.day = 8; comps.hour = 12
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: comps)!
    }

    private func parse(_ text: String) -> TransactionExtraction {
        ChineseRuleParser.parse(text).extraction
    }

    private func resolve(_ expression: String?) -> Date? {
        DateResolver.resolve(expression: expression, reference: reference, timeZone: timeZone)
    }

    /// 断言失败不该把整个测试进程炸掉（force unwrap 曾让同批其余用例全部失联）。
    private func day(of date: Date?) -> (Int, Int, Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let date else { return (-1, -1, -1) }
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return (c.year ?? -1, c.month ?? -1, c.day ?? -1)
    }

    func testBareAmountAfterNoun() {
        let extraction = parse("coffee 5")
        XCTAssertEqual(extraction.amount?.minorUnits, 500, "实际：\(String(describing: extraction.amount))")
    }

    func testDollarAmountIsUSD() {
        let extraction = parse("coffee $5")
        XCTAssertEqual(extraction.amount?.minorUnits, 500)
        XCTAssertEqual(extraction.amount?.currency?.rawValue, "USD", "实际：\(String(describing: extraction.amount))")
    }

    func testYesterdayLunch() {
        let extraction = parse("Yesterday lunch 45.5")
        XCTAssertEqual(extraction.amount?.minorUnits, 4_550)
        XCTAssertEqual(extraction.type, .expense)
        let (y, m, d) = day(of: resolve(extraction.dateExpression))
        XCTAssertEqual((y, m, d).1, 10)
        XCTAssertEqual(d, 7, "yesterday = 10-07；实际：\(String(describing: extraction.dateExpression))")
    }

    func testReceivedSalaryIsIncome() {
        let extraction = parse("received salary 12000")
        XCTAssertEqual(extraction.type, .income, "实际：\(String(describing: extraction.type))")
        XCTAssertEqual(extraction.amount?.minorUnits, 1_200_000)
    }

    func testPaidForTaxi() {
        let extraction = parse("paid 12.5 for taxi")
        XCTAssertEqual(extraction.type, .expense)
        XCTAssertEqual(extraction.amount?.minorUnits, 1_250)
    }

    func testLastNightMapsToPreviousEvening() {
        let extraction = parse("last night movie 60")
        let date = resolve(extraction.dateExpression)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        XCTAssertEqual(day(of: date).2, 7, "last night = 昨天")
        guard let date else { return XCTFail("resolve 不得返回 nil") }
        XCTAssertEqual(calendar.component(.hour, from: date), 20, "与中文「晚上」同一口径")
    }

    func testTodayStaysToday() {
        let extraction = parse("today metro 4")
        XCTAssertEqual(day(of: resolve(extraction.dateExpression)).2, 8)
        XCTAssertEqual(extraction.amount?.minorUnits, 400)
    }

    func testEnglishOrdinalDay() {
        let extraction = parse("rent on the 10th 3500")
        let (y, m, d) = day(of: resolve(extraction.dateExpression))
        XCTAssertEqual(y, 2026)
        XCTAssertEqual(m, 10)
        XCTAssertEqual(d, 10, "实际：\(String(describing: extraction.dateExpression))")
        XCTAssertEqual(extraction.amount?.minorUnits, 350_000)
    }

    func testThisMorningHour() {
        let extraction = parse("this morning coffee 15")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let morningDate = resolve(extraction.dateExpression) else { return XCTFail("resolve 不得返回 nil") }
        XCTAssertEqual(calendar.component(.hour, from: morningDate), 8)
    }

    func testRefundReadsAsIncome() {
        let extraction = parse("refunded $9")
        XCTAssertEqual(extraction.type, .income, "实际：\(String(describing: extraction.type))")
        XCTAssertEqual(extraction.amount?.minorUnits, 900)
        XCTAssertEqual(extraction.amount?.currency?.rawValue, "USD")
    }

    /// 中文路径不被英文改动误伤（同一套表在跑两套语料）。
    func testChinesePathUnaffected() {
        let extraction = parse("昨天午饭花了45.5")
        XCTAssertEqual(extraction.amount?.minorUnits, 4_550)
        XCTAssertEqual(extraction.type, .expense)
        XCTAssertEqual(day(of: resolve(extraction.dateExpression)).2, 7)
    }
}
