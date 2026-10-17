import Foundation
import YuzhangDomain

// 「为谁花的」报表的**展示口径**。
//
// 为什么把"怎么显示"也做成可测的纯函数：这条报表最容易犯的错不是算错数，
// 而是**把"各人合计"当成总支出展示**（那是我们明确要避免的错误）。
// 所以"未归属"这一行必须是**构造出来的、常驻的**，而不是"看起来像剩余"的东西——
// 把它放进同一个纯函数里，就有测试盯着它不许消失。

public struct BeneficiaryReportRow: Sendable, Equatable, Identifiable {
    /// `nil` = **未归属**那一行（不是缺失，是常驻的一行）。
    public let tagID: BeneficiaryTagID?
    public let name: String
    public let amountMinor: Int64
    public let count: Int
    public let isUnattributed: Bool

    public var id: String { tagID?.rawValue.uuidString ?? "__unattributed__" }

    public init(tagID: BeneficiaryTagID?, name: String, amountMinor: Int64, count: Int, isUnattributed: Bool) {
        self.tagID = tagID
        self.name = name
        self.amountMinor = amountMinor
        self.count = count
        self.isUnattributed = isUnattributed
    }
}

public enum BeneficiaryReportBuilder {
    /// 未归属行的显示名（只此一处，避免各页写法不同）。
    public static let unattributedName = "未归属"

    /// 构造行：**各标签（按金额降序）+ 常驻的「未归属」行**。
    ///
    /// 三条约定（都有测试盯着）：
    ///   1. 「未归属」**永远在最后一行**，即使它是 0 也保留——
    ///      它消失的那一刻，界面就只能拿"各人合计"冒充总支出；
    ///   2. 没有金额的标签**不显示**（刚建的标签不该以 ¥0 占据视线）；
    ///   3. 排序按金额降序，金额相同按名字稳定排序（否则每次刷新顺序都在跳）。
    public static func rows(for summary: BeneficiarySummary) -> [BeneficiaryReportRow] {
        let tagRows = summary.perTag
            .filter { $0.amountMinor > 0 }
            .sorted { lhs, rhs in
                lhs.amountMinor == rhs.amountMinor ? lhs.tag.name < rhs.tag.name : lhs.amountMinor > rhs.amountMinor
            }
            .map { entry in
                BeneficiaryReportRow(
                    tagID: entry.tag.id, name: entry.tag.name,
                    amountMinor: entry.amountMinor, count: entry.count, isUnattributed: false
                )
            }
        let unattributed = BeneficiaryReportRow(
            tagID: nil, name: unattributedName,
            amountMinor: summary.unattributedMinor, count: summary.unattributedCount,
            isUnattributed: true
        )
        return tagRows + [unattributed]
    }

    /// 报表顶部那句话。**刻意不写"总共花了多少"**——
    /// 那会诱导用户把"各人合计"当总额；总额在首页已经有了，这里回答的是"分给谁了"。
    public static func headline(for summary: BeneficiarySummary) -> String {
        guard !summary.perTag.isEmpty else {
            return "还没有分给谁的花费。说「给儿子买书 68」就会自动记上。"
        }
        let attributed = summary.perTag.reduce(0) { $0 + $1.amountMinor }
        let uncovered = summary.unattributedMinor
        if uncovered == 0 {
            return "每笔都分好了。"
        }
        return "已分给 \(summary.perTag.count) 个人；还有未归属的部分没分给谁（共享开销通常在这里）。"
    }
}
