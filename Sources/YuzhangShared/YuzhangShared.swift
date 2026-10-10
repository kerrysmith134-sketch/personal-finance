import Foundation
import os

// 共享基础工具。保持极薄：日志、时间源（INV-17：时间必须可 Replay，
// 业务代码禁止裸调 Date()，一律经 Clock 注入）。

public protocol YuzhangClock: Sendable {
    func now() -> Date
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
        print("[yuzhang][info] \(message())")
    }
}

/// 金额呈现的**唯一实现**。
///
/// 为什么要下沉到 Shared：之前 Finance 的引擎们各自写了一份 `minor()`，
/// 结果同一笔钱在 Ask 回答里是「¥28500」（没千分位）、负数是「¥-13500」，
/// 而界面上是「¥28,500」。格式必须只有一处决定——Product 与 Finance 都依赖 Shared，
/// 放在这里两边都能用。
public enum MoneyText {
    /// 负数符号在 ¥ **之前**（-¥15 而不是 ¥-15）。
    public static func format(minor: Int64, approximate: Bool = false) -> String {
        if minor < 0 { return "-" + format(minor: -minor, approximate: approximate) }
        if approximate {
            let yuan = Double(minor) / 100
            let rounded = (yuan / 100).rounded() * 100
            return "¥" + grouped(Int64(rounded))
        }
        if minor % 100 != 0 {
            let yuan = minor / 100
            let cents = minor % 100
            return "¥" + groupDigits(yuan) + "." + String(format: "%02d", cents)
        }
        return "¥" + groupDigits(minor / 100)
    }

    public static func format(yuan: Double, approximate: Bool = false) -> String {
        format(minor: Int64((yuan * 100).rounded()), approximate: approximate)
    }

    /// 带币种的金额：本位币（CNY）用 ¥（与全 App 一致），其他币种用三位 ISO 代码前缀
    /// （"USD 12.34"）——多币种下符号更容易认错，代码不会。
    /// 参数收 `code: String` 而不是 `CurrencyCode`：Shared 不依赖 Domain（依赖方向不能倒过来）。
    public static func format(minor: Int64, currencyCode: String) -> String {
        let code = currencyCode.uppercased()
        // 空码视为本位币（旧数据可能没有币种），不要渲染成 " 12.34"。
        if code.isEmpty || code == "CNY" { return format(minor: minor) }
        let sign = minor < 0 ? "-" : ""
        let magnitude = format(minor: minor < 0 ? -minor : minor)
        return sign + code + " " + magnitude.dropFirst()   // 去掉 ¥，换成币种代码
    }

    /// 千分位（**手写，不用 NumberFormatter**）。
    ///
    /// 为什么：NumberFormatter 每次实例化都很贵，而金额格式化在列表/搜索里是**每笔都要调用**的。
    /// 实测 2 万笔账的搜索筛选原本要 548ms（几乎是全部时间都耗在反复创建格式化器上），
    /// 输入一个字就卡半秒。手写后是纯字符串操作，没有对象分配。
    static func groupDigits(_ value: Int64) -> String {
        let negative = value < 0
        var digits = String(negative ? -value : value)
        guard digits.count > 3 else { return (negative ? "-" : "") + digits }
        var grouped = ""
        while digits.count > 3 {
            let split = digits.index(digits.endIndex, offsetBy: -3)
            grouped = "," + digits[split...] + grouped
            digits = String(digits[..<split])
        }
        return (negative ? "-" : "") + digits + grouped
    }

    /// 兼容旧调用（此前是 NumberFormatter 版本，签名保持不变）。
    static func grouped(_ value: Int64) -> String {
        groupDigits(value)
    }
}
