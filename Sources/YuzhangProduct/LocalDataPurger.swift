import Foundation

/// 清空数据时**账本之外**还得清掉的东西。
///
/// 为什么单独立一层：隐私政策承诺"你可以删除全部数据"，而"账本删了、别处还有副本"
/// 是这类承诺最常见的失守方式（小票图片、搜索索引、小组件快照、设置里的数字）。
/// 把它做成有端口、有报告、可测的单元，承诺才不是一句散文。
public protocol LocalDataPurging: Sendable {
    /// 清小票图片，返回删掉几个文件。
    func clearReceiptImages() async -> Int
    /// 清系统搜索索引。
    func clearSearchIndex() async
    /// 清小组件快照（一份金额副本）。
    func clearWidgetSnapshot() async
}

/// 清空结果报告：界面照它如实说明清掉了什么。
public struct LocalDataPurgeReport: Equatable, Sendable {
    public let receiptImagesRemoved: Int
    public let searchIndexCleared: Bool
    public let widgetSnapshotCleared: Bool
    public let preferenceKeysCleared: [String]

    public init(
        receiptImagesRemoved: Int, searchIndexCleared: Bool,
        widgetSnapshotCleared: Bool, preferenceKeysCleared: [String]
    ) {
        self.receiptImagesRemoved = receiptImagesRemoved
        self.searchIndexCleared = searchIndexCleared
        self.widgetSnapshotCleared = widgetSnapshotCleared
        self.preferenceKeysCleared = preferenceKeysCleared
    }
}

public enum LocalDataPurger {
    /// 属于「我的数据」的偏好键前缀（清空时要删掉）。
    public static let userDataPrefixes = [
        "yuzhang.cashBufferMinor",   // 用户设的安全底线：是一个真实的金额
        "yuzhang.autonomy.",         // 自主授权档位
        "yuzhang.lastLaunch",        // 运行指标（由账本规模派生）
        "yuzhang.lastRefreshMs",
    ]

    /// **不清**的键：引导完成状态与已接受的条款版本是"界面状态/授权同意"，
    /// 不是用户交给我们保管的数据；清掉它们会让用户莫名其妙重新走一遍引导。
    public static let preservedKeys = [
        "yuzhang.onboarding.done",
    ]

    /// 执行清理。`preferences` 传入以便测试用隔离域。
    public static func purge(
        preferences: UserDefaults = .standard,
        sideChannels: [any LocalDataPurging]
    ) async -> LocalDataPurgeReport {
        var imagesRemoved = 0
        var indexCleared = false
        var snapshotCleared = false
        for channel in sideChannels {
            imagesRemoved += await channel.clearReceiptImages()
            await channel.clearSearchIndex()
            await channel.clearWidgetSnapshot()
            indexCleared = true
            snapshotCleared = true
        }

        var cleared: [String] = []
        for key in preferences.dictionaryRepresentation().keys.sorted() {
            if preservedKeys.contains(key) { continue }
            guard userDataPrefixes.contains(where: { key.hasPrefix($0) }) else { continue }
            preferences.removeObject(forKey: key)
            cleared.append(key)
        }

        return LocalDataPurgeReport(
            receiptImagesRemoved: imagesRemoved,
            searchIndexCleared: indexCleared,
            widgetSnapshotCleared: snapshotCleared,
            preferenceKeysCleared: cleared
        )
    }
}
