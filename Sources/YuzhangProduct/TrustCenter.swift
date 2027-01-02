import Foundation

// UX 重构（docs/47 §6）：把「我的」从设置大杂烩改造成 **Trust & Control Center**——
// 用户控制代理的控制中心。这里只放**分组与归属的纯定义**（可单测）：
// 界面按 `orderedGroups` 渲染组头，按 `sections(in:)` 排列每组的入口。
// 旧的设置项本身（账号/计划/画像/授权/审计/隐私）全部保留，只是重新归组、去并列堆叠。

public enum TrustCenterGroup: String, CaseIterable, Sendable {
    case knows       // What it knows
    case canDo       // What it can do
    case did         // What it did
    case reliable    // How reliable it is
    case ledger      // Ledger & plans（账本管理：账户/计划/安全底线/账单准备）
    case dataPrivacy // Data & privacy

    public var title: String {
        switch self {
        case .knows: return "语账知道什么"
        case .canDo: return "它能做什么"
        case .did: return "它做过什么"
        case .reliable: return "它有多可靠"
        case .ledger: return "账本与计划"
        case .dataPrivacy: return "数据与隐私"
        }
    }

    /// 组头的一句人话说明（让每个组回答"为什么这些放一起"）。
    public var caption: String {
        switch self {
        case .knows: return "画像、记忆与分类习惯——每条都能看来源、纠正或收回"
        case .canDo: return "自主授权档位：哪些事它可以直接做，哪些必须先问你"
        case .did: return "代理动作时间线：意图、证据、执行、读回验证与撤销"
        case .reliable: return "数据质量、代理成功率、预测校准与最近故障"
        case .ledger: return "账户、重复计划、安全底线与账单准备"
        case .dataPrivacy: return "本地存储、云端请求、备份导出与数据删除边界"
        }
    }
}

public enum TrustCenterSectionID: String, CaseIterable, Sendable {
    case profile, categories, learned, beneficiary, selfEvolution, firewall, education
    case autonomy, autonomySuggestions
    case actionTimeline
    case trustPanels, aiRuns, journey
    case accounts, plans, buffer, billNegotiation
    case cloudAI, notification, data, subscription, about, danger

    public var group: TrustCenterGroup {
        switch self {
        case .profile, .categories, .learned, .beneficiary, .selfEvolution, .firewall, .education:
            return .knows
        case .autonomy, .autonomySuggestions:
            return .canDo
        case .actionTimeline:
            return .did
        case .trustPanels, .aiRuns, .journey:
            return .reliable
        case .accounts, .plans, .buffer, .billNegotiation:
            return .ledger
        case .cloudAI, .notification, .data, .subscription, .about, .danger:
            return .dataPrivacy
        }
    }
}

public enum TrustCenterLayout {
    /// 组的展示顺序：知道 → 能做 → 做过 → 可靠 → 账本 → 数据隐私。
    public static let orderedGroups: [TrustCenterGroup] = [.knows, .canDo, .did, .reliable, .ledger, .dataPrivacy]

    /// 某组里的入口（按注册顺序）。
    public static func sections(in group: TrustCenterGroup) -> [TrustCenterSectionID] {
        TrustCenterSectionID.allCases.filter { $0.group == group }
    }
}
