import XCTest
import Foundation
import YuzhangDomain
import YuzhangData
import YuzhangShared
@testable import YuzhangFinance

/// 一句话记多笔：「午饭 30，晚饭 55」→ 两笔草稿。
/// 单句行为**逐字节不变**是底线（既有语料全绿即证）。
final class MultiEntryParsingTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!

    override func setUpWithError() throws {
        store = try LedgerStore(inMemory: true)
        pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: SystemClock(),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    // MARK: 分段器（纯函数）

    func testSplitterCorpus() {
        // 多金额 → 拆
        XCTAssertEqual(ChineseRuleParser.splitIntoEntrySegments("午饭 30，晚饭 55").count, 2)
        XCTAssertEqual(ChineseRuleParser.splitIntoEntrySegments("咖啡 20 还有蛋糕 18").count, 2)
        XCTAssertEqual(ChineseRuleParser.splitIntoEntrySegments("a 10，b 20，c 30").count, 3)
        // 单金额 → 不拆（原样返回）
        XCTAssertEqual(ChineseRuleParser.splitIntoEntrySegments("咖啡 35").count, 1)
        XCTAssertEqual(ChineseRuleParser.splitIntoEntrySegments("给张三和李四 100").count, 1,
                       "「和」不拆：一个金额不是两笔")
        XCTAssertEqual(ChineseRuleParser.splitIntoEntrySegments("iPhone15 和壳 50").count, 1,
                       "iPhone15 的 15 紧贴字母不算金额，只剩一个金额 → 不拆")
        // 金额判定与正式解析同一套：万要认
        XCTAssertEqual(ChineseRuleParser.splitIntoEntrySegments("甲 1万，乙 500").count, 2)
    }

    // MARK: 端到端（管线）

    private func entries(_ text: String) async throws -> [TransactionDraft] {
        try await pipeline.draftEntries(from: text)
    }

    func testTwoEntriesFromOneSentence() async throws {
        let drafts = try await entries("午饭 30，晚饭 55")
        XCTAssertEqual(drafts.count, 2)
        XCTAssertEqual(drafts.map { $0.resolvedAmount?.minorUnits }, [3_000, 5_500])
    }

    func testThreeEntries() async throws {
        let drafts = try await entries("咖啡 20，地铁 4，报纸 3")
        XCTAssertEqual(drafts.count, 3)
        XCTAssertEqual(drafts.map { $0.resolvedAmount?.minorUnits }, [2_000, 400, 300])
    }

    /// 句级继承：分段里没说的日期以整句为准（"昨天"只在整句里）。
    /// 参照系用**真实时钟的前一天**（pipeline 用 SystemClock），不与固定时间戳混算。
    ///
    /// 断言日历必须与 pipeline 同一时区（Asia/Shanghai，见 setUp）：
    /// 此前用 `Calendar(identifier: .gregorian)`（.current 跟随机器时区），
    /// 换机时区后「昨天」的绝对时刻（上海 11-06 中午）在美西日历里读成 11-05，
    /// 期望值（美西昨天 11-06）对不上——生产里 pipeline 与展示日历都是设备
    /// 本地时区（一致），只有测试把两个参照系拆开了（时钟卫生，同 80a63b9）。
    func testSentenceLevelDateIsInheritedBySegments() async throws {
        let drafts = try await entries("昨天 咖啡 20，蛋糕 18")
        XCTAssertEqual(drafts.count, 2)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let expectedDay = calendar.component(.day, from: Date(timeIntervalSinceNow: -86_400))
        let expectedMonth = calendar.component(.month, from: Date(timeIntervalSinceNow: -86_400))
        for draft in drafts {
            let date = try XCTUnwrap(draft.resolvedDate)
            XCTAssertEqual(calendar.component(.day, from: date), expectedDay,
                           "两笔都应落在「昨天」（真实时钟前一天）")
            XCTAssertEqual(calendar.component(.month, from: date), expectedMonth)
        }
    }

    /// 逐字相同的两段是真两杯：改名后幂等键天然不同，绝不吞一笔。
    func testIdenticalSegmentsStayDistinct() async throws {
        let drafts = try await entries("咖啡 20，咖啡 20")
        XCTAssertEqual(drafts.count, 2)
        XCTAssertEqual(drafts.compactMap { $0.resolvedAmount?.minorUnits }, [2_000, 2_000])
    }

    /// 单句路径完全不变（既有行为回归）。
    func testSingleSentenceUnchanged() async throws {
        let drafts = try await entries("咖啡 35")
        XCTAssertEqual(drafts.count, 1)
        XCTAssertEqual(drafts.first?.resolvedAmount?.minorUnits, 3_500)
    }

    /// 全都读不出金额 → 退回整句（让原有"缺金额"文案说话）。
    func testNoAmountAnywhereFallsBackToWholeSentence() async throws {
        // 「和」不拆 → 单段 → 原有路径
        let drafts = try await entries("买了点东西")
        XCTAssertEqual(drafts.count, 1)
    }
}
