import Foundation
import YuzhangDomain

// **QA 采样器**：灌入一批"看起来像真实使用"的观察，用来检查自进化的展示与判定。
//
// 存在的理由：整套自学习机制依赖**跨天积累**的真实行为，而这在开发阶段拿不到。
// 没有它就只能靠"读代码相信它是对的"——那是最差的验证方式。
//
// ## 两条铁律（否则采样器会变成自欺工具）
//
// 1. **必须能被识别为样本**：`isSample` 会把数据标记出来，
//    界面据此明确显示"这是样本数据"，避免把合成洞见当成真学到的。
//    （回归测试 `testSampleIsDistinguishableFromRealData` 盯着这条。）
// 2. **必须能一键清掉**：样本绝不能污染真实学习。界面提供清除入口。

public enum LearningSampleLoader {
    /// 样本数据的标记：由调用方记在 `UserDefaults` 里，
    /// **不写进事件本身**（那会污染学习口径），而是作为"这批数据从哪来"的注解。
    public static let markerKey = "yuzhang.learning.sampleLoaded"

    /// 灌入一批样本：**先清空**，再写入一个"跨 12 天、三种输入方式"的场景。
    ///
    /// ## 场景与它刻意验证的结论
    ///
    /// 数字是**算过**的，让三个结论在同一份数据上自洽（否则界面会自相矛盾）：
    ///
    /// | 结论 | 数据 | 为什么这样设计 |
    /// | --- | --- | --- |
    /// | 回测「**没看到改进**」 | 语音金额出错 67% → 30%（目标 25%） | 改善明显但**没达标**。如实说"没达标"正是可靠性——不许把进步吹成达标 |
    /// | 挖矿**不再报告**它 | 改动后 30% < 50% 门槛 | "出错已少于不出错"，就不再是弱点。这是正确行为：问题解决了就不该继续报警 |
    /// | 假设里**仍能看到它** | 30% 的残余错误 | 用户要知道"这事还没彻底好"，而不是一片空白 |
    ///
    /// **不能同时**让"洞见仍成立"（需改动后 >50%）与"回测有效"（需 ≤25%）——
    /// 那是自相矛盾的数据。所以样本刻意选"没达标"这一支，
    /// 它同时覆盖了两个更容易写错的代码路径。
    public static func load(
        observer: any LearningObserver,
        now: Date = Date()
    ) async throws {
        try await observer.clearLearningData()
        let day: TimeInterval = 86_400

        // 1) 改动前：语音记金额经常错（12 次里 8 次 = 67%）
        for index in 0..<8 {
            try await observer.recordLearningEvent(event(
                now.addingTimeInterval(-12 * day + Double(index) * 3_600),
                modality: .voice, field: "amount", wrong: true
            ))
        }
        for index in 0..<4 {
            try await observer.recordLearningEvent(event(
                now.addingTimeInterval(-11 * day + Double(index) * 3_600),
                modality: .voice, field: "amount", wrong: false
            ))
        }
        // 打字分类偶尔错（3 次里 1 次）→ 样本不足，只该进"正在攒证据"
        for index in 0..<3 {
            try await observer.recordLearningEvent(event(
                now.addingTimeInterval(-8 * day + Double(index) * 3_600),
                modality: .text, field: "category", wrong: index == 0
            ))
        }

        // 2) 应用一次改动（针对「语音金额」，目标 25%）
        let appliedAt = now.addingTimeInterval(-4 * day)
        try await observer.recordLearningApplication(LearningApplication(
            insightID: "modality.voice.amount",
            appliedAt: appliedAt,
            actionJSON: #"{"action":"adjustRouting","field":"amount","tier":"on-device"}"#,
            target: 0.25,
            measuredField: "amount",
            measuredModality: .voice   // 这条改动只针对语音——回测必须同口径
        ))

        // 3) 改动后：明显改善但**没达标**（10 次里 3 次 = 30%）
        for index in 0..<3 {
            try await observer.recordLearningEvent(event(
                appliedAt.addingTimeInterval(day + Double(index) * 3_600),
                modality: .voice, field: "amount", wrong: true
            ))
        }
        for index in 0..<7 {
            try await observer.recordLearningEvent(event(
                appliedAt.addingTimeInterval(2 * day + Double(index) * 3_600),
                modality: .voice, field: "amount", wrong: false
            ))
        }
        // 拍照记账：全部正确（证明"哪种输入方式更可靠"也能看出来）
        for index in 0..<4 {
            try await observer.recordLearningEvent(event(
                appliedAt.addingTimeInterval(3 * day + Double(index) * 3_600),
                modality: .receipt, field: "amount", wrong: false
            ))
        }
    }

    private static func event(
        _ at: Date, modality: LearningEvent.Modality, field: String, wrong: Bool
    ) -> LearningEvent {
        let before = field == "amount" ? "3500" : "餐饮"
        let after = wrong ? (field == "amount" ? "5300" : "交通") : before
        return LearningEvent(
            occurredAt: at, subject: .utterance,
            changes: [FieldChange(field: field, before: before, after: after, origin: .aiPrediction)],
            provenance: .observation, modality: modality
        )
    }
}
