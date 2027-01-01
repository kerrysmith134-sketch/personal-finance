import Foundation
import YuzhangDomain

/// 「待核对」动作卡片的内容模型（纯函数，可测；App 的 View 只负责画）。
///
/// 为什么要有这一层：卡片上每一句话都在回答用户的一个问题——
/// "发生了什么 / 我的账可能怎样 / 我现在能做什么"。这些话不能由 View 里散落的
/// 字符串拼接决定（改一处漏一处），也不能由模型生成（它是数据完整性提示，必须确定性）。
public struct ActionReviewCardModel: Equatable, Sendable {
    /// 一句话标题（发生了什么）。
    public let title: String
    /// 动作内容（代理当时想做什么）。
    public let preview: String
    /// 为什么待核对（引擎给的原因：读回异常 / 读回不一致 / 进程中断）。
    public let reason: String
    /// 现在能做什么：带撤销数据才有"撤销"；"核对无误 / 确认未生效"总是有。
    public let canUndo: Bool
    /// 账务提示：带数据说"可回到执行前"，不带只能说"请手动核对"。
    public let guidance: String

    public init(
        title: String, preview: String, reason: String, canUndo: Bool, guidance: String
    ) {
        self.title = title
        self.preview = preview
        self.reason = reason
        self.canUndo = canUndo
        self.guidance = guidance
    }

    /// 只有 `.needsReview` 的信封才需要这张卡；其它状态返回 nil（首页不画）。
    public static func make(from envelope: ActionEnvelope) -> ActionReviewCardModel? {
        guard envelope.needsUserReview else { return nil }
        let interrupted = (envelope.failureReason ?? "").contains("进程退出")
        return ActionReviewCardModel(
            title: interrupted ? "上次有一个动作被打断，结果待核对" : "有一个动作执行了，但结果待核对",
            preview: envelope.previewText,
            reason: envelope.failureReason ?? "结果未知",
            canUndo: envelope.canUndo,
            guidance: envelope.canUndo
                ? "改动可能已经生效。你可以核对后保留，或一键回到执行前。"
                : "改动可能已经生效，但没有撤销数据——请到相关记录里手动核对。"
        )
    }
}
