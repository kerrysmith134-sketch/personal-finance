import Foundation

/// **元 → 分**的唯一实现，**绝不 trap**。
///
/// ## 为什么必须集中在一处
///
/// `Int64(someDouble)` 在数值超出可表示范围时**直接 trap**（进程崩溃），
/// 而"看起来无害"的写法 `Int64((value * 100).rounded())` 到处都在用。
///
/// 这个坑在本项目里**反复出现过 4 次以上**：
///   · `AgentKernel` 里 `String(Int(d))`（已修，引入 `SafeNumber`）；
///   · `ReceiptInterpreter` 的金额与逐项校验（已修，加了 `isFinite && abs(...) <= 1e12`）；
///   · `AgentTools` 的金额（已修）；
///   · **`ReceiptInterpreter.freeTextCitesUnstatedNumber` 漏修**（模型自由文本生成器
///     ——提示注入可让它输出 25 位数字 → 崩溃）；
///   · **`ReceiptOCR` 的两处金额解析漏修**（OCR 把长编号读成带小数的数）。
///
/// "每处各自写一遍保护"就是会漏。所以这里只留一份，并由静态检查
/// （`testNoRawInt64ConversionFromDouble`）禁止再写裸转换。
public enum YuanConversion {
    /// 允许的最大金额（元）：1 万亿。超过它的一律视为**解析噪声**，不是金额。
    ///
    /// 选这个上限的理由：它远大于任何真实记账金额（含房价、车价），
    /// 又远小于 `Double` 精度失效区，避免"看似成功、实则被浮点吃掉精度"。
    public static let maxYuan: Double = 1e12

    /// Double 的精确整数上界（`2^53`）。超过它 `Double` 已无法精确表示整数。
    static let exactIntegerBound: Double = 9_007_199_254_740_992

    /// 「元」→「分」。非法（非有限 / 超量级 / 溢出）返回 **nil**，绝不 trap。
    public static func minorUnits(fromYuan yuan: Double) -> Int64? {
        guard yuan.isFinite, abs(yuan) <= maxYuan else { return nil }
        let scaled = (yuan * 100).rounded()
        guard scaled.isFinite, abs(scaled) <= exactIntegerBound else { return nil }
        return Int64(scaled)
    }

    /// 「元」→「分」（**Int64 输入**）：供整数金额路径用（预算 / 目标 / 现金底线）。
    ///
    /// 为什么需要单独一个入口：那些路径的金额来自 `Int64(textField)`，直接 `* 100`
    /// 是**整数溢出 trap**（不是浮点越界），与 Double 版不是同一个 bug。
    /// 为什么**不叫重载**：`minorUnits(fromYuan: 0)` 这种整数字面量在 Double/Int64 两个
    /// 重载之间会产生歧义（实测让既有测试编译不过）。显式命名比让调用方到处写 `0.0` 更好。
    /// 与 Double 版同口径：超过 `maxYuan` 视为噪声、返回 nil，绝不 trap。
    public static func minorUnits(fromYuanInt yuan: Int64) -> Int64? {
        guard abs(Double(yuan)) <= maxYuan else { return nil }
        let (result, overflow) = yuan.multipliedReportingOverflow(by: 100)
        return overflow ? nil : result
    }

    /// 「元」文本 →「分」。解析失败或非法同样返回 nil。
    public static func minorUnits(fromYuanText text: String) -> Int64? {
        let cleaned = text.replacingOccurrences(of: ",", with: "")
        guard let yuan = Double(cleaned) else { return nil }
        return minorUnits(fromYuan: yuan)
    }

    /// 「主币值」→「最小单位」，按币种的 `minorUnitScale` 换算（C-35）。
    ///
    /// 与 `minorUnits(fromYuan:)` 的区别：那个恒 ×100，只适用于 2 位小数币种。
    /// 日元/韩元（scale 0）用户输入 "500" 就是 500 个最小单位，不能 ×100；
    /// KWD 等（scale 3）输入 "1.234" 才是 1,234。
    /// 非法（非有限 / 超量级 / 溢出）返回 nil，绝不 trap。
    public static func minorUnits(fromValue value: Double, scale: Int) -> Int64? {
        guard value.isFinite, abs(value) <= maxYuan else { return nil }
        var factor: Double = 1
        for _ in 0..<max(0, scale) { factor *= 10 }
        let scaled = (value * factor).rounded()
        guard scaled.isFinite, abs(scaled) <= exactIntegerBound else { return nil }
        return Int64(scaled)
    }

    /// 「主币值」文本 →「最小单位」，按 `scale` 换算。解析失败返回 nil。
    public static func minorUnits(fromText text: String, scale: Int) -> Int64? {
        let cleaned = text.replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Double(cleaned) else { return nil }
        return minorUnits(fromValue: value, scale: scale)
    }
}
