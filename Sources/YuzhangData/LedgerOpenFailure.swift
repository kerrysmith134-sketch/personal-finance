import Foundation

/// **账本打不开**的类型化原因。
///
/// ## 为什么要类型化
///
/// 此前 `bootstrap` 失败时只存了 `String(describing: error)`，而那个字符串
/// **从来没有被显示过**——用户看到的是一个空白首页，没有任何解释
/// （用户实测反馈："提示已不可用"，但说不出哪里不可用）。
/// 而底层 `DatabaseError` 是 internal 的，App 层没法按类型翻译。
///
/// 所以这里把"打不开"的常见原因收成公开枚举，由 App 层翻成**能据此行动**的话。
public enum LedgerOpenFailure: Error, Equatable, Sendable {
    /// 磁盘满（`database or disk is full`）。
    case diskFull
    /// 数据库版本比当前 App 新（用户装过更新的版本又降级）。
    case versionTooNew
    /// 文件损坏 / 不是合法的数据库。
    case corrupted
    /// 其他（保留原始描述，便于排查）。
    case unknown(String)

    /// 从底层错误描述里归类。
    ///
    /// 用关键词而不是类型：底层 `DatabaseError` 是 internal 的，
    /// 而它携带的 sqlite 消息本身就有明确措辞。
    public static func classify(_ message: String) -> LedgerOpenFailure {
        let lowered = message.lowercased()
        if lowered.contains("disk is full") || lowered.contains("diskfull") || lowered.contains("no space") {
            return .diskFull
        }
        if lowered.contains("newer than") || lowered.contains("version") && lowered.contains("app") {
            return .versionTooNew
        }
        if lowered.contains("not a database")
            || lowered.contains("malformed")
            || lowered.contains("corrupt")
            || lowered.contains("encrypted") {
            return .corrupted
        }
        return .unknown(message)
    }
}
