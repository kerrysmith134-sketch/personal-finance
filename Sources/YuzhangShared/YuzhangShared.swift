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
