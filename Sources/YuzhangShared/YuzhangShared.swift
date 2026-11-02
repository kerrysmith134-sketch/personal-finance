import Foundation
import os

// 共享基础工具。保持极薄：日志、时间源（INV-17：时间必须可 Replay，
// 业务代码禁止裸调 Date()，一律经 Clock 注入）。

public protocol YuzhangClock: Sendable {
    func now() -> Date
}

/// **性能预算的唯一来源**（docs/05 §2 冻结的体验指标）。
///
/// 为什么放在 Shared 而不是 Product：这些数字要**同时**被产品层和性能测试引用。
/// 此前它定义在 `YuzhangProduct.PerformanceBudget` 里却零引用，测试各自硬编码
/// （`0.5`、`300`、`10`），于是规格与门禁两头都可能悄悄漂移；
/// 而且那份里的 `coldStartSeconds = 60 - 53 = 7` 与它自己的注释
/// 「Time to Financial Value < 60s」**直接矛盾**——一个没人读的常量就这么错了。
/// 现在：测试直接引用这里的值，改预算必须改一处、且立刻影响门禁。
public enum PerformanceBudget {
    /// 记账全流程（说→解析→确认→入账）。
    public static let recordFlowSeconds: TimeInterval = 10
    /// 语音到确认卡片。
    public static let voiceToCardSeconds: TimeInterval = 1.5
    /// 本地解析（单条）。
    public static let localParseSeconds: TimeInterval = 0.5
    /// Cold Start：Time to Financial Value < 60 秒。
    public static let coldStartSeconds: TimeInterval = 60
    /// 1 万笔入账（数量级守卫，正常 20–30s）。
    public static let bulkInsert10kSeconds: TimeInterval = 300
    /// 1 万笔重放。
    public static let replay10kSeconds: TimeInterval = 10
}

public struct SystemClock: YuzhangClock {
    public init() {}
    public func now() -> Date { Date() }
}

/// 固定时钟：测试与 Golden Case 重放用（referenceDate 语义）。
public final class FixedClock: YuzhangClock, @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    public init(_ date: Date) { self.date = date }

    public func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    public func advance(by interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        date = date.addingTimeInterval(interval)
    }
}

public enum YuzhangLog {
    private static let state = OSAllocatedUnfairLock(initialState: false)

    public static var isEnabled: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    public static func info(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        print("[yuzhang][info] \(message())")    }

    /// 需要被看见的异常（数据完整性、降级路径）。独立于 info：检索时按级别过滤。
    public static func warning(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        print("[yuzhang][warning] \(message())")
    }
}

/// 金额呈现的**唯一实现**。
///
/// 为什么要下沉到 Shared：之前 Finance 的引擎们各自写了一份 `minor()`，
/// 结果同一笔钱在 Ask 回答里是「¥28500」（没千分位）、负数是「¥-13500」，
/// 而界面上是「¥28,500」。格式必须只有一处决定——Product 与 Finance 都依赖 Shared，
/// 放在这里两边都能用。
/// 面向用户的**日期文案**（引擎回答里用）。
///
/// 为什么需要：引擎文案里曾直接插值 `Date`，于是 Ask 的证据行变成
/// 「区间：2026-10-01 00:00:00 +0000 起」——机器格式漏到用户眼前。
/// 日期怎么说是产品口径，和金额一样只该有一处决定。
public enum DateText {
    /// 「10月1日」。
    public static func monthDay(_ date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.month, .day], from: date)
        return "\(parts.month ?? 0)月\(parts.day ?? 0)日"
    }

    /// 「2026年10月」。
    public static func yearMonth(_ date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month], from: date)
        return "\(parts.year ?? 0)年\(parts.month ?? 0)月"
    }
}

public enum MoneyText {
    /// 负数符号在 ¥ **之前**（-¥15 而不是 ¥-15）。
    ///
    /// **不许崩**：`minor` 可能来自 OCR/导入/模型输出，`Int64.min` 完全可能出现。
    /// 此前用 `-minor` 取绝对值——`-Int64.min` 在 Swift 里直接 trap（实测信号 5）。
    public static func format(minor: Int64, approximate: Bool = false) -> String {
        if minor < 0 {
            // 用 `magnitude`（UInt64）而不是 `-minor`：后者对 Int64.min 溢出。
            return "-" + format(magnitude: minor.magnitude, approximate: approximate)
        }
        return format(magnitude: UInt64(minor), approximate: approximate)
    }

