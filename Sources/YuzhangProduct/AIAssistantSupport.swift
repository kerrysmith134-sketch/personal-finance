import Foundation
import YuzhangAI
import YuzhangFinance
import YuzhangShared

// AI 助手的**可测逻辑**（从 AppModel 下沉的第一梯队，备忘录第 7 项）。
//
// 为什么必须下沉：App target 没有单元测试入口——留在 ViewModel 里的逻辑
// 只能靠真机/模拟器手验。这里全部是纯决策（UserDefaults、JSON、纯函数），
// 不依赖 SwiftUI 与账本写入，库层测试可直接覆盖。
// AppModel 保留的只剩"接线"：调网关、读写 store、刷 UI。

// MARK: - 每日洞察缓存

/// 洞察的持久化（同一天同一账本版本不重复调模型；离线也能看到上次结论）。
/// 键从 AppModel 的 static 搬来——`@MainActor` 类型的 static 也是主线程隔离，
/// `nonisolated` 函数引用它编译不过（这个坑踩过两次）。
public enum DailyInsightCache {
    static let payloadKey = "yuzhang.aiInsight.payload"
    static let cacheKeyKey = "yuzhang.aiInsight.cacheKey"

    public static func persist(
        _ insight: DailyInsight?, key: String, defaults: UserDefaults = .standard
    ) {
        guard let insight, let data = try? JSONEncoder().encode(insight) else {
            defaults.removeObject(forKey: payloadKey)
            defaults.removeObject(forKey: cacheKeyKey)
            return
        }
        defaults.set(data, forKey: payloadKey)
        defaults.set(key, forKey: cacheKeyKey)
    }

    public static func restore(
        defaults: UserDefaults = .standard
    ) -> (insight: DailyInsight?, cacheKey: String?) {
        guard let data = defaults.data(forKey: payloadKey),
              let insight = try? JSONDecoder().decode(DailyInsight.self, from: data) else {
            return (nil, nil)
        }
        return (insight, defaults.string(forKey: cacheKeyKey))
    }

    /// 缓存键里的日期部分（按用户时区切天）。
    public static func dayKey(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

// MARK: - 提议免打扰

/// "不用了"要真的被记住——主动式产品的底线是不反复打扰。
public enum ProposalDisposition {
    static let dismissedKey = "yuzhang.aiProposal.dismissed"
    /// 只保留最近 200 条：免打扰名单不该无限增长（一年也用不完）。
    static let capacity = 200

    public static func isDismissed(_ id: String, defaults: UserDefaults = .standard) -> Bool {
        dismissedIDs(defaults: defaults).contains(id)
    }

    public static func dismissedIDs(defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: dismissedKey) ?? [])
    }

    public static func dismiss(_ id: String, defaults: UserDefaults = .standard) {
        var ids = dismissedIDs(defaults: defaults)
        ids.insert(id)
        // Set 无序 → 截断前要先排序，否则"最新 200 条"每次都可能不一样。
        defaults.set(Array(ids.sorted().suffix(capacity)), forKey: dismissedKey)
    }

    /// 模型不可用时的确定性措辞（保证"能做事"不依赖模型）。
    public static func fallbackMessage(for action: ProposedAction) -> ActionProposalMessage {
        switch action.kind {
        case .reverseDuplicate:
            return ActionProposalMessage(
                proposalID: action.id,
                headline: "「\(action.label)」可能有重复记账",
                detail: "同一金额在很短时间里记了两次。如果是同一笔，冲销后一笔；"
                    + "确实是两笔就点「不用了」，我不会再提。"
            )
        case .recordMissing:
            let amount = MoneyText.format(
                minor: action.amountMinor,
                currencyCode: action.currency.rawValue,
                minorUnitScale: action.currency.minorUnitScale
            )
            return ActionProposalMessage(
                proposalID: action.id,
                headline: "「\(action.label)」这个月好像还没记",
                detail: "预计 \(DateText.monthDay(action.occurredAt)) 该扣 \(amount)，账本里没有这一笔。"
                    + "已经付了就点「补记这笔」；没付或想自己记，点「不用了」。"
            )
        case .classifyUncategorized:
            // 本地不知道目标分类（那是模型的活）——categoryName 留空，
            // 调用方据此跳过：与其摆一个点了没用的按钮，不如这次不提。
            return ActionProposalMessage(
                proposalID: action.id,
                headline: "「\(action.label)」还有支出没分类",
                detail: "这些支出还没归类，归类后报表才能算准。点「去整理」自己选，或先放着。",
                categoryName: nil
            )
        }
    }
}

// MARK: - 智能归类开关

/// 「归类是否生效」的唯一判定：开关 + 一条可用通道。
/// 此前这段逻辑在 AppModel 里写了两次（属性 + 配置写入），口径必须只有一份。
public enum SmartCategorizationGate {
    static let enabledKey = "yuzhang.smartCategorization.enabled"

    /// - Parameters:
    ///   - hasStoredKey: Keychain/转发里是否有可用 Key（调用方查，这里不碰 Keychain）。
    public static func isEnabled(defaults: UserDefaults = .standard, hasStoredKey: Bool) -> Bool {
        // 从未设置过：跟随"是否有 Key"——已配好 Key 的老用户默认享受，
        // 否则等于一次静默降级（他们开启 AI 的意图是明确的）。
        guard defaults.object(forKey: enabledKey) != nil else {
            return hasStoredKey
        }
        return defaults.bool(forKey: enabledKey) && hasStoredKey
    }
}
