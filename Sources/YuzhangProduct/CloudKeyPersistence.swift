import Foundation

/// **云端 API Key 的落盘策略**。
///
/// ## 为什么单独建模
///
/// 此前"系统钥匙串不可用"时的兜底是：**把密钥写进 UserDefaults 明文**。
/// 那与本项目自己的纪律冲突——密钥不该躺在 plist 里（备份可提取、越狱可读）。
/// 而这条降级路径只在少数设备上走到，**平时不会有人发现**。
///
/// 所以把决策抽成纯函数：它可测，且"会不会落明文"这件事有测试钉住——
/// 以后谁想再加一条明文兜底，测试会先拦住他。
public enum CloudKeyPersistence {

    /// 存储结果。
    public enum Outcome: Equatable, Sendable {
        /// 已安全落盘（钥匙串）。
        case storedSecurely
        /// 已从本机清除（用户清空了 Key，或没有 Key）。
        case cleared
        /// **本次会话内存可用，但没落盘**：钥匙串不可用。
        /// 重启后需要用户重新输入——这是**诚实**的代价，换来"明文不落盘"。
        case memoryOnly
    }

    /// 决策：钥匙串写入是否成功 + 用户是否清空了 Key → 该怎么做。
    ///
    /// - Parameters:
    ///   - key: 清洗后的 Key（空 = 用户清空）
    ///   - secureStoreSucceeded: 安全存储写入是否成功
    public static func decide(key: String, secureStoreSucceeded: Bool) -> Outcome {
        if key.isEmpty { return .cleared }
        return secureStoreSucceeded ? .storedSecurely : .memoryOnly
    }

    /// **任何情况下都不许把密钥写进 UserDefaults**。
    ///
    /// 保留这个显式函数是为了让"能落明文"这件事在代码里**无处可写**：
    /// 调用方只能问 `writesPlaintext`，而它对所有 Outcome 都返回 false。
    public static func writesPlaintext(_ outcome: Outcome) -> Bool { false }

    /// 给用户的一句话（**必须说清"没保存"**，否则用户以为存好了、重启后 Key 不见了）。
    public static func notice(for outcome: Outcome) -> String? {
        switch outcome {
        case .memoryOnly:
            return "系统钥匙串暂不可用：密钥**没有保存**（只在本次使用期间有效，重启后需要重新输入）。"
                + "这是为了不让密钥以明文留在本机。"
        case .storedSecurely, .cleared:
            return nil
        }
    }
}
