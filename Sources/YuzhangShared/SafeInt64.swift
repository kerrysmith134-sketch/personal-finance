import Foundation

/// Int64 聚合运算的**不崩溃**口径（饱和，而不是 trap / 回绕）。
///
/// 为什么要它：统计引擎按行累加金额（收入/支出/分类桶/日桶…），而金额来自
/// 用户输入、CSV 导入、OCR 文本——都是**不可信输入**。两笔 `Int64.max/2` 的
/// "收入"相加就是一个 Swift 运行时 trap：整个 App 崩掉（实测：构造两笔巨款后
/// `CashflowEngine.cashflow` 直接 crash，不是抛错）。
/// 项目既有教训是"防火墙不能因为要拦的数字太大而把自己炸掉"（SafeNumber）；
/// 聚合口径同理：宁可饱和到边界，也不能崩。
///
/// 选**饱和**而不是可空/抛错：这些函数是纯查询（首页/分析/预算随时在调），
/// 改成 throwing 会让每个调用点都套 try，且"查询失败"对用户没有可行动含义。
/// 真实账本不可能接近 9.2e18 分（≈ 92 万亿亿元），饱和只在恶意/脏数据下出现，
/// 且方向诚实（不会回绕成负数假装"没花钱"）。
public enum SafeInt64 {
    /// 相加并饱和：上溢钳到 `Int64.max`，下溢钳到 `Int64.min`。
    public static func adding(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        guard !overflow else { return b >= 0 ? Int64.max : Int64.min }
        return sum
    }

    /// 相减并饱和（同上）。
    public static func subtracting(_ a: Int64, _ b: Int64) -> Int64 {
        let (diff, overflow) = a.subtractingReportingOverflow(b)
        guard !overflow else { return b >= 0 ? Int64.min : Int64.max }
        return diff
    }

    /// 序列求和并饱和（替代 `reduce(0, +)`——后者在金额量级上会 trap）。
    public static func sum<S: Sequence>(_ values: S) -> Int64 where S.Element == Int64 {
        var total: Int64 = 0
        for value in values { total = adding(total, value) }
        return total
    }

    /// 乘法并饱和（金额 × 笔数这类聚合才用；普通金额运算仍走 MoneyCalculator 的抛错口径）。
    public static func multiplying(_ a: Int64, _ b: Int64) -> Int64 {
        let (product, overflow) = a.multipliedReportingOverflow(by: b)
        guard !overflow else {
            let negative = (a < 0) != (b < 0)
            return negative ? Int64.min : Int64.max
        }
        return product
    }
}
