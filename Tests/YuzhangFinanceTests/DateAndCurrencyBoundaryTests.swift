import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance
@testable import YuzhangData

/// 第二季扫荡 S6–S10：**日期区间 / 间隔取整 / 序列化兼容 / 币种精度 / 金额渲染**。
///
/// 这一层的错误不会崩，只会让"同一个数字在两张卡上不一样"——
/// 项目最痛的一类（口径漂移），所以逐条钉死。
final class DateAndCurrencyBoundaryTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0, _ s: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: s))!
    }

    // MARK: - S6：本月/今年至今区间的边界（右端点必须包含"此刻"）

    /// 参考时间恰好在月首 00:00：区间必须是 [此刻, 此刻+1s)（刚记的账不能被排除）。
    func testMonthIntervalAtExactMonthStart() throws {
        let reference = date(2026, 10, 1, 0, 0, 0)
        let interval = currentMonthToDateInterval(reference: reference, calendar: calendar)
        XCTAssertEqual(interval.start, reference)
        XCTAssertEqual(interval.end, reference.addingTimeInterval(1))
        XCTAssertEqual(interval.duration, 1, accuracy: 0.001)
    }

    /// 闰年 2 月 29 日：月首是 2 月 1 日（不能因闰日算错月份边界）。
    func testMonthIntervalOnLeapDay() {
        let reference = date(2028, 2, 29, 12, 0, 0)
        let interval = currentMonthToDateInterval(reference: reference, calendar: calendar)
        XCTAssertEqual(calendar.component(.month, from: interval.start), 2)
        XCTAssertEqual(calendar.component(.day, from: interval.start), 1)
        XCTAssertTrue(interval.contains(reference), "此刻必须在区间内")
    }

    /// 年末 12 月 31 日 / 年初 1 月 1 日：年区间与月区间各归各位。
    func testYearAndMonthIntervalsAtYearBoundary() {
        let yearEnd = date(2026, 12, 31, 23, 59, 59)
        let monthEnd = currentMonthToDateInterval(reference: yearEnd, calendar: calendar)
        XCTAssertEqual(calendar.component(.month, from: monthEnd.start), 12)
        XCTAssertEqual(calendar.component(.day, from: monthEnd.start), 1)
        XCTAssertTrue(monthEnd.contains(yearEnd))

        let yearStart = date(2027, 1, 1, 0, 0, 0)
        let newYear = currentYearToDateInterval(reference: yearStart, calendar: calendar)
        XCTAssertEqual(newYear.start, yearStart)
        XCTAssertEqual(newYear.end, yearStart.addingTimeInterval(1))
        XCTAssertEqual(calendar.component(.year, from: newYear.start), 2027)
    }

    // MARK: - S7：「还有几天」必须是 floor（向下取整），不是向零截断

    func testDayGapFloorsInsteadOfTruncatingTowardZero() {
        let reference = date(2026, 10, 20, 12, 0, 0)
        // 已过期半天 → 必须是 -1（向零截断会给 0，界面就会写"今天扣费"）
        XCTAssertEqual(dayGap(from: reference, to: reference.addingTimeInterval(-0.5 * 86_400)), -1)
        // 还有 0.9 天 → 0（今天，保守）
        XCTAssertEqual(dayGap(from: reference, to: reference.addingTimeInterval(0.9 * 86_400)), 0)
        // 边界：正好 24 小时 → 1
        XCTAssertEqual(dayGap(from: reference, to: reference.addingTimeInterval(86_400)), 1)
        XCTAssertEqual(dayGap(from: reference, to: reference), 0)
    }

    // MARK: - S8：两套 ISO8601 解析器的契约

    /// CSV 导出不带毫秒、内部存储带毫秒：解析器必须兼容两种情况（否则自己的导出导不回来）。
    func testExporterDateParserAcceptsBothPrecisions() throws {
        let now = date(2026, 10, 20, 12, 30, 45)
        let withMillis = ISO8601Format.string(from: now)   // 导出格式（无毫秒）
        let parsed = try XCTUnwrap(ISO8601Format.date(from: withMillis))
        XCTAssertEqual(parsed.timeIntervalSince1970, now.timeIntervalSince1970, accuracy: 1.0)

        let fractional = "2026-10-20T04:30:45.123Z"       // 内部存储格式（带毫秒）
        let parsedFractional = try XCTUnwrap(ISO8601Format.date(from: fractional))
        XCTAssertEqual(parsedFractional.timeIntervalSince1970,
                       now.timeIntervalSince1970 + 0.123, accuracy: 0.002)

        XCTAssertNil(ISO8601Format.date(from: "garbage"))
        XCTAssertNil(ISO8601Format.date(from: ""))
    }

    /// 内部存储的解析器**要求毫秒**（历史教训：不带毫秒会被坏行隔离正确拦下，
    /// 但那条契约要显式钉住，避免有人"顺手放宽"后坏行混进账本）。
    func testStorageDateParserRequiresFractionalSeconds() {
        XCTAssertNotNil(ISO8601.date(from: "2026-10-20T04:30:45.123Z"))
        XCTAssertNil(ISO8601.date(from: "2026-10-20T04:30:45Z"),
                     "存储层解析器只认带毫秒的格式（写入路径自己产生的格式）")
    }

    // MARK: - S9：币种精度与形状

    func testMinorUnitScales() {
        XCTAssertEqual(CurrencyCode.jpy.minorUnitScale, 0)
        XCTAssertEqual(CurrencyCode.cny.minorUnitScale, 2)
        XCTAssertEqual(CurrencyCode.usd.minorUnitScale, 2)
        XCTAssertEqual(CurrencyCode(unchecked: "KRW").minorUnitScale, 0)
        XCTAssertEqual(CurrencyCode(unchecked: "KWD").minorUnitScale, 3)
        XCTAssertEqual(CurrencyCode(unchecked: "XYZ").minorUnitScale, 2, "未知币种按 2 位（ISO 多数）")
    }

    func testCurrencyCodeShapeValidation() {
        XCTAssertEqual(CurrencyCode(rawValue: "cny")?.rawValue, "CNY", "小写归一成大写")
        XCTAssertNil(CurrencyCode(rawValue: "CN"))
        XCTAssertNil(CurrencyCode(rawValue: "CNYY"))
        XCTAssertNil(CurrencyCode(rawValue: "C1Y"))
        XCTAssertNil(CurrencyCode(rawValue: "人民币"))
        XCTAssertNotNil(CurrencyCode(rawValue: "ZZZ"), "三位字母形状合法即接受（不做白名单）")
    }

    // MARK: - S10：金额渲染按币种精度（禁假精确）

    func testMoneyTextRespectsMinorUnitScale() {
        // JPY 没有小数位：12000 minor 就是 ¥12,000（不能显示成 ¥120.00）
        let jpy = MoneyText.format(minor: 12_000, currencyCode: "JPY", minorUnitScale: 0)
        XCTAssertTrue(jpy.contains("12,000") || jpy.contains("12000"), jpy)
        XCTAssertFalse(jpy.contains("120.00"), "日元不能被除以 100：\(jpy)")

        // CNY 两位小数：12000 minor = ¥120.00
        let cny = MoneyText.format(minor: 12_000, currencyCode: "CNY", minorUnitScale: 2)
        XCTAssertTrue(cny.contains("120"), cny)

        // KWD 三位小数：1500 minor = 1.500
        let kwd = MoneyText.format(minor: 1_500, currencyCode: "KWD", minorUnitScale: 3)
        XCTAssertTrue(kwd.contains("1.500"), kwd)

        // 负号在符号之前
        let negative = MoneyText.format(minor: -1_500, currencyCode: "CNY", minorUnitScale: 2)
        XCTAssertFalse(negative.contains("¥-"), "负号不该出现在 ¥ 之后：\(negative)")
    }
}
