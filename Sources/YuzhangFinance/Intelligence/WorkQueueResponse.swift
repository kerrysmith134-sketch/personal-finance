import Foundation
import YuzhangDomain

// **"知道了 / 不用了"点了之后该发生什么**。
//
// ## 为什么单独建模
//
// 用户报过一个 bug：*"检测到了报销，但是「知道了」「不用了」点了没反应"*。
// 根因是处理函数第一行有个 `guard let id = interventionIDs[item.episodeKey] else { return }`——
// 而某些条目（例如"待报销"提示）根本没有对应的干预记录，于是**两个按钮都静默无反应**。
//
// 这里把"点击之后应当发生什么"抽成**可测的纯函数**，理由是：
// 这是"越界静默失败"的高发处——用户点了一个按钮、什么都没发生，
// 而他无法知道是**没记上**还是**功能坏了**。所以规则要显式、要能测。

/// 一次回应应当产生的副作用（**不允许为空**）。
public enum WorkQueueResponseAction: Hashable, Sendable {
    /// 把结果回流到干预记录（有对应记录时）。
    case recordOutcome(interventionID: String, outcome: InterventionOutcome)
    /// 从队列里移除（用户明确表过态了）。
    case removeFromQueue(itemID: String)
    /// 应当给一句反馈（没有干预记录可回流时，至少要"说一声"，
    /// 否则用户看到的就是"点了没反应"）。
    case acknowledgeWithoutRecord

    /// 该条目对应的 Episode 推进到终态（用户表态 = 这件事有了结论）。
    ///
    /// 「知道了」是 acknowledged（还在观察），「不用了」是 dismissed（到此为止）。
    /// 放进这个可测的决策里，而不是在 App 层顺手写：Episode 状态是审计事实，
    /// 推错了会让决策透明页显示一个不存在的结论。
    case advanceEpisode(episodeKey: String, toState: EpisodeState)

    /// 这次回应是否**至少做了一件用户能感知的事**。
    ///
    /// 用户能感知 = 队列条目消失（视觉）或出现提示（文字）。
    /// 只有"回流了一条他看不见的记录"不算——那仍然是"点了没反应"。
    public var hasVisibleEffect: Bool {
        switch self {
        case .removeFromQueue, .acknowledgeWithoutRecord: return true
        case .recordOutcome, .advanceEpisode: return false
        }
    }
}

public enum WorkQueueResponder {
    /// 决定这次回应该产生哪些副作用。
    ///
    /// - Parameters:
    ///   - item: 被点击的队列条目
    ///   - interventionID: 该条目对应的干预记录 ID（没有则为 nil）
    ///   - outcome: 用户的表态
    /// - Returns: 副作用列表，**保证非空**。
    public static func actions(
        for itemID: String,
        episodeKey: String,
        interventionID: String?,
        outcome: InterventionOutcome
    ) -> [WorkQueueResponseAction] {
        var actions: [WorkQueueResponseAction] = []
        if let interventionID {
            actions.append(.recordOutcome(interventionID: interventionID, outcome: outcome))
        } else {
            // 没有干预记录可回流（例如"待报销"这类**由账本现算出来**的提醒）。
            // 此时**必须**给一句反馈：静默返回正是当初那个 bug。
            actions.append(.acknowledgeWithoutRecord)
        }
        // 用户已经明确表过态 → 从队列里拿掉。
        // （这一点与 interventionID 无关：不管有没有记录，他都不想再看到它。）
        if outcome == .acted || outcome == .dismissed {
            actions.append(.removeFromQueue(itemID: itemID))
            // 表态即结论：这条 Episode 到此为止。
            // 用了 store 的 rank 语义里最靠后的那两个终态之一（acknowledged 之外只有 dismissed 终态）。
            actions.append(.advanceEpisode(
                episodeKey: episodeKey,
                toState: outcome == .dismissed ? .dismissed : .acknowledged
            ))
        }
        return actions
    }
}

/// 「待报销」这类**由账本现算**的提醒：用户表态之后不该反复出现。
///
/// 为什么必须持久化这个表态：这类提醒**每次刷新时都会被重新计算并插入队列**。
/// 不记住的话，下一次 `refresh()` 就把它插回来——表现就是
/// "我点了「不用了」，它又出现了"，用户会认定按钮没用。
///
/// 但也不能永久静音：**集合一变就该重新提醒**（又垫了一笔新的、或某笔被冲抵了）。
/// 所以用"待报销集合的指纹"而不是一个布尔开关。
public enum ReimbursementCardVisibility {
    /// 待报销集合的指纹：排序后的 ID 串。集合内容一变，指纹就变。
    public static func signature(outstandingIDs: [UUID]) -> String {
        outstandingIDs.map(\.uuidString).sorted().joined(separator: "|")
    }

    /// 这次该不该显示提示。
    ///
    /// - Parameter dismissedSignature: 用户上次表态时的指纹（从未表态则 nil）
    public static func shouldShow(
        outstandingIDs: [UUID], dismissedSignature: String?
    ) -> Bool {
        guard !outstandingIDs.isEmpty else { return false }   // 没有待报销 → 不显示
        return dismissedSignature != signature(outstandingIDs: outstandingIDs)
    }
}
