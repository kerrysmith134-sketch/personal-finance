import Foundation
import YuzhangFinance
import YuzhangShared

// 小组件快照：App 把「可放心使用」写到 App Group 容器，小组件只读这一份 JSON。
//
// 为什么只共享快照、不共享数据库：
//   1) 小组件的读时限极短，开 SQLite + 重放账本会超时；快照是 O(1)
//   2) 账本本体不出 App 沙盒（隐私承诺的最小暴露面）
//   3) 快照写失败不影响主链路（小组件显示上次的值或"打开语账"）

struct WidgetSnapshot: Codable, Sendable {
    let safeToSpendText: String
    let monthSpentText: String
    let monthProgressPercent: Int
    let healthText: String
    let updatedAt: Date
    /// 预算偏快/超支的一句话（无则 nil）——小组件上最有行动价值的信息
    let budgetAlert: String?

    static let fileName = "widget-snapshot.json"
}

enum WidgetSnapshotStore {
    static let appGroup = "group.app.yuzhang.shared"

    static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }

    static var fileURL: URL? {
        containerURL?.appending(path: WidgetSnapshot.fileName)
    }

    /// App 侧：刷新/退后台时写快照。
    /// App Group 不可用时（例如未配置签名/未在开发者后台创建该 Group）会跳过并留日志——
    /// 这样小组件显示引导态的同时，问题在日志里可见，而不是"悄悄没有数据"。
    static func write(_ snapshot: WidgetSnapshot) {
        guard let url = fileURL else {
            YuzhangLog.info("App Group 容器不可用（\(appGroup)）——小组件快照未写入")
            return
        }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(snapshot).write(to: url, options: .atomic)
        } catch {
            // 增强能力，失败不影响记账主链路——但要可诊断（别静默成谜）
            YuzhangLog.info("小组件快照写入失败：\(error)")
        }
    }

    /// 小组件侧：读快照（无快照时 nil → 显示引导态）。
    static func read() -> WidgetSnapshot? {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WidgetSnapshot.self, from: data)
    }
}
