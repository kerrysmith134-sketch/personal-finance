import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 意图路由不得劫持陈述句（实测复现：「买菜攒了不少」被判成建目标）：
/// 路由用 `contains` 子串匹配，关键词含单字"攒"和"存 "，
/// 陈述句（"我攒了三个月房租"）有被误判成"建目标"的风险。
final class GoalIntentHijackTests: XCTestCase {
    /// 期望被判成"建目标"（用户明确想建目标）
    func testGoalSentencesAreDetected() {
        for text in ["存 3 万旅行基金", "帮我建个目标", "攒钱 5000", "存 500 下个月", "存个 500 的目标"] {
            XCTAssertTrue(Knowledge.detectGoalIntent(in: text), "应识别为建目标：\(text)")
        }
    }

    /// 期望被判成"记账"（陈述/已发生的账，不能被目标路由抢走）
    func testRecordSentencesAreNotHijacked() {
        for text in ["午餐 35", "星巴克 35", "转给妈妈 500", "上个月存了 5000 块", "买菜攒了不少", "刚存了 200"] {
            XCTAssertFalse(Knowledge.detectGoalIntent(in: text), "不该被误判成建目标：\(text)")
        }
    }

    /// 完成时态是唯一判据：同样的关键词，只差一个「了」，结果必须不同。
    func testPastTenseMarkerIsTheDiscriminator() {
        XCTAssertTrue(Knowledge.detectGoalIntent(in: "存 500 下个月"), "无时态标记 → 祈使，触发")
        XCTAssertFalse(Knowledge.detectGoalIntent(in: "存了 500 下个月"), "带「了」→ 陈述，不劫持")
        XCTAssertTrue(Knowledge.detectGoalIntent(in: "攒钱 5000 旅行"), "无时态标记 → 触发")
        XCTAssertFalse(Knowledge.detectGoalIntent(in: "我已经攒了 5000 旅行"), "带「已经/了」→ 不劫持")
    }

    /// 时态标记在关键词**之后**出现，也必须排除（"存 500，已经够了"）。
    func testPastTenseMarkerAfterKeywordStillExcludes() {
        XCTAssertFalse(Knowledge.detectGoalIntent(in: "存 500 已经够了"), "时态标记在后也要排除")
    }
}
