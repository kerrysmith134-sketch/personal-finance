import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 目标名必须像话：它是在界面上给用户看的标签。
///
/// 探测发现的两个真实缺陷（修前）：
///   · 「帮我建个目标」→ 名字变成「帮我建个」（请求语气词被当成了名字）
///   · 「存一笔钱」→ 名字变成「笔钱」（量词「一」被数字规则剥掉，剩「笔钱」）
/// 宁可用默认名「储蓄目标」，也不能给用户一个垃圾标签。
final class GoalNameQualityTests: XCTestCase {
    /// 垃圾名一律退回 nil（调用方用默认名）
    func testGarbageNamesFallBackToDefault() {
        let cases = [
            "帮我建个目标",     // 请求语气，无名字
            "存一笔钱",         // 量词残留
            "攒钱",             // 无名字
            "存 500",           // 只有金额
            "存 3 万",          // 只有金额
            "存 500 的目标",    // "目标"被当触发词剥掉，没剩名字
        ]
        for text in cases {
            XCTAssertNil(Knowledge.goalName(from: text), "「\(text)」不该产出名字")
        }
    }

    /// 正常输入仍要产出合理的名字（修别处不能弄坏这些）
    func testReasonableNamesArePreserved() {
        let cases: [(String, String)] = [
            ("存 3 万旅行基金", "旅行基金"),
            ("建目标 买房", "买房"),
            ("存 abc 旅行", "abc旅行"),
        ]
        for (text, expected) in cases {
            XCTAssertEqual(Knowledge.goalName(from: text), expected, "「\(text)」的名字不对")
        }
    }

    /// 名字里不残留触发词/语气词（哪怕首字符不是它们）
    func testNameNeverContainsTriggerWords() {
        let samples = ["存 3 万旅行基金", "建目标 买房基金", "攒钱 周末旅行"]
        for text in samples {
            guard let name = Knowledge.goalName(from: text) else { continue }
            for filler in Knowledge.goalNameLeadingFillers {
                XCTAssertFalse(name.hasPrefix(filler), "「\(name)」不该以「\(filler)」开头")
            }
        }
    }
}
