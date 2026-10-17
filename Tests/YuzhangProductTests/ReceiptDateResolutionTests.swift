import XCTest
import YuzhangAI
import YuzhangDomain
@testable import YuzhangProduct

/// **票面日期**（TDD）：小票判读一直算它，却没人用。
final class ReceiptDateResolutionTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    /// 参考时刻：2026-10-14 15:00（上海）
    private var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 14, hour: 15))!
    }
    private func day(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d))!
    }

    /// 正常票面日期 → 采纳为该天**零点**（补记昨天/上个月的票）。
    func testValidTicketDateIsAdopted() {
        XCTAssertEqual(ReceiptDateResolution.resolve(dateISO: "2026-10-13", now: now, calendar: calendar),
                       day(2026, 10, 13))
        XCTAssertEqual(ReceiptDateResolution.resolve(dateISO: "2026-09-30", now: now, calendar: calendar),
                       day(2026, 9, 30))
    }

    /// 今天的票 → 采纳为今天（不该因为"下午扫码"被判成未来）。
    func testTodayIsAdopted() {
        XCTAssertEqual(ReceiptDateResolution.resolve(dateISO: "2026-10-14", now: now, calendar: calendar),
                       day(2026, 10, 14))
    }

    /// **未来日期不采纳**（小票不会开在未来；多半是模型读错字段）。
    func testFutureDateIsRejected() {
        XCTAssertNil(ReceiptDateResolution.resolve(dateISO: "2026-10-15", now: now, calendar: calendar))
        XCTAssertNil(ReceiptDateResolution.resolve(dateISO: "2027-01-01", now: now, calendar: calendar))
    }

    /// 过于久远不采纳（多半把编号/电话当成了日期）。
    func testTooOldIsRejected() {
        XCTAssertNil(ReceiptDateResolution.resolve(dateISO: "1999-12-31", now: now, calendar: calendar))
        XCTAssertNil(ReceiptDateResolution.resolve(dateISO: "1900-01-01", now: now, calendar: calendar))
    }

    /// 垃圾输入不采纳，也不崩。
    func testGarbageIsRejected() {
        for bad in ["", "abc", "2026/13/45", "票面日期未知", "null"] {
            XCTAssertNil(ReceiptDateResolution.resolve(dateISO: bad, now: now, calendar: calendar),
                         "「\(bad)」不该被采纳")
        }
        XCTAssertNil(ReceiptDateResolution.resolve(dateISO: nil, now: now, calendar: calendar))
    }

    /// 完整 ISO8601（带时间）也能采纳。
    func testFullISO8601IsAccepted() {
        XCTAssertEqual(
            ReceiptDateResolution.resolve(dateISO: "2026-10-13T18:30:00Z", now: now, calendar: calendar),
            day(2026, 10, 13)
        )
    }

    /// 采纳时要给一句说明（用户才知道"为什么记成这一天"）。
    func testNoteExplainsTheAdoptedDate() throws {
        let text = try XCTUnwrap(ReceiptDateResolution.note(dateISO: "2026-10-13", now: now, calendar: calendar))
        XCTAssertTrue(text.contains("10月13日"), text)
        XCTAssertTrue(text.contains("票面"), text)
        XCTAssertNil(ReceiptDateResolution.note(dateISO: "2027-01-01", now: now, calendar: calendar),
                     "没采纳就不该说'已按票面日期'")
    }
}

/// **LLM 行项作为兜底**（此前它被算出却无人消费）。
final class ReceiptLLMItemsFallbackTests: XCTestCase {
    private let retail = true
    /// 分类目录项（`CategoryOption` 只有名字/口径/使用次数，没有 id）。
    /// id 映射由 `categoryIDsByName` 单独给——这与生产调用一致。
    private func category(_ name: String) -> CategoryOption {
        CategoryOption(name: name, kind: "expense")
    }

    /// 名字 → id 的映射（生产里来自 `categories` 记录）。
    private func idMap(_ names: [String]) -> [String: CategoryID] {
        Dictionary(uniqueKeysWithValues: names.map { ($0, CategoryID()) })
    }

    /// 确定性解析读不出行项、但 LLM 读出了带金额的行项 → 应当能用它拆分。
    func testLLMItemsAreUsedWhenDeterministicFindsNothing() async {
        let categories = [category("日用"), category("餐饮")]
        let llmItems = [
            ReceiptLineItem(name: "炒锅", amountMinor: 8_000, sourceLine: "炒锅 80.00"),
            ReceiptLineItem(name: "薯片", amountMinor: 2_000, sourceLine: "薯片 20.00"),
        ]
        let outcome = await ReceiptSplitsBuilder.build(
            lines: ["XX超市", "合计 100.00"],   // 版式认不出行项
            totalMinor: 10_000,
            isRetail: retail,
            categories: categories,
            categoryIDsByName: idMap(categories.map(\.name)),
            fallbackCategoryName: "其他",
            gateway: nil,
            llmItems: llmItems
        )
        XCTAssertEqual(outcome.itemCount, 2, "LLM 行项应当被用作兜底")
        XCTAssertFalse(outcome.splits.isEmpty)
        XCTAssertEqual(outcome.splits.reduce(0) { $0 + $1.amountMinor }, 10_000,
                       "拆分合计必须等于总额")
    }

    /// 没有金额的 LLM 行项**不参与**（否则"合计等于总额"无法成立）。
    func testLLMItemsWithoutAmountAreIgnored() async {
        let categories = [category("日用")]
        let outcome = await ReceiptSplitsBuilder.build(
            lines: ["XX超市"], totalMinor: 10_000, isRetail: retail,
            categories: categories,
            categoryIDsByName: idMap(categories.map(\.name)),
            fallbackCategoryName: "其他", gateway: nil,
            llmItems: [ReceiptLineItem(name: "某物", amountMinor: nil, sourceLine: "某物 ?")]
        )
        XCTAssertEqual(outcome.itemCount, 0)
        XCTAssertTrue(outcome.splits.isEmpty)
    }

    /// 餐饮票仍**不拆**（这条既有规则不能被新参数绕过）。
    func testDiningReceiptIsStillNotSplit() async {
        let categories = [category("餐饮")]
        let outcome = await ReceiptSplitsBuilder.build(
            lines: ["某餐厅"], totalMinor: 10_000, isRetail: false,
            categories: categories,
            categoryIDsByName: idMap(categories.map(\.name)),
            fallbackCategoryName: "其他", gateway: nil,
            llmItems: [ReceiptLineItem(name: "宫保鸡丁", amountMinor: 10_000, sourceLine: "宫保鸡丁 100")]
        )
        XCTAssertTrue(outcome.splits.isEmpty, "餐饮票不该因为传了 LLM 行项就拆分")
    }
}
