import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 第三季 R1–R6：**V10 新代码的边界**（对外币折算函数与资产负债表折算口径）。
///
/// V10 是本会话新加的代码，最需要先扫：新代码没有历史踩坑记录。
final class V10NetWorthEdgeTests: XCTestCase {
    // MARK: - R1：带符号折算函数

    func testSignedConversionHandlesZeroAndNegative() throws {
        let rate = Decimal(string: "0.048")!
        XCTAssertEqual(FXConversion.effectMinorForSigned(
            amountMinor: 0, rate: rate, from: .jpy, to: .cny
        ), 0, "零余额折算回 0（不是 nil）")
        XCTAssertEqual(FXConversion.effectMinorForSigned(
            amountMinor: -12_000, rate: rate, from: .jpy, to: .cny
        ), -57_600, "负余额（信用卡欠款）折成负数")
        XCTAssertNil(FXConversion.effectMinorForSigned(
            amountMinor: 100, rate: 0, from: .jpy, to: .cny
        ))
        XCTAssertNil(FXConversion.effectMinorForSigned(
            amountMinor: 100, rate: -0.5, from: .jpy, to: .cny
        ), "负汇率是数据错误，不是'反向折算'")
    }

    func testSignedConversionRejectsOverflowInsteadOfTrapping() {
        // Int64.max 分 × 7.15 → 溢出：必须返回 nil（调用方标记异常），不能 trap
        XCTAssertNil(FXConversion.effectMinorForSigned(
            amountMinor: Int64.max, rate: Decimal(string: "7.15")!, from: .usd, to: .cny
        ))
        XCTAssertNil(FXConversion.effectMinorForSigned(
            amountMinor: Int64.min, rate: Decimal(string: "7.15")!, from: .usd, to: .cny
        ))
    }

    func testSignedConversionRoundIsHalfAwayFromZero() {
        // 0.5 → 1；-0.5 → -1（plain 不是银行家舍入，正负对称）
        XCTAssertEqual(FXConversion.effectMinorForSigned(
            amountMinor: 1, rate: Decimal(string: "0.5")!, from: .cny, to: .cny
        ), 1)
        XCTAssertEqual(FXConversion.effectMinorForSigned(
            amountMinor: -1, rate: Decimal(string: "0.5")!, from: .cny, to: .cny
        ), -1)
    }

    // MARK: - R2：混合汇率（部分币种有、部分没有）

    private func sheet(
        _ accounts: [Account], _ balances: [AccountID: SignedAmount],
        rates: [CurrencyCode: Decimal]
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

    func testPartialRatesConvertOnlyTheCurrenciesWithRates() {
        let cny = Account(name: "工资卡", type: .bank, currency: .cny, initialBalanceMinor: 1_000_000)
        let jpy = Account(name: "日本现金", type: .cash, currency: .jpy, initialBalanceMinor: 0)
        let usd = Account(name: "美元卡", type: .bank, currency: .usd, initialBalanceMinor: 0)
        let result = sheet(
            [cny, jpy, usd],
            [cny.id: amount(1_000_000), jpy.id: amount(12_000), usd.id: amount(10_000)],
            rates: [.jpy: Decimal(string: "0.048")!]
        )
        XCTAssertEqual(result.foreignConvertedAssetsMinor, 57_600, "只折算有汇率的 JPY")
        XCTAssertEqual(result.foreignUnconvertedCurrencies, [.usd])
        XCTAssertEqual(result.foreignRatesUsed, [.jpy: Decimal(string: "0.048")!],
                       "审计表只记录真正用到的汇率")
        XCTAssertEqual(result.netWorthIncludingForeignMinor, 1_057_600)
    }

    // MARK: - R3：零余额外币账户

    func testZeroBalanceForeignAccountIsRecordedAsConverted() {
        let cny = Account(name: "工资卡", type: .bank, currency: .cny, initialBalanceMinor: 1_000_000)
        let usd = Account(name: "美元卡", type: .bank, currency: .usd, initialBalanceMinor: 0)
        let result = sheet(
            [cny, usd], [cny.id: amount(1_000_000), usd.id: amount(0)],
            rates: [.usd: Decimal(string: "7.15")!]
        )
        XCTAssertEqual(result.foreignConvertedAssetsMinor, 0)
        XCTAssertEqual(result.foreignConvertedLiabilitiesMinor, 0)
        XCTAssertTrue(result.foreignConversionComplete, "零余额也算已折算（有汇率）")
        XCTAssertEqual(result.foreignRatesUsed[.usd], Decimal(string: "7.15"))
    }

    // MARK: - R4：没有外币账户但给了汇率表

    func testNoForeignAccountsWithRatesTableIsComplete() {
        let cny = Account(name: "工资卡", type: .bank, currency: .cny, initialBalanceMinor: 500_000)
        let result = sheet(
            [cny], [cny.id: amount(500_000)],
            rates: [.usd: Decimal(string: "7.15")!]
        )
        XCTAssertTrue(result.foreignConversionComplete)
        XCTAssertTrue(result.foreignUnconvertedCurrencies.isEmpty)
        XCTAssertEqual(result.netWorthIncludingForeignMinor, result.netWorthMinor)
    }

    // MARK: - R5：同币种正负账户并存

    func testForeignAssetAndLiabilitySameCurrencyAreSeparated() {
        let cny = Account(name: "工资卡", type: .bank, currency: .cny, initialBalanceMinor: 1_000_000)
        let usdBank = Account(name: "美元储蓄", type: .bank, currency: .usd, initialBalanceMinor: 0)
        let usdCard = Account(name: "美元卡", type: .creditCard, currency: .usd, initialBalanceMinor: 0)
        let result = sheet(
            [cny, usdBank, usdCard],
            [cny.id: amount(1_000_000), usdBank.id: amount(2_000), usdCard.id: amount(-500)],
            rates: [.usd: Decimal(string: "7.15")!]
        )
        XCTAssertEqual(result.foreignConvertedAssetsMinor, 14_300, "20.00 美元资产 = ¥143.00")
        XCTAssertEqual(result.foreignConvertedLiabilitiesMinor, 3_575, "5.00 美元欠款 = ¥35.75")
        XCTAssertEqual(result.netWorthIncludingForeignMinor, 1_000_000 + 14_300 - 3_575)
    }

    // MARK: - R6：折算溢出必须被标记而不是崩

    func testConversionOverflowIsFlaggedNotCrashing() {
        let cny = Account(name: "工资卡", type: .bank, currency: .cny, initialBalanceMinor: 1_000)
        let usd = Account(name: "美元卡", type: .bank, currency: .usd, initialBalanceMinor: 0)
        let result = sheet(
            [cny, usd],
            [cny.id: amount(1_000), usd.id: amount(Int64.max)],
            rates: [.usd: Decimal(string: "7.15")!]
        )
        XCTAssertTrue(result.arithmeticOverflowed, "折算溢出必须被标记，数字不可当作准确值")
        XCTAssertTrue(result.foreignUnconvertedCurrencies.contains(.usd), "折不了就列名，不能算成 0")
        XCTAssertEqual(result.netWorthIncludingForeignMinor, 1_000, "溢出的部分不进净值")
    }
}
