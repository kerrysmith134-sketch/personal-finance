import Foundation

// 首页「最近上新」卡（2026-10-31）。
// 起因是用户一句话反馈：「新做了这么久，可是我看不出来和之前有任何差别。」
// 复盘属实：连续几轮交付都是地基（告警清零、并发修复、门禁加固），而更早的
// 新能力（智能分类候选、省钱方案、订阅看板）都埋在流程里，没有一个主动亮相。
// 这张卡就是那声亮相：能力上新时把条目摆上首页，看过即隐，不与主流程抢位。

/// 一条上新条目。`id` 稳定不变（已看标记按 id 持久化），`tab` 是建议去的标签页。
public struct ReleaseHighlight: Sendable, Equatable, Identifiable {
    public let id: String
    public let icon: String
    public let title: String
    public let detail: String
    /// 建议前往的标签页索引（0 首页 / 1 账本 / 2 问语账 / 3 我的）；nil = 就在本页试。
    public let tab: Int?

    public init(id: String, icon: String, title: String, detail: String, tab: Int?) {
        self.id = id
        self.icon = icon
        self.title = title
        self.detail = detail
        self.tab = tab
    }
}

public enum ReleaseHighlights {
    /// 目录按“用户最可能先试”排序；上限 6 条——超过就变成公告栏。
    public static let all: [ReleaseHighlight] = [
        ReleaseHighlight(
            id: "smart-category-1", icon: "sparkles",
            title: "记账会猜分类，猜错点一下就学会",
            detail: "确认卡显示「餐饮 87%｜也可能是 交通」，改成哪个，下次同样的店自动选对。",
            tab: 0),
        ReleaseHighlight(
            id: "ask-plans-1", icon: "target",
            title: "问语账能给你省钱方案",
            detail: "说「我想每月省 500」，拿到 A/B 选项和「影响最小」的推荐，不是一句空话。",
            tab: 2),
        ReleaseHighlight(
            id: "profile-savings-1", icon: "checkmark.seal",
            title: "悄悄停掉的订阅，账本会替你证实",
            detail: "「我的 → 语账如何理解我」里有订阅看板：扣款真的消失了，才算「已验证节省」。",
            tab: 3),
        ReleaseHighlight(
            id: "receipt-dual-1", icon: "doc.text.viewfinder",
            title: "小票识别敢自己报把握了",
            detail: "本机识别 + 云端复核两边对上才高置信；对不上会标「请核对」，不替你蒙。",
            tab: 0),
    ]

    /// 过滤已看条目，保持目录顺序（UI 渲染顺序稳定，不随 seen 集合乱跳）。
    public static func unseen(all: [ReleaseHighlight], seen: Set<String>) -> [ReleaseHighlight] {
        all.filter { !seen.contains($0.id) }
    }

    /// 已看 id 列表 → 存储字符串。用 `\u{1F}`（单元分隔符）做界——id 是我们写的常量，
    /// 但防御性地支持任意字符（逗号、空格都不损坏）。
    public static func encodeSeen(_ ids: [String]) -> String {
        ids.joined(separator: "\u{1F}")
    }

    /// 存储字符串 → 已看 id 集合；nil/空串 = 从未看过（不是"全看过"）。
    public static func parseSeen(_ stored: String?) -> Set<String> {
        guard let stored, !stored.isEmpty else { return [] }
        return Set(stored.split(separator: "\u{1F}", omittingEmptySubsequences: true).map(String.init))
    }
}
