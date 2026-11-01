import Foundation

/// 设备区域（U4 币种推荐）：用 `Locale.region` 拿 ISO 3166-1 alpha-2 码，
/// 零权限、同步、立即可用。
///
/// 为什么不用 CoreLocation：位置权限是新的授权门槛，而币种推荐只是**默认值**——
/// 用户每次都能改。为一个"猜"加一个权限弹窗不划算；设备语言/区域已经足够准。
/// 如果用户在日区手机上用人民币付款，手动选即可（这就是"可修改"的意义）。
public enum DeviceRegion {
    /// 当前设备区域码（如 "CN"、"JP"、"US"）。拿不到时返回 nil（调用方回落默认）。
    public static var currentRegionCode: String? {
        Locale.current.region?.identifier
    }
}
