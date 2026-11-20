import Foundation

// 通知分型深链（U3，主动式财务秘书的"嘴"）。
// 此前所有通知点击都走同一目的地（周报）——用户实测"点进来什么也不是"。
// 通知 identifier/userInfo 携带 route，点击后跳到与内容对应的页面：
// 说预算的跳预算、说报销的跳报销、说订阅的跳画像。

public enum NotificationRoute: String, Sendable, CaseIterable {
    /// 本周回顾（周报通知）。
    case review
    /// 账本页（现金流/异常日/习惯节奏——明细都在那里）。
    case ledger
    /// 账本页的预算区（预算将超/分类环比）。
    case budget
    /// 首页（待报销卡是一等条目）。
    case home
    /// 画像页（订阅看板/已验证节省）。
    case profile
    /// 财务页（负债还款日等财务全景入口）。
    case finance

    /// userInfo 键。桥（NotificationTapBridge）从通知内容取出后随事件分发。
    public static let userInfoKey = "yuzhang.route"

    /// 从干预 episodeKey 推导落地页。episodeKey 是各引擎的稳定 id
    /// （前缀即来源），未知前缀一律回周报——宁可多给上下文，不给错地方。
    public static func forEpisodeKey(_ episodeKey: String) -> NotificationRoute {
        // `budget-<uuid>` / `budget-over-<uuid>`：预算引擎（BudgetEngine.candidates）
        // 实际产出的键。此前路由表只认 budgetRunningOut → 这两类**超支/将超预算**
        // 的提醒点进去跳周报（"说预算的跳预算"承诺落空；CrossModuleConsistencyTests 扫描发现）。
        if episodeKey.hasPrefix("budgetRunningOut") || episodeKey.hasPrefix("categorySpike")
            || episodeKey.hasPrefix("budget-") {
            return .budget
        }
        if episodeKey.hasPrefix("anomalousDay") || episodeKey.hasPrefix("weekendPattern")
            || episodeKey.hasPrefix("paydayPattern")
            || episodeKey.hasPrefix("buffer-breach") || episodeKey.hasPrefix("income-gap")
            || episodeKey.hasPrefix("plan-drift") {
            return .ledger
        }
        // 执行信封（PRD v3 S2）：决策卡在首页，通知点击必须回首页而不是周报。
        if episodeKey.hasPrefix("action:") {
            return .home
        }
        if episodeKey.hasPrefix("staleReimbursement") || episodeKey.hasPrefix("reimbursement") {
            // 首页「待报销」卡写的是裸 episodeKey "reimbursement"（不是引擎的
            // staleReimbursement:<uuid>）——此前漏了它，通知会误跳周报。
            return .home
        }
        if episodeKey.hasPrefix("verifiedSaving") || episodeKey.hasPrefix("sub-") {
            return .profile
        }
        if episodeKey.hasPrefix("debt-") {
            return .finance
        }
        return .review
    }
}
