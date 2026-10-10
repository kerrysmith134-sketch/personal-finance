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
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            formatter.groupingSeparator = ","
            formatter.minimumFractionDigits = 2
            formatter.maximumFractionDigits = 2
            return "¥" + (formatter.string(from: NSNumber(value: Double(minor) / 100))
                          ?? String(format: "%.2f", Double(minor) / 100))
        }
        return "¥" + grouped(minor / 100)
    }

    public static func format(yuan: Double, approximate: Bool = false) -> String {
        format(minor: Int64((yuan * 100).rounded()), approximate: approximate)
    }

    static func grouped(_ value: Int64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }
}
