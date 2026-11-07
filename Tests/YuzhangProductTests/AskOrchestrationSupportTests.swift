import XCTest
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangProduct

/// Ask 域可测逻辑下沉（AppModel 拆分第二梯队第三批）。
///
/// 为什么下沉：App target 没有单元测试入口——这两块逻辑原来长在 AppModel 里
/// （`parseWhatIf` / V4 方案式建议的接线块），**永远测不到**（第一梯队
/// AIAssistantSupport 立的同款范式）。这里钉的是**接线口径**：
/// what-if 的关键词与符号语义、V4 的关键词表 / 当期区间（注入时区）/ 目标钳制常数
/// ——引擎本身（RecommendationEngine/ScenarioEngine）在 Finance 测试里已覆盖。
final class AskOrchestrationSupportTests: XCTestCase {
    // MARK: 1. what-if 路由（原 AppModel.parseWhatIf，逐字迁移）

    /// 省钱方向（少花/省下/多存/少存）→ delta 为**负**（支出减少）；
    /// 「多花/多消费」翻转为正。horizon 固定 30 天。
    func testWhatIfSignSemantics() throws {
        let saving = try XCTUnwrap(AskWhatIf.parse("如果每月少花 500"))
        XCTAssertEqual(saving.deltaMinor, -50_000, "少花 = 支出减少 = 负 delta")
        XCTAssertEqual(saving.horizonDays, 30)

        let extra = try XCTUnwrap(AskWhatIf.parse("假如我多花 300"))
        XCTAssertEqual(extra.deltaMinor, 30_000, "多花 = 支出增加 = 正 delta")

        let saveMore = try XCTUnwrap(AskWhatIf.parse("每月多存 1000 会怎样"))
        XCTAssertEqual(saveMore.deltaMinor, -100_000, "多存 = 可支配减少，走省的方向")

        let saved = try XCTUnwrap(AskWhatIf.parse("省下 200"))
        XCTAssertEqual(saved.deltaMinor, -20_000)
    }

    /// 无触发词 → nil（不劫持普通问题）；有触发词但读不出金额 → nil（Fail Closed：
    /// 宁可走后面的普通问答，也不猜一个 delta 去推演）。
    func testWhatIfRequiresTriggerAndAmount() {
        XCTAssertNil(AskWhatIf.parse("晚饭吃什么"), "普通问题不得被 what-if 劫持")
        XCTAssertNil(AskWhatIf.parse("如果今天心情不错"), "有触发词但没金额 → 不推演")
        XCTAssertNil(AskWhatIf.parse(""))
    }

    // MARK: 2. V4 方案式建议的接线口径

    /// 关键词表（原样迁移自 AppModel 内联数组——表本身是产品决策，改表这条先红）。
    func testReductionTriggerKeywords() {
        XCTAssertTrue(AskReductionSupport.matches("有什么办法省钱"))
        XCTAssertTrue(AskReductionSupport.matches("怎么降低开支"))
        XCTAssertTrue(AskReductionSupport.matches("帮我减少外卖"))
        XCTAssertTrue(AskReductionSupport.matches("能不能砍掉一些开销"))
        XCTAssertTrue(AskReductionSupport.matches("每个月少花点钱"))
        XCTAssertFalse(AskReductionSupport.matches("晚饭吃什么"))
        XCTAssertFalse(AskReductionSupport.matches(""))
    }

    /// 目标节省额钳制：最大类支出的 1/10，下限 ¥100、上限 ¥500。
    /// 常数是产品决策（选项太多 = 让用户重新做决策；太少 = 凑不够），钉死。
    func testTargetSavingMinorClamps() {
        XCTAssertEqual(AskReductionSupport.targetSavingMinor(largestMinor: 0), 10_000,
                       "没支出也给下限目标（引擎自己按规则出选项）")
        XCTAssertEqual(AskReductionSupport.targetSavingMinor(largestMinor: 50_000), 10_000, "1/10 低于下限 → 抬到下限")
        XCTAssertEqual(AskReductionSupport.targetSavingMinor(largestMinor: 300_000), 30_000, "区间内取 1/10")
        XCTAssertEqual(AskReductionSupport.targetSavingMinor(largestMinor: 600_000), 50_000, "1/10 超上限 → 压到上限")
    }

