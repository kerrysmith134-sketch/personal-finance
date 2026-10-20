import Foundation

/// QA/截图开关的**唯一读取口**。
///
/// 为什么必须收口到一处：全项目曾有 20+ 个 `yuzhang.debug*` 键被各处直接读
/// `UserDefaults.standard`，且**无条件编译进 Release 包**。其中 `yuzhang.debugPro`
/// 能让 `effectiveEntitlement` 直接返回 Pro（绕过 StoreKit 的订阅旁路），
/// 另有两个钩子会从任意路径读写文件——这正是 App Store 审核 2.3.1
/// （隐藏/未文档化功能）要抓的形态，也是一条真实的收入漏洞。
///
/// 纪律（由 `SourceHygieneTests.testDebugFlagsAreReadNowhereElse` 静态门禁钉住）：
///   1. **任何** `yuzhang.debug*` 键的读取都必须走这里，不许再出现
///      `UserDefaults.standard.xxx(forKey: "yuzhang.debug…")` 的散读；
///   2. Release 构建里这里**恒为空/false**——开关在发布包里物理上不存在，
///      不依赖"上架前记得把它关掉"这种人工记忆（那正是曾经唯一的防线）。
public enum DebugFlags {
    /// Release 恒为 false；Debug 构建读真实偏好设置。
    public static func bool(_ key: String) -> Bool {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: key)
        #else
        return false
        #endif
    }

    /// Release 恒为 nil。
    public static func string(_ key: String) -> String? {
        #if DEBUG
        return UserDefaults.standard.string(forKey: key)
        #else
        return nil
        #endif
    }

    /// Release 恒为 nil。
    public static func int(_ key: String) -> Int? {
        #if DEBUG
        return UserDefaults.standard.object(forKey: key) as? Int
        #else
        return nil
        #endif
    }

    /// Debug 构建里清掉某个开关（QA 自清理用）；Release 是空操作。
    public static func remove(_ key: String) {
        #if DEBUG
        UserDefaults.standard.removeObject(forKey: key)
        #endif
    }

    /// 是否处于 Debug 构建（个别"只为 QA 存在"的代码路径用它整段跳过编译）。
    public static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }
}
