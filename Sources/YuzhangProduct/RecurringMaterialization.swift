import Foundation
import YuzhangDomain
import YuzhangFinance

// **重复计划物化**：把到期期次变成"待确认的草稿"。
//
// ## 为什么抽出来
//
// 这段此前住在 `AppModel.materializeRecurringPlans` 里，**测不到**——
// 而它历史上出过两个真问题：
//   1. **归属静默丢失**：生成路径不走 `draft()`（金额/分类/账户都来自计划），
//      不显式继承的话第二期开始就没有标签（"每月给儿子的学费"年底少算 11 个月）；
//   2. 期次记录的失败会被忽略，于是"这一期没记上"→ 下次启动**又生成一次**，
//      用户看到的是"它反复出现"。
//
// 抽成纯函数之后，这两条契约都有测试守着。

public enum RecurringMaterialization {

    /// 一个到期期次要落成的草稿（含它对应用户可见的全部文本）。
    ///
    /// 单独一个结构体而不是直接 `PendingDraft`：这样"文本怎么拼"
    /// 也能被断言（用户要能看懂这笔是哪来的）。
    public struct DraftSpec: Hashable, Sendable {
        public let planID: RecurringPlanID
        public let periodKey: String
        public let draft: TransactionDraft
        public let raw: String
    }

    /// 把到期期次变成草稿，**跳过队列里已有的同一期**（避免界面重复）。
    ///
    /// - Parameter queuedPeriodKeys: 当前队列里已有的期次键
    public static func draftSpecs(
        for occurrences: [RecurringOccurrence],
        plans: [RecurringPlan],
        queuedPeriodKeys: Set<String>
    ) -> [DraftSpec] {
        occurrences.compactMap { occurrence in
            // 已经在队列里（同一期）就跳过，避免界面重复
            guard !queuedPeriodKeys.contains(occurrence.periodKey) else { return nil }
            let plan = plans.first { $0.id == occurrence.planID }

            var extraction = TransactionExtraction()
            extraction.merchant = occurrence.name
            extraction.amount = MoneyCandidate(
                minorUnits: occurrence.amountMinor, currency: occurrence.currency,
                confidence: FieldConfidence(1)
            )
            var draft = TransactionDraft(
                extraction: extraction,
                resolvedAmount: Money(unchecked: occurrence.amountMinor, currency: occurrence.currency),
                resolvedDate: occurrence.dueDate,
                resolvedAccountID: occurrence.accountID,
                resolvedCategoryID: occurrence.categoryID,
                type: .expense
            )
            // 生成的这笔不是转账；显式清掉，免得继承到不该有的目的账户
            draft.resolvedDestinationAccountID = nil
            // **继承计划上的归属**（第 1 条契约）
            draft.beneficiaryTagID = plan?.beneficiaryTagID

            return DraftSpec(
                planID: occurrence.planID,
                periodKey: occurrence.periodKey,
                draft: draft,
                raw: "\(occurrence.name) \(formatYuan(occurrence.amountMinor))（按\(plan?.cadence.summary ?? "计划")自动生成）"
            )
        }
    }

    /// 把草稿规格变成队列条目。
    public static func entries(from specs: [DraftSpec]) -> [RecordFlow.PendingDraft] {
        specs.map { spec in
            RecordFlow.PendingDraft(
                draft: spec.draft, raw: spec.raw, source: .recurring,
                recurringPlanID: spec.planID, periodKey: spec.periodKey
            )
        }
    }

    /// 期次落库失败时给用户的一句话。
    ///
    /// **必须说**：这一期没记上，下次启动会**又生成一次**草稿，
    /// 而用户会把"同一笔反复出现"理解成"这 App 有毛病"。
    public static func occurrenceFailureNotice(planID: RecurringPlanID, error: Error) -> String {
        "重复计划「\(planID.rawValue.prefix(8))…」这一期没记上，"
            + "下次可能再提示一次：\(error.localizedDescription)"
    }

    /// 金额的中文书写（`4800` → `4800`，`128.6` → `128.6`）。
    ///
    /// 抽出来是为了**可测**：金额显示错了会直接误导用户核对。
    public static func formatYuan(_ minorUnits: Int64) -> String {
        let yuan = Double(minorUnits) / 100
        if yuan == yuan.rounded() { return String(Int64(yuan)) }
        return String(format: "%.2f", yuan)
    }
}
