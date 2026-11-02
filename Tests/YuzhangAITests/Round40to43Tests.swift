import XCTest
import YuzhangDomain
@testable import YuzhangAI

/// 第 40-43 轮：备忘录"顺手清理"里的两处实锤。
final class Round40to43Tests: XCTestCase {

    // 第 40 轮：加法溢出抛的是**溢出**，不是 negativeAmount（那是另一回事，
    // 混用会让调用方把"金额为负"的分支当成兜底，掩盖真正的数据异常）。
    func testAddOverflowThrowsOverflowNotNegativeAmount() {
        let max = Money(unchecked: Int64.max, currency: .cny)
        let one = Money(unchecked: 1, currency: .cny)
        XCTAssertThrowsError(try MoneyCalculator.add(max, one)) { error in
            XCTAssertEqual(error as? MoneyError, .amountOverflow, "实际：\(error)")
        }
    }

    // 第 41 轮：减法的"负结果"是**业务校验**（金额不许为负），不是溢出——
    // 两个非负 minorUnits 在 `lhs >= rhs` 守卫下做减法，数学上不可能下溢。
    // 这条把语义钉住：负结果 ≠ 数据异常，别在重构时把两种错误混起来。
    func testSubtractNegativeResultIsBusinessRuleNotOverflow() {
        let zero = Money(unchecked: 0, currency: .cny)
        let big = Money(unchecked: 1, currency: .cny)
        XCTAssertThrowsError(try MoneyCalculator.subtract(zero, big)) { error in
            XCTAssertEqual(error as? MoneyError, .negativeAmount, "实际：\(error)")
        }
        // 正常路径不受影响。
        let ten = Money(unchecked: 10, currency: .cny)
        let three = Money(unchecked: 3, currency: .cny)
        XCTAssertEqual(try MoneyCalculator.subtract(ten, three).minorUnits, 7)
    }

    // 第 42 轮：scrub 行为不变（重构前后必须逐字一致——这是隐私路径，不许动）。
    func testScrubBehaviorUnchanged() {
        XCTAssertEqual(
            CloudScrubber.scrub("证件 11010119900307889X 卡 6222020200112233445 手机 13812345678"),
            "证件 〔证件号〕 卡 〔卡号〕 手机 〔手机号〕"
        )
        // 金额不误伤（16 位以下的普通金额/日期原样通过）。
        XCTAssertEqual(CloudScrubber.scrub("午饭 38.50，2026-11-02"), "午饭 38.50，2026-11-02")
    }

    // 第 43 轮：模式表必须全部编译成功——少一条 = 某类号码静默不擦。
    func testAllPatternsCompile() {
        XCTAssertTrue(CloudScrubber.compileVerified,
                      "有模式没编译成功：号码类 PII 会从缝里漏出去")
    }
}
