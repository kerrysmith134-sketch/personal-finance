import XCTest
import Foundation
@testable import YuzhangAI

/// 云端擦除（CloudScrubber）：承诺「云端调用脱敏」就必须有代码兑现，
/// 而且要在**唯一的出网点**上生效（见 SourceHygieneTests 的出网白名单）。
final class CloudScrubberTests: XCTestCase {
    func testScrubsPhoneCardAndIDNumbers() {
        let input = """
        给房东转了3500，电话 13812345678。
        卡号 6222020200112233445，证件号 11010119900307865X。
        订单号 12345678901234567890。
        """
        let output = try! XCTUnwrap(CloudScrubber.scrub(input))
        XCTAssertTrue(output.contains("3500"), "金额不能被误伤：\(output)")
        XCTAssertFalse(output.contains("13812345678"), "手机号必须被擦掉：\(output)")
        XCTAssertTrue(output.contains("〔手机号〕"), output)
        XCTAssertFalse(output.contains("6222020200112233445"), "卡号必须被擦掉：\(output)")
        XCTAssertTrue(output.contains("〔卡号〕"), output)
        XCTAssertFalse(output.contains("11010119900307865X"), "证件号必须被擦掉：\(output)")
        XCTAssertTrue(output.contains("〔证件号〕"), output)
        XCTAssertFalse(output.contains("12345678901234567890"), "20 位流水号同样按卡号处理：\(output)")
    }

    /// 金额、日期、小数额必须原样保留——擦除是给"内容"用的，不是给"数字"用的。
    func testAmountsAndDatesSurvive() {
        let input = "2026-10-11 19:46 午餐 45.80 应收 697.00 实收 609.00 找零 -609.00 订单尾号 0003"
        XCTAssertEqual(CloudScrubber.scrub(input), input)
    }

    /// 十七位证件号（纯数字结尾）也要被擦。
    func testSeventeenDigitIDIsScrubbed() {
        let output = try! XCTUnwrap(CloudScrubber.scrub("证件 110101199003078651"))
        XCTAssertFalse(output.contains("110101199003078651"))
        XCTAssertTrue(output.contains("〔证件号〕") || output.contains("〔卡号〕"), output)
    }
}
