import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// V10：**多币种净值的折算口径**（opt-in，不改变既有纯本币净值语义）。
///
/// 判据：
/// 1. 外币正余额折成本币计入资产、负余额（外币信用卡）计入负债；
/// 2. 汇率是**主单位对主单位**，金额是次单位——小数位差由 FXConversion 统一补
///    （JPY/KRW 0 位与 CNY 2 位相差 100 倍，历史真 bug 见 docs/34 轮 3）；
/// 3. **拿不到汇率就不折算**，只列出币种（编汇率是第二个真相）；
/// 4. 不传汇率表 = 与旧行为完全一致（既有调用方零影响）。
final class BalanceSheetForeignTests: XCTestCase {
    private func sheet(
        accounts: [Account], balances: [AccountID: SignedAmount],
        rates: [CurrencyCode: Decimal] = [:]
    ) -> BalanceSheet {
        BalanceSheetEngine.sheet(
            accounts: accounts, balances: balances,
            monthlyAverageExpenseMinor: 300_000, bufferMinor: 100_000,
            foreignRates: rates
        )
    }

    private func amount(_ minor: Int64) -> SignedAmount {
        SignedAmount(minorUnits: minor, currency: .cny)
    }

    /// 日元外币账户正余额：12000 日元（minor，0 位）@0.048 → ¥576.00 = 57600 minor。
    func testForeignAssetIsConvertedWithMinorUnitScale() {
        let cny = Account(name: "工资卡", type: .bank, currency: .cny, initialBalanceMinor: 1_000_000)
        let jpy = Account(name: "日本现金", type: .cash, currency: .jpy, initialBalanceMinor: 0)
        let result = sheet(
            accounts: [cny, jpy],
            balances: [cny.id: amount(1_000_000), jpy.id: amount(12_000)],
            rates: [.jpy: Decimal(string: "0.048")!]
        )
        XCTAssertEqual(result.netWorthMinor, 1_000_000, "纯本币净值口径不变")
        XCTAssertEqual(result.foreignConvertedAssetsMinor, 57_600,
                       "12000 日元 × 0.048 = ¥576.00 → 57600 minor（小数位差 ×100）")
        XCTAssertEqual(result.netWorthIncludingForeignMinor, 1_057_600)
        XCTAssertTrue(result.foreignConversionComplete)
        XCTAssertEqual(result.foreignRatesUsed[.jpy], Decimal(string: "0.048"))
        XCTAssertEqual(result.foreignLines.count, 1, "外币明细仍按币种分组可见")
    }

    /// 外币信用卡负余额 → 折算成负债（绝对值），净值里扣掉，不能反向变资产。
    func testForeignLiabilityIsConvertedAsDebt() {
        let cny = Account(name: "工资卡", type: .bank, currency: .cny, initialBalanceMinor: 1_000_000)
        let usd = Account(name: "美元卡", type: .creditCard, currency: .usd, initialBalanceMinor: 0)
        let result = sheet(
            accounts: [cny, usd],
            balances: [cny.id: amount(1_000_000), usd.id: amount(-1_000)],
            rates: [.usd: Decimal(string: "7.15")!]
        )
        XCTAssertEqual(result.foreignConvertedAssetsMinor, 0)
        XCTAssertEqual(result.foreignConvertedLiabilitiesMinor, 7_150, "10.00 美元 = ¥71.50")
        XCTAssertEqual(result.netWorthIncludingForeignMinor, 1_000_000 - 7_150)
    }

    /// 缺汇率的币种：不折算、不猜，只列名并标记不完整。
    func testMissingRateIsExcludedAndNamed() {
        let cny = Account(name: "工资卡", type: .bank, currency: .cny, initialBalanceMinor: 1_000_000)
        let hkd = Account(name: "香港卡", type: .bank, currency: CurrencyCode(unchecked: "HKD"), initialBalanceMinor: 0)
        let result = sheet(
            accounts: [cny, hkd],
            balances: [cny.id: amount(1_000_000), hkd.id: amount(50_000)],
            // 开了折算（非空表）但没有 HKD 汇率
            rates: [.usd: Decimal(string: "7.15")!]
        )
        XCTAssertEqual(result.foreignConvertedAssetsMinor, 0, "没有汇率就不折算（不猜）")
        XCTAssertEqual(result.foreignUnconvertedCurrencies, [CurrencyCode(unchecked: "HKD")])
        XCTAssertFalse(result.foreignConversionComplete)
        XCTAssertEqual(result.netWorthIncludingForeignMinor, 1_000_000, "未折算的不进净值")
        XCTAssertTrue(result.foreignLines.keys.contains(CurrencyCode(unchecked: "HKD")),
                      "但明细里仍要看得见这个账户")
    }

    /// 不传汇率表（旧调用方）→ 行为与改动前完全一致。
    func testDefaultBehaviourIsUnchangedWithoutRates() {
        let cny = Account(name: "工资卡", type: .bank, currency: .cny, initialBalanceMinor: 1_000_000)
        let jpy = Account(name: "日本现金", type: .cash, currency: .jpy, initialBalanceMinor: 0)
        let result = sheet(accounts: [cny, jpy], balances: [cny.id: amount(800_000), jpy.id: amount(9_000)])
        XCTAssertEqual(result.netWorthMinor, 800_000)
        XCTAssertEqual(result.netWorthIncludingForeignMinor, 800_000, "没给汇率就当纯本币净值")
        XCTAssertTrue(result.foreignConversionComplete, "没有外币可折算 = 完整")
        XCTAssertEqual(result.foreignConvertedAssetsMinor, 0)
    }

    /// 币种内部自洽：外币账户余额币种是账户币种，不应被当成 CNY 数额参与本币累计。
    func testForeignBalanceDoesNotLeakIntoCNYAssets() {
        let cny = Account(name: "工资卡", type: .bank, currency: .cny, initialBalanceMinor: 1_000_000)
        let jpy = Account(name: "日本现金", type: .cash, currency: .jpy, initialBalanceMinor: 0)
        let result = sheet(
            accounts: [cny, jpy],
            balances: [cny.id: amount(500_000), jpy.id: amount(12_000)],
            rates: [.jpy: Decimal(string: "0.05")!]
        )
        XCTAssertEqual(result.totalAssetsMinor, 500_000, "本币资产不含外币原币数额（不能把 12000 日元当 12000 分）")
        XCTAssertEqual(result.foreignConvertedAssetsMinor, 60_000)
    }
}
