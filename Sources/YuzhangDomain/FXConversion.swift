import Foundation

/// 汇率折算的**唯一实现**（原币 minor → 账户币种 minor）。
///
/// 为什么放在 Domain：两条写入路径都要用它——
/// 记账管线（Finance 的 `RecordPipeline.resolveEffect`，写入时查汇率）与
/// 编辑路径（Data 的 `LedgerStore.amend`，复用写入时的**快照**汇率）。
/// Data 不依赖 Finance，所以口径只能下沉到两者共同的 Domain；
/// 且本项目已有教训：同一口径两份实现会悄悄跑偏（SafeNumber / 数字防火墙）。
///
/// 口径（与既有管线逐字一致，抽出时未改行为）：
///   Decimal 乘法 → 四舍五入到整数分 → 超出 Int64 或结果 ≤0 → nil（拒绝而非 trap）。
/// 结果 ≤0 必须拒绝：极小金额折算后为 0，会让"这笔没花钱"，余额与流水对不上。
public enum FXConversion {
    /// 1 **主单位**原币 = `rate` **主单位**账户币种时（汇率源的语义，如 1 JPY = 0.048 CNY），
    /// `amountMinor`（**次单位**）折算后的账户币种 minor。
    ///
    /// 必须补上两边小数位的差：`minor × rate × 10^(sTo − sFrom)`。
    /// 此前直接在 minor 上乘 rate——当两币种小数位相同时（USD/CNY 都是 2）碰巧正确，
    /// 于是测试一直绿；而 **JPY/KRW/KWD（0 位/3 位）会差 100 倍**：
    /// 12000 日元（minor=12000）按 0.048 应得 576.00 CNY（57600 minor），
    /// 旧公式只给出 576 minor（5.76 元）——记一笔日本消费，账上少算 100 倍。
    ///
    /// - Returns: nil = 汇率非法 / 折算溢出 / 折算后为 0（调用方应拒绝而非编数）。
    public static func effectMinor(
        amountMinor: Int64, rate: Decimal,
        from: CurrencyCode, to: CurrencyCode
    ) -> Int64? {
        guard rate > 0 else { return nil }
        // 汇率的指数语义：10^delta（Decimal 保证十进制精确，不走 Double）。
        let scaleDelta = to.minorUnitScale - from.minorUnitScale
        var converted = Decimal(amountMinor) * rate
        if scaleDelta >= 0 {
            converted *= Decimal(sign: .plus, exponent: scaleDelta, significand: 1)
        } else {
            converted /= Decimal(sign: .plus, exponent: -scaleDelta, significand: 1)
        }
        // 天价汇率/巨额金额防护：超出 Int64 拒绝而非 trap（TDD 战役三 R5）
        guard converted <= Decimal(Int64.max), converted >= 0 else { return nil }
        converted = NSDecimalNumber(decimal: converted).rounding(accordingToBehavior: handler).decimalValue
        let minor = NSDecimalNumber(decimal: converted).int64Value
        guard minor > 0 else { return nil }
        return minor
    }

    /// **带符号**的折算（余额可以是负数：信用卡欠款/透支）。
    ///
    /// 与 `effectMinor` 的区别：允许 0 与负值，且不把"折算后为 0"当成错误
    /// （余额为 0 是正常状态）；溢出仍返回 nil（调用方标记异常而不是 trap）。
    public static func effectMinorForSigned(
        amountMinor: Int64, rate: Decimal,
        from: CurrencyCode, to: CurrencyCode
    ) -> Int64? {
        guard rate > 0 else { return nil }
        let scaleDelta = to.minorUnitScale - from.minorUnitScale
        var converted = Decimal(amountMinor) * rate
        if scaleDelta >= 0 {
            converted *= Decimal(sign: .plus, exponent: scaleDelta, significand: 1)
        } else {
            converted /= Decimal(sign: .plus, exponent: -scaleDelta, significand: 1)
        }
        guard converted <= Decimal(Int64.max), converted >= Decimal(Int64.min) else { return nil }
        converted = NSDecimalNumber(decimal: converted).rounding(accordingToBehavior: handler).decimalValue
        return NSDecimalNumber(decimal: converted).int64Value
    }

    private static let handler = NSDecimalNumberHandler(
        roundingMode: .plain, scale: 0,
        raiseOnExactness: false, raiseOnOverflow: false,
        raiseOnUnderflow: false, raiseOnDivideByZero: false
    )
}
