import Foundation

/// **账本打不开时，对用户说什么**。
///
/// 判据：这句话要让人知道**能不能修、怎么修**。
/// 而此前 App 什么都没说——用户看到空白首页，只能得出"这 App 坏了"。
public enum BootstrapFailureCopy {

    public struct Copy: Equatable, Sendable {
        public let headline: String
        public let detail: String
        /// 是否值得重试（磁盘满/暂时打不开 → 值得；版本过新 → 重试没用）。
        public let isRetryable: Bool
    }

    /// - Parameters:
    ///   - failure: 存储层抛出的类型化原因（未知则传 nil，只有原始描述）
    ///   - rawDescription: 原始描述（作为诊断信息附在 detail 里，**不替代人话**）
    public static func copy(
        failure: LedgerOpenFailureKind?, rawDescription: String
    ) -> Copy {
        switch failure {
        case .diskFull:
            return Copy(
                headline: "手机存储空间不足，账本打不开",
                detail: "清出一些空间后再试。你的账目没有被删除——只是现在写不进去。",
                isRetryable: true
            )
        case .versionTooNew:
            return Copy(
                headline: "这个账本是更新版本的语账创建的",
                detail: "请到 App Store 更新到最新版本再打开。**不要**删 App——删了账目会一起没掉。",
                isRetryable: false
            )
        case .corrupted:
            return Copy(
                headline: "账本文件损坏了",
                detail: "如果你有 JSON 备份，可以在「我的 · 从备份恢复」里恢复。"
                    + "没有备份的话，请联系我们，不要先删 App。",
                isRetryable: false
            )
        case .unknown:
            return Copy(
                headline: "账本暂时打不开",
                detail: "可以先重试一次；如果一直不行，把下面这行信息发给我们：\(rawDescription)",
                isRetryable: true
            )
        case nil:
            return Copy(
                headline: "账本暂时打不开",
                detail: "可以先重试一次；如果一直不行，把下面这行信息发给我们：\(rawDescription)",
                isRetryable: true
            )
        }
    }
}

/// App 层可见的失败原因镜像（避免 Product 依赖 Data）。
///
/// 为什么不在 Product 里直接用 `LedgerOpenFailure`：分层方向是
/// `Product → Data` 不允许（Product 不依赖 Data）。
public enum LedgerOpenFailureKind: Equatable, Sendable {
    case diskFull
    case versionTooNew
    case corrupted
    case unknown
}
