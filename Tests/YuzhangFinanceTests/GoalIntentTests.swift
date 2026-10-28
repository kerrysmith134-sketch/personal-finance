import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 一句话建目标：意图识别与目标名提取。
/// 用户实测：语音说「存 3 万旅行基金」被记成了一笔 30000 的支出——
/// 意图必须先于记账被识别（AppModel.submitRecord 的路由已按此改）。
final class GoalIntentTests: XCTestCase {
    func testIntentDetection() {
        XCTAssertTrue(Knowledge.detectGoalIntent(in: "存 3 万旅行基金"))
        XCTAssertTrue(Knowledge.detectGoalIntent(in: "攒钱 5000"))
        XCTAssertTrue(Knowledge.detectGoalIntent(in: "建目标 生日礼物 2000"))
        // 记账语境不许误触：提到"存进"是转账（transferDestinationSpecs 管辖）
        XCTAssertFalse(Knowledge.detectGoalIntent(in: "午饭 30"))
        XCTAssertFalse(Knowledge.detectGoalIntent(in: "打车 26"))
    }

    func testGoalNameExtraction() {
        XCTAssertEqual(Knowledge.goalName(from: "存 3 万旅行基金"), "旅行基金")
        XCTAssertEqual(Knowledge.goalName(from: "建目标 生日礼物 2000"), "生日礼物")
        XCTAssertNil(Knowledge.goalName(from: "攒钱 5000"), "没有可用的名字 → 调用方用默认名")
        XCTAssertNil(Knowledge.goalName(from: "存目标 100"), "只有数字没有名字 → 默认名")
    }

    /// 名字提取不得误伤中文数字复合（「三万」的「三」不能残留在名字里）。
    func testChineseNumeralsStripped() {
        let name = Knowledge.goalName(from: "存三万旅行基金")
        XCTAssertEqual(name, "旅行基金", "实际：\(String(describing: name))")
    }
}
