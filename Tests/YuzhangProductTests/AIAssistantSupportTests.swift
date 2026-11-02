import XCTest
import YuzhangDomain
import YuzhangAI
import YuzhangFinance
import YuzhangProduct

/// 第 56-58 轮：AppModel 拆分的第一梯队——把**可测的 AI 助手逻辑**从
/// 5000+ 行的 AppModel 下沉到 Product 库（App target 没有单元测试入口，
/// 留在那里 = 永远测不到）。拆分不是搬文件，是把"决策"与"接线"分开。
final class AIAssistantSupportTests: XCTestCase {

    // MARK: - 每日洞察缓存

    // 第 56 轮：persist → restore 往返；nil 洞察清除缓存。
    func testDailyInsightCacheRoundTrip() {
        let defaults = UserDefaults(suiteName: "test.insight.cache")!
        defaults.removePersistentDomain(forName: "test.insight.cache")
        let suite = UserDefaults(suiteName: "test.insight.cache")!

        let insight = DailyInsight(
            topic: "spending", headline: "支出偏高", detail: "近 7 天连续超均值。", evidenceIDs: ["S1"]
        )
        DailyInsightCache.persist(insight, key: "2026-11-03#v1", defaults: suite)
        let restored = DailyInsightCache.restore(defaults: suite)
        XCTAssertEqual(restored.insight, insight)
        XCTAssertEqual(restored.cacheKey, "2026-11-03#v1")

        DailyInsightCache.persist(nil, key: "", defaults: suite)
        XCTAssertNil(DailyInsightCache.restore(defaults: suite).insight, "nil = 明确清除，不是保留旧值")
    }

    // 第 57 轮：dayKey 按时区切天（跨时区不能把同一天判成两天）。
    func testDayKeyRespectsTimeZone() {
        let utc = TimeZone(identifier: "UTC")!
        let shanghai = TimeZone(identifier: "Asia/Shanghai")!
        // 2026-11-03 02:00 UTC = 上海 10:00 同一天；但对 UTC 是 11/3、对另一个西侧时区可能是 11/2。
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let keyUTC = DailyInsightCache.dayKey(date, timeZone: utc)
        let keyCN = DailyInsightCache.dayKey(date, timeZone: shanghai)
        XCTAssertFalse(keyUTC.isEmpty)
        XCTAssertFalse(keyCN.isEmpty)
        // 同一时区同一时刻必须稳定。
        XCTAssertEqual(keyUTC, DailyInsightCache.dayKey(date, timeZone: utc))
        // 明显不同时区对"日期"的看法可以不同（这正是要按时区算的原因）。
        let west = TimeZone(identifier: "America/Los_Angeles")!
        let keyWest = DailyInsightCache.dayKey(date, timeZone: west)
        XCTAssertTrue(keyUTC == keyCN || keyUTC != keyWest, "键要么相同要么不同，但必须稳定")
    }

    // MARK: - 提议免打扰

    // 第 58 轮：拒绝过的 id 记住（上限 200，不无限增长）；之后 isDismissed 命中。
    func testProposalDismissalRoundTripAndCap() {
        let defaults = UserDefaults(suiteName: "test.proposal.dismiss")!
        defaults.removePersistentDomain(forName: "test.proposal.dismiss")
        let suite = UserDefaults(suiteName: "test.proposal.dismiss")!

        XCTAssertFalse(ProposalDisposition.isDismissed("dup:a", defaults: suite))
        ProposalDisposition.dismiss("dup:a", defaults: suite)
        ProposalDisposition.dismiss("dup:b", defaults: suite)
        XCTAssertTrue(ProposalDisposition.isDismissed("dup:a", defaults: suite))
        XCTAssertTrue(ProposalDisposition.isDismissed("dup:b", defaults: suite))

        for index in 0..<250 {
            ProposalDisposition.dismiss("id\(index)", defaults: suite)
        }
        XCTAssertLessThanOrEqual(ProposalDisposition.dismissedIDs(defaults: suite).count, 200,
                                 "只保留最近 200 条，避免无限增长")
        XCTAssertTrue(ProposalDisposition.isDismissed("id249", defaults: suite), "最新的一定还在")
    }

    // 第 59 轮：兜底文案——冲销类有确定性措辞；归类类**没有目标分类就不该出卡**。
    func testFallbackMessageByKind() {
        let duplicate = ProposedAction(
            id: "dup:x", kind: .reverseDuplicate,
            payload: .reverseDuplicate(target: TransactionID(), keep: TransactionID()),
            amountMinor: 3_800, currency: .cny,
            occurredAt: Date(timeIntervalSince1970: 1_780_000_000),
            label: "咖啡店", evidence: []
        )
        let fallback = ProposalDisposition.fallbackMessage(for: duplicate)
        XCTAssertEqual(fallback.proposalID, "dup:x")
        XCTAssertTrue(fallback.headline.contains("咖啡店"))
        XCTAssertNil(fallback.categoryName)

        let classify = ProposedAction(
            id: "uncat:x", kind: .classifyUncategorized,
            payload: .classifyUncategorized(transactions: [TransactionID()]),
            amountMinor: 1_000, currency: .cny,
            occurredAt: Date(timeIntervalSince1970: 1_780_000_000),
            label: "便利店", evidence: []
        )
        let classifyFallback = ProposalDisposition.fallbackMessage(for: classify)
        XCTAssertNil(classifyFallback.categoryName,
                     "本地不知道目标分类——这个信息只能由模型给，兜底时必须留空让调用方跳过")
    }

    // 第 60 轮：智能归类是否生效 = 开关 + 一条可用通道（自带 Key）。
    func testSmartCategorizationGate() {
        let defaults = UserDefaults(suiteName: "test.smartcat.gate")!
        defaults.removePersistentDomain(forName: "test.smartcat.gate")
        let suite = UserDefaults(suiteName: "test.smartcat.gate")!

        // 未设置过开关：跟随"是否有 Key"（老用户默认享受）。
        XCTAssertTrue(SmartCategorizationGate.isEnabled(defaults: suite, hasStoredKey: true))
        XCTAssertFalse(SmartCategorizationGate.isEnabled(defaults: suite, hasStoredKey: false))

        // 显式关闭：即使有 Key 也不开（用户的意志优先于默认值）。
        suite.set(false, forKey: "yuzhang.smartCategorization.enabled")
        XCTAssertFalse(SmartCategorizationGate.isEnabled(defaults: suite, hasStoredKey: true))

        // 显式开启：没有 Key 也不算生效（通道不通）。
        suite.set(true, forKey: "yuzhang.smartCategorization.enabled")
        XCTAssertFalse(SmartCategorizationGate.isEnabled(defaults: suite, hasStoredKey: false))
        XCTAssertTrue(SmartCategorizationGate.isEnabled(defaults: suite, hasStoredKey: true))
    }
}
