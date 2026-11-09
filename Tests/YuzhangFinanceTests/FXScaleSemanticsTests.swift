import XCTest
import YuzhangDomain
import YuzhangFinance

/// 轮 3：**汇率是主单位对主单位，金额是次单位——小数位差必须补上**。
///
/// 生产汇率源（frankfurter.app）返回的是主单位汇率（1 JPY = 0.048 CNY）。
/// 而账本金额存的是次单位（JPY 0 位、CNY 2 位）。旧公式直接在 minor 上乘 rate：
///   12000 日元（minor=12000）× 0.048 = 576 minor = **¥5.76**（正确是 ¥576.00 = 57600 minor）
/// 只在两币种小数位相同时（USD/CNY 都是 2）碰巧正确，所以既有测试一直绿——
/// 但 JPY/KRW（0 位）会差 100 倍、KWD（3 位）差 10 倍，且错得很安静。
final class FXScaleSemanticsTests: XCTestCase {
    private struct FixedFX: FXProvider {
        let rate: Decimal
        func rate(from: CurrencyCode, to: CurrencyCode) async -> Decimal? { rate }
    }

    /// JPY（0 位）→ CNY（2 位）：12000 日元 @0.048 = ¥576.00 = 57600 minor。
    func testZeroDecimalSourceScalesUpToTwoDecimals() async throws {
        let effect = try await RecordPipeline.resolveEffectAmount(
            amount: Money(unchecked: 12_000, currency: .jpy),
            accountCurrency: .cny, fx: FixedFX(rate: Decimal(string: "0.048")!)
        )
        XCTAssertEqual(effect?.minorUnits, 57_600, "日元少算 100 倍会让日本消费在报表里几乎消失")
        XCTAssertEqual(effect?.currency, .cny)
    }

    /// CNY（2 位）→ JPY（0 位）：¥576.00 @(1/0.048=20.833) ≈ 12000 日元 = 12000 minor。
    func testTwoDecimalSourceScalesDownToZeroDecimals() async throws {
        let effect = try await RecordPipeline.resolveEffectAmount(
            amount: Money(unchecked: 57_600, currency: .cny),
            accountCurrency: .jpy, fx: FixedFX(rate: Decimal(string: "20.8333")!)
        )
        // ¥576.00（57600 minor）× 20.8333 = 11,999.98 日元 → 四舍五入 12,000 日元
        // （JPY 无小数位：次单位=主单位，所以 minor 就是 12_000）
        XCTAssertEqual(effect?.minorUnits, 12_000)
    }

    /// KWD（3 位）→ CNY（2 位）：1.500 KWD（minor=1500）@ 23.0 = ¥34.50 = 3450 minor。
    func testThreeDecimalSourceIsHandled() async throws {
        let effect = try await RecordPipeline.resolveEffectAmount(
            amount: Money(unchecked: 1_500, currency: CurrencyCode(unchecked: "KWD")),
            accountCurrency: .cny, fx: FixedFX(rate: Decimal(string: "23.0")!)
        )
        XCTAssertEqual(effect?.minorUnits, 3_450)
    }

    /// 同币种：不做折算、不产生汇率（既有契约不变）。
    func testSameCurrencyReturnsNilEffect() async throws {
        let result = try await RecordPipeline.resolveEffect(
            amount: Money(unchecked: 3_500, currency: .cny),
            accountCurrency: .cny, fx: FixedFX(rate: 7.15)
        )
        XCTAssertNil(result.amount)
        XCTAssertNil(result.rate)
    }

    /// USD（2 位）→ CNY（2 位）：小数位差 0，与既有测试一致（不能把这条改坏）。
    func testSameScaleCurrenciesKeepExistingBehavior() async throws {
        let effect = try await RecordPipeline.resolveEffectAmount(
            amount: Money(unchecked: 1_000, currency: .usd),
            accountCurrency: .cny, fx: FixedFX(rate: Decimal(string: "7.15")!)
        )
        XCTAssertEqual(effect?.minorUnits, 7_150)
    }
}
