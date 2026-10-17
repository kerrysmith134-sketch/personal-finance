import Foundation
import YuzhangDomain
import YuzhangFinance

/// **每周摘要通知的文案**。
///
/// ## 为什么要专门写一个类型
///
/// 本地通知的内容在**排程那一刻就固定了**：周日 20:00 响的那条，
/// 其实是"你上次打开 App 时"的数据。所以文案有一条硬约束——
/// **不许放会在几天内过期的数字**，否则用户周日看到的就是错的
/// （"本周已花 ¥320" 可能只是周二的状态）。
///
/// 所以这里优先挑**长期仍然成立、且能促使行动**的事实：
///   1. 有垫款很久没报（会一直成立，直到报销）；
///   2. 某分类额度已超/将超（成立到月底）；
///   3. 都没有 → 退化为一句中性邀请（不编任何数）。
public enum WeeklySummaryContent {

    public struct Content: Equatable, Sendable {
        public let title: String
        public let body: String

        public init(title: String, body: String) {
            self.title = title
            self.body = body
        }
    }

    /// 中性兜底：不含任何数字，因此**永不过期**。
    public static let generic = Content(
        title: "语账",
        body: "本周财务摘要：打开语账看看这周的钱去了哪"
    )

    /// 由主动提醒生成通知文案。
    ///
    /// - Parameter nudges: `ProactiveNudgeEngine` 的输出（已按严重度排序）
    public static func compose(from nudges: [ProactiveNudge]) -> Content {
        // 优先"垫款没报"：它会一直成立，且是最容易被忘掉的真金白银
        if let stale = nudges.first(where: { $0.kind == .staleReimbursement }) {
            return Content(title: "语账 · 有垫款还没报", body: stale.headline + "。打开看看，或说一句「报销到账」。")
        }
        // 其次"额度撑不到月底"：成立到月底，且直接可行动
        if let budget = nudges.first(where: { $0.kind == .budgetRunningOut }) {
            return Content(title: "语账 · 额度提醒", body: budget.headline + "。打开看看要不要调整。")
        }
        // 分类环比**刻意不用于通知**：它每天都在变，周日看到的多半已经不准
        return generic
    }

    /// 内容是否值得重新排程（避免每次刷新都重排）。
    public static func shouldReschedule(previous: String?, next: String) -> Bool {
        previous != next
    }
}
