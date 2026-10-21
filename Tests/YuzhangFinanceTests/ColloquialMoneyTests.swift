import XCTest
import YuzhangDomain
import YuzhangData
import YuzhangShared
@testable import YuzhangFinance

/// 用户实测口语语料：逐字报数 + 社交语境分类。
final class ColloquialMoneyTests: XCTestCase {
    private func amount(_ text: String) -> Int64? {
        ChineseRuleParser.parse(text).extraction.amount?.minorUnits
    }

    /// 语音/方言习惯的逐字报数：「1 2 3 4 5块」= 12345 元（此前只读出 ¥1）。
    func testDigitByDigitArabic() {
        XCTAssertEqual(amount("1 2 3 4 5块"), 1_234_500)
        XCTAssertEqual(amount("1,2,3,4,5块"), 1_234_500)
        XCTAssertEqual(amount("12345块"), 1_234_500)
    }

    /// 「一二三四五块」= 12345 元（此前只读出 ¥5）。
    func testDigitByDigitChinese() {
        XCTAssertEqual(amount("一二三四五块"), 1_234_500)
        XCTAssertEqual(amount("一 二 三 四 五 块"), 1_234_500)
        XCTAssertEqual(amount("幺三五块"), 1_3500 - 100_000 + 100_000) // 135 元
        XCTAssertEqual(amount("幺三五块"), 13_500)
    }

    /// 中文数字展开（带单位）不受影响；单字「两块/十块」此前不支持，一并补上。
    func testCompoundNumeralsAndSingleChar() {
        XCTAssertEqual(amount("一万二千三百四十五块"), 1_234_500)
        XCTAssertEqual(amount("两块"), 200)
        XCTAssertEqual(amount("十块"), 1_000)
        XCTAssertEqual(amount("五块"), 500)
    }

    /// 社交语境优先：一顿饭的场合比吃了什么更能说明钱花在哪段关系上。
    func testSocialContextWinsOverFood() async throws {
        let store = try LedgerStore(inMemory: true)
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: SystemClock(), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        for text in ["请朋友吃饭 300", "请同事喝咖啡 120", "请客 500", "随礼 800"] {
            let draft = try await pipeline.draft(from: text)
            XCTAssertEqual(draft.extraction.category, "人情", "\(text) 应落人情，实际：\(String(describing: draft.extraction.category))")
        }
        // 自己吃饭仍是餐饮（别把社交规则扩大化）
        let own = try await pipeline.draft(from: "午饭 30")
        XCTAssertEqual(own.extraction.category, "餐饮")
    }
}
