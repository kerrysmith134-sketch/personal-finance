import Foundation

/// **不会崩的正则**。
///
/// `try! NSRegularExpression(pattern:)` 在模式写错时**启动即崩**——
/// 而模式是字符串字面量，编译器不会校验。改错一个字符、或有人把
/// 一个用户可配置的字符串传进来，都会变成"打开 App 就闪退"。
///
/// 所以统一走这里：失败返回 nil，调用方把 nil 当作"匹配不到"
/// （**失败即不匹配**，而不是失败即崩溃——数字防火墙这类场景宁可拦下也不放行）。
public enum SafeRegex {
    public static func make(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: options)
    }

    /// 便捷：拿到**必定可用**的正则，否则退化为"永不匹配"的空正则。
    ///
    /// 空模式 `(?!)` 永不可能匹配成功——这正是"失败即不匹配"的语义。
    public static func makeOrNeverMatch(_ pattern: String) -> NSRegularExpression {
        make(pattern) ?? neverMatch
    }

    /// 永不匹配的正则（负向前瞻恒假）。
    public static let neverMatch: NSRegularExpression = {
        // 这个模式是常量且极简，但仍走 `make`：万一日后有人改动，也不会崩。
        if let regex = make("(?!)") { return regex }
        // 理论上到不了这里；真到了就用一个"匹配空串"的安全兜底，
        // 让调用方逻辑正常返回 false，而不是让进程退出。
        return NSRegularExpression()
    }()
}
