import XCTest
import YuzhangDomain
@testable import YuzhangProduct

/// 报表**展示口径**（TDD 轮次 27–30）。
///
/// 这里盯的是一个很容易犯、后果很重的错：
/// **把"各人合计"当成总支出展示**。所以"未归属"必须是常驻一行。
final class BeneficiaryReportBuilderTests: XCTestCase {
    private func tag(_ name: String, _ amount: Int64, count: Int = 1) -> (tag: BeneficiaryTag, amountMinor: Int64, count: Int) {
        (BeneficiaryTag(name: name), amount, count)
    }

    private func summary(
        _ entries: [(tag: BeneficiaryTag, amountMinor: Int64, count: Int)],
        unattributed: Int64, unattributedCount: Int = 0
    ) -> BeneficiarySummary {
        BeneficiarySummary(
            perTag: entries, unattributedMinor: unattributed,
            unattributedCount: unattributedCount, currency: .cny
        )
    }

    // 轮次 27 · 「未归属」常驻

    /// **核心**：即使未归属是 0，这一行也必须存在——
    /// 它消失的那一刻，界面就只能拿"各人合计"冒充总支出。
    func testUnattributedRowIsAlwaysPresentEvenWhenZero() {
        let rows = BeneficiaryReportBuilder.rows(for: summary([tag("儿子", 50_000)], unattributed: 0))
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.last?.isUnattributed ?? false, "未归属永远在最后一行")
        XCTAssertEqual(rows.last?.name, "未归属")
        XCTAssertEqual(rows.last?.amountMinor, 0)
    }

    /// 完全没有标签时也要有未归属行（此时它就是全部支出）。
    func testUnattributedRowExistsWhenNothingIsTagged() {
        let rows = BeneficiaryReportBuilder.rows(for: summary([], unattributed: 88_000, unattributedCount: 3))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.name, "未归属")
        XCTAssertEqual(rows.first?.amountMinor, 88_000)
        XCTAssertEqual(rows.first?.count, 3)
    }

    // 轮次 28 · 排序

    /// 按金额降序；未归属不管多大/多小都排最后（它的位置是语义，不是大小）。
    func testRowsAreSortedByAmountWithUnattributedPinnedLast() {
        let rows = BeneficiaryReportBuilder.rows(for: summary(
            [tag("我", 300_000), tag("儿子", 120_000), tag("女儿", 60_000)],
            unattributed: 999_999, unattributedCount: 5
        ))
        XCTAssertEqual(rows.map(\.name), ["我", "儿子", "女儿", "未归属"])
    }

    /// 金额相同 → 按名字稳定排序（否则每次刷新顺序都在跳，像出了错）。
    func testEqualAmountsAreOrderedStablyByName() {
        let first = BeneficiaryReportBuilder.rows(for: summary(
            [tag("乙", 10_000), tag("甲", 10_000)], unattributed: 0
        ))
        let second = BeneficiaryReportBuilder.rows(for: summary(
            [tag("甲", 10_000), tag("乙", 10_000)], unattributed: 0
        ))
        XCTAssertEqual(first.map(\.name), second.map(\.name), "输入顺序不同，结果必须一致")
    }

    // 轮次 29 · 零金额标签不占位

    /// 刚建好、还没用过的标签不该以 ¥0 占据视线。
    func testZeroAmountTagsAreHiddenButUnattributedIsNot() {
        let rows = BeneficiaryReportBuilder.rows(for: summary(
            [tag("儿子", 50_000), tag("刚建的", 0, count: 0)], unattributed: 0
        ))
        XCTAssertEqual(rows.map(\.name), ["儿子", "未归属"], "0 金额的标签不显示；未归属要显示")
    }

    // 轮次 30 · 顶部文案不诱导错误理解

    /// **文案不许出现"总共"**——那会诱导用户把各人合计当总额。
    func testHeadlineNeverImpliesPerPersonSumIsTheTotal() {
        let headline = BeneficiaryReportBuilder.headline(for: summary(
            [tag("儿子", 50_000)], unattributed: 30_000
        ))
        XCTAssertFalse(headline.contains("总共"), "不能说'总共'：各人合计不是总支出")
        XCTAssertTrue(headline.contains("未归属"), "要主动解释未归属是什么")
    }

    /// 一笔都没分时给可行动的引导（而不是一句干巴巴的"暂无数据"）。
    func testHeadlineGuidesWhenNothingIsAttributed() {
        let headline = BeneficiaryReportBuilder.headline(for: summary([], unattributed: 50_000))
        XCTAssertTrue(headline.contains("给"), "要给出可以照着说的例子：\(headline)")
    }

    /// 每笔都分好了（未归属为 0）→ 明确说好，不制造焦虑。
    func testHeadlineAffirmsWhenFullyAttributed() {
        let headline = BeneficiaryReportBuilder.headline(for: summary([tag("儿子", 50_000)], unattributed: 0))
        XCTAssertFalse(headline.contains("未归属"))
    }
}
