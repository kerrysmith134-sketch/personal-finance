import XCTest
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangAI
@testable import YuzhangFinance

/// 洞察防火墙 + 多币种折算 + 币种目录的边界。
/// 这三件事都直接影响"用户看到的数字是不是真的"。
final class InsightFirewallAndCurrencyTests: XCTestCase {
    private let facts = InsightFacts(facts: [
        InsightFact(id: "S1", text: "本月至今（3 天）支出 ¥38.21，基线（30 天）¥100，差额 -62%（-¥61.79）"),
        InsightFact(id: "S2", text: "本月支出构成前三：餐饮 ¥38.21（100%）"),
    ])

    // 第 25 轮：事实里出现过的百分比可以被引用（否则模型没法说"低 62%"）。
    func testAllowsPercentPresentInFacts() {
        let insight = DailyInsight(
            topic: "spending", headline: "本月支出比基线低 62%",
            detail: "餐饮占了全部 ¥38.21。", evidenceIDs: ["S1", "S2"]
        )
        XCTAssertNoThrow(try InsightFirewall.validate(insight, facts: facts))
    }

    // 第 26 轮：事实里没有的百分比照样拒绝（"低了 37%" 同样是编的）。
    func testRejectsPercentNotInFacts() {
        let insight = DailyInsight(
            topic: "spending", headline: "本月支出比基线低 37%",
            detail: "餐饮占比很高。", evidenceIDs: ["S1"]
        )
        XCTAssertThrowsError(try InsightFirewall.validate(insight, facts: facts)) { error in
            guard case DailyInsightError.fabricatedNumber = error else {
                return XCTFail("应判为编造数字，实际：\(error)")
            }
        }
    }

    // 第 27 轮：分与元是同一笔钱的两种口径，允许互相引用（否则模型写成"3821 分"就被误杀）。
    func testAllowsMinorUnitRestatement() {
        let insight = DailyInsight(
            topic: "spending", headline: "支出 3821 分",
            detail: "折算成元是 ¥38.21。", evidenceIDs: ["S1"]
        )
        XCTAssertNoThrow(try InsightFirewall.validate(insight, facts: facts))
    }

    // 第 28 轮：同币种交易忽略 effect 字段（它们只对外币有意义）。
    func testSameCurrencyIgnoresEffectFields() {
        let transaction = Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 5_000, currency: .cny),
            occurredAt: Date(), source: .manual,
            effectAmountMinor: 999_999, effectCurrency: .cny
        )
        XCTAssertEqual(settledMinor(for: transaction, base: .cny), 5_000, "同币种取原额，不被 effect 干扰")
    }

    // 第 29 轮（见 `CurrencyCatalogNameTests`：目录在 Product 层，FinanceTests 不依赖它）。

    // 第 30 轮：最小单位精度：日元 0 位、KWD 3 位、未知币种按 2 位。
    func testMinorUnitScaleDefaults() {
        XCTAssertEqual(CurrencyCode.jpy.minorUnitScale, 0)
        XCTAssertEqual(CurrencyCode(unchecked: "KRW").minorUnitScale, 0)
        XCTAssertEqual(CurrencyCode(unchecked: "KWD").minorUnitScale, 3)
        XCTAssertEqual(CurrencyCode.cny.minorUnitScale, 2)
        XCTAssertEqual(CurrencyCode(unchecked: "XYZ").minorUnitScale, 2, "未知币种按多数 ISO 惯例")
    }
}