    private static func format(magnitude: UInt64, approximate: Bool) -> String {
        if approximate {
            let yuan = Double(magnitude) / 100
            guard yuan > 0 else { return "¥0" }
            if yuan >= 100 {
                // 大额：整到百元（既有口径：¥12,062.74 → ¥12,100）
                let rounded = (yuan / 100).rounded() * 100
                return "¥" + groupDigits(UInt64(rounded))
            }
            // 小额：整到**两位有效数字**。
            // 为什么不能用百元尺子：对 ¥49 它会把信息全部抹掉（→ ¥0），
            // 于是画像里出现「固定支出 约 ¥0」——像坏了，而且明显不实。
            // 「禁假精确」要的是别给假精度，不是别给信息。
            let exponent = log10(yuan).rounded(.down)
            let step = pow(10, exponent - 1)
            let roundedYuan = (yuan / step).rounded() * step
            // 交回精确档渲染：有分给分、无分不带小数，避免浮点尾巴（¥49.0000001）。
            // 走 `YuanConversion`：近似档算出的 roundedYuan 理论上安全，
            // 但"理论上安全"正是这个坑每次复发的理由；统一走唯一实现。
            guard let roundedMinor = YuanConversion.minorUnits(fromYuan: roundedYuan),
                  roundedMinor >= 0 else {
                return "¥0"
            }
            return format(minor: roundedMinor)
        }
        let yuan = magnitude / 100
        let cents = magnitude % 100
        if cents != 0 {
            return "¥" + groupDigits(yuan) + "." + String(format: "%02d", cents)
        }
        return "¥" + groupDigits(yuan)
    }

    /// 按「元」（浮点）渲染金额。
    ///
    /// **非法输入不许崩**：`yuan` 是调用方给的 Double，可能来自 OCR/导入/模型输出。
    /// 此前这里直接 `Int64((yuan * 100).rounded())`——`NaN`、`inf` 或 1e26
    /// 都会让进程 trap。无法表示时返回「¥—」（如实说"这个数显示不了"，
    /// 而不是编一个 0 或崩掉）。
    public static func format(yuan: Double, approximate: Bool = false) -> String {
        guard let minor = YuanConversion.minorUnits(fromYuan: yuan) else { return "¥—" }
        return format(minor: minor, approximate: approximate)
    }

    /// 带币种的金额：本位币（CNY）用 ¥（与全 App 一致），其他币种用三位 ISO 代码前缀
    /// （"USD 12.34"）——多币种下符号更容易认错，代码不会。
    /// 参数收 `code: String` 而不是 `CurrencyCode`：Shared 不依赖 Domain（依赖方向不能倒过来）。
    ///
    /// `minorUnitScale` 是该币种的**最小单位指数**（C-35：1 单位 = 10^scale 个最小单位）。
    /// 必须由调用方传入（`CurrencyCode.minorUnitScale`）：此前这里恒按 ×100 渲染，
    /// 于是 150,000 个 JPY 最小单位（= ¥150,000）被显示成「JPY 1,500」——缩小 100 倍。
    /// 与 NL 解析 / CSV 导入用同一套 scale，否则"记进去一个数、显示另一个数"。
    public static func format(minor: Int64, currencyCode: String, minorUnitScale: Int = 2) -> String {
        let code = currencyCode.uppercased()
        // 空码视为本位币（旧数据可能没有币种），不要渲染成 " 12.34"。
        if code.isEmpty || code == "CNY" { return format(minor: minor) }
        let sign = minor < 0 ? "-" : ""
        // 同样用 magnitude 而不是 -minor：Int64.min 取负会 trap。
        let magnitude = minor.magnitude
        let scale = max(0, minorUnitScale)
        var divisor: UInt64 = 1
        for _ in 0..<scale { divisor *= 10 }
        let whole = magnitude / divisor
        let fraction = magnitude % divisor
        if fraction == 0 { return sign + code + " " + groupDigits(whole) }
        // 小数位按 scale 补零（KWD 3 位：1.200 而不是 1.2）。
        var digits = String(fraction)
        if digits.count < scale {
            digits = String(repeating: "0", count: scale - digits.count) + digits
        }
        return sign + code + " " + groupDigits(whole) + "." + digits
    }

    /// 千分位（**手写，不用 NumberFormatter**）。
    ///
    /// 为什么：NumberFormatter 每次实例化都很贵，而金额格式化在列表/搜索里是**每笔都要调用**的。
    /// 实测 2 万笔账的搜索筛选原本要 548ms（几乎是全部时间都耗在反复创建格式化器上），
    /// 输入一个字就卡半秒。手写后是纯字符串操作，没有对象分配。
    static func groupDigits(_ value: Int64) -> String {
        let negative = value < 0
        let body = groupDigits(value.magnitude)
        return (negative ? "-" : "") + body
    }

    /// 无符号版本：`Int64.min` 的幅值超出 Int64 能表示的正数范围，
    /// 用 UInt64 才不会在取负时溢出。
    static func groupDigits(_ value: UInt64) -> String {
        var digits = String(value)
        guard digits.count > 3 else { return digits }
        var grouped = ""
        while digits.count > 3 {
            let split = digits.index(digits.endIndex, offsetBy: -3)
            grouped = "," + digits[split...] + grouped
            digits = String(digits[..<split])
        }
        return digits + grouped
    }

    /// 兼容旧调用（此前是 NumberFormatter 版本，签名保持不变）。
    static func grouped(_ value: Int64) -> String {
        groupDigits(value)
    }
}