    /// 当期区间按**注入的时区**取月首（同 80a63b9 / AttentionHistory 的时钟卫生口径）：
    /// 上海 2026-11-01 00:30 这个时刻，上海日历的"本月"从 11-1 起，
    /// 同一时刻的美西日历还在 10-31——月首要跟着注入时区走，不是机器时区。
    func testCurrentMonthPeriodUsesInjectedTimeZone() {
        var shanghai = Calendar(identifier: .gregorian)
        shanghai.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        var la = Calendar(identifier: .gregorian)
        la.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let crossMonthInstant = shanghai.date(
            from: DateComponents(year: 2026, month: 11, day: 1, hour: 0, minute: 30)
        )!

        let shPeriod = AskReductionSupport.currentMonthPeriod(timeZone: shanghai.timeZone, now: crossMonthInstant)
        let laPeriod = AskReductionSupport.currentMonthPeriod(timeZone: la.timeZone, now: crossMonthInstant)

        XCTAssertEqual(shanghai.component(.day, from: shPeriod.start), 1, "上海：11-1 00:30 → 本月从 1 号起")
        XCTAssertEqual(shanghai.component(.month, from: shPeriod.start), 11)
        // 美西：同一绝对时刻还在 10-31 → 本月是 10 月（月首=10-1）。
        // **月份差（11 vs 10）就是注入生效的证明**：若代码偷读机器时区
        //（耶路撒冷 UTC+3，此刻 10-31），上海那条断言（期望 11 月）会先红。
        XCTAssertEqual(la.component(.month, from: laPeriod.start), 10, "美西：同一时刻还在 10 月")
        XCTAssertEqual(la.component(.day, from: laPeriod.start), 1, "月首按定义是当月 1 号（注入时区下的）")
        // 右端点含"此刻"（与唯一实现 currentMonthToDateInterval 同口径：刚记的账不能漏）
        XCTAssertEqual(shPeriod.end, crossMonthInstant)
        XCTAssertEqual(laPeriod.end, crossMonthInstant)
    }

    /// 端到端：匹配问题 + 有账本视图 → 由引擎算出选项；
    /// 不匹配 → 空（不白算）；匹配但视图缺失（账本不完整）→ 空（Fail Closed）。
    func testReductionOptionsEndToEnd() throws {
        let dining = CategoryID()
        let categories = [CategoryRecord(id: dining, name: "咖啡饮品")]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 15))!
        // 当期 6 笔咖啡（≥3 才算"习惯"，非保护类目）→ 引擎应给出选项
        let txs = (1...6).map { day in
            Transaction(
                accountID: AccountID(), type: .expense,
                amount: Money(unchecked: 3_000, currency: .cny),
                occurredAt: calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: 12))!,
                merchantID: nil, categoryID: dining, source: .manual
            )
        }
        let view = try XCTUnwrap(VerifiedLedgerView(
            accounts: [], transactions: txs, events: [], categories: categories,
            beneficiaryTags: [], ledgerVersion: 1, ledgerGeneration: 0, analysisVersion: 0,
            integrity: .clean
        ))

        let matched = AskReductionSupport.options(
            question: "怎么省钱", view: view, timeZone: calendar.timeZone, now: now
        )
        XCTAssertFalse(matched.isEmpty, "匹配问题 + 当期有 6 笔咖啡 → 应有削减选项")
        XCTAssertTrue(matched.allSatisfy { $0.categoryName == "咖啡饮品" })

        let unmatched = AskReductionSupport.options(
            question: "晚饭吃什么", view: view, timeZone: calendar.timeZone, now: now
        )
        XCTAssertTrue(unmatched.isEmpty, "不匹配的问题不该产出方案（也不该白算）")

        let noView = AskReductionSupport.options(
            question: "怎么省钱", view: nil, timeZone: calendar.timeZone, now: now
        )
        XCTAssertTrue(noView.isEmpty, "没有可信账本视图 → 不给方案（Fail Closed，与原 if-let 语义一致）")
    }
}
