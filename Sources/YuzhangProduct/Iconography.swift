import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Product-wide semantic icon vocabulary. Views should reference meaning, not SF Symbol strings.
public enum YZIconName: String, CaseIterable, Sendable {
    case home, ledger, finance, profile
    case agentBrief, ask, delegate, memory
    case propose, approve, execute, verify, undo, failed, expired
    case netWorth, cash, income, expense, transfer, refund, adjustment, debt, credit, goal, recurring
    case evidence, source, calculation, audit
    case local, cloud, sync, backup, restore, privacy, lock
    case healthy, attention, risk, info, neutral, unknown, offline

    public var symbol: String {
        switch self {
        case .home: "house.fill"
        case .ledger: "doc.text"
        case .finance: "chart.pie"
        case .profile: "person.crop.circle"
        case .agentBrief: "waveform"
        case .ask: "bubble.left.and.bubble.right"
        case .delegate: "arrowshape.turn.up.right"
        case .memory: "brain.head.profile"
        case .propose: "doc.badge.plus"
        case .approve: "checkmark.circle"
        case .execute: "play.circle"
        case .verify: "checkmark.shield"
        case .undo: "arrow.uturn.backward"
        case .failed: "xmark.circle"
        case .expired: "clock"
        case .netWorth: "scale.3d"
        case .cash: "wallet.bifold"
        case .income: "arrow.down.left"
        case .expense: "arrow.up.right"
        case .transfer: "arrow.left.arrow.right"
        case .refund: "arrow.uturn.backward.circle"
        case .adjustment: "slider.horizontal.3"
        case .debt: "building.columns"
        case .credit: "creditcard"
        case .goal: "target"
        case .recurring: "calendar.badge.clock"
        case .evidence: "doc.text.magnifyingglass"
        case .source: "link"
        case .calculation: "function"
        case .audit: "list.bullet.rectangle"
        case .local: "iphone"
        case .cloud: "cloud"
        case .sync: "arrow.triangle.2.circlepath"
        case .backup: "externaldrive"
        case .restore: "clock.arrow.circlepath"
        case .privacy: "hand.raised"
        case .lock: "lock"
        case .healthy: "checkmark.seal.fill"
        case .attention: "exclamationmark.triangle.fill"
        case .risk: "exclamationmark.octagon.fill"
        case .info: "info.circle"
        case .neutral: "circle.fill"
        case .unknown: "questionmark.circle"
        case .offline: "wifi.slash"
        }
    }

    /// Stable fallback for older OS releases or unavailable SF Symbols.
    public var fallbackSymbol: String {
        switch self {
        case .home: "house"
        case .ledger: "doc"
        case .finance: "chart.pie"
        case .profile: "person"
        case .agentBrief: "waveform"
        case .ask: "bubble.left"
        case .delegate: "arrowshape.turn.up.right"
        case .memory: "brain"
        case .propose: "doc"
        case .approve: "checkmark.circle"
        case .execute: "play.circle"
        case .verify: "checkmark.shield"
        case .undo: "arrow.uturn.backward"
        case .failed: "xmark.circle"
        case .expired: "clock"
        case .netWorth: "scalemass"
        case .cash: "wallet.pass"
        case .income: "arrow.down.left"
        case .expense: "arrow.up.right"
        case .transfer: "arrow.left.arrow.right"
        case .refund: "arrow.uturn.backward"
        case .adjustment: "slider.horizontal.3"
        case .debt: "building.columns"
        case .credit: "creditcard"
        case .goal: "scope"
        case .recurring: "calendar"
        case .evidence: "doc.text"
        case .source: "link"
        case .calculation: "function"
        case .audit: "list.bullet"
        case .local: "iphone"
        case .cloud: "cloud"
        case .sync: "arrow.triangle.2.circlepath"
        case .backup: "externaldrive"
        case .restore: "clock.arrow.circlepath"
        case .privacy: "hand.raised"
        case .lock: "lock"
        case .healthy: "checkmark.seal"
        case .attention: "exclamationmark.triangle"
        case .risk: "exclamationmark.octagon"
        case .info: "info.circle"
        case .neutral: "circle"
        case .unknown: "questionmark.circle"
        case .offline: "wifi.slash"
        }
    }

    public var accessibilityLabel: String {
        switch self {
        case .home: "首页"
        case .ledger: "账本"
        case .finance: "财务"
        case .profile: "我的"
        case .agentBrief: "代理简报"
        case .ask: "询问语账"
        case .delegate: "委托语账处理"
        case .memory: "财务记忆"
        case .propose: "提出方案"
        case .approve: "批准"
        case .execute: "执行"
        case .verify: "验证"
        case .undo: "撤销"
        case .failed: "执行失败"
        case .expired: "已过期"
        case .netWorth: "净资产"
        case .cash: "现金"
        case .income: "收入"
        case .expense: "支出"
        case .transfer: "转账"
        case .refund: "退款"
        case .adjustment: "余额校准"
        case .debt: "负债"
        case .credit: "信用账户"
        case .goal: "财务目标"
        case .recurring: "周期账单"
        case .evidence: "证据"
        case .source: "来源"
        case .calculation: "计算依据"
        case .audit: "审计记录"
        case .local: "本地数据"
        case .cloud: "云端服务"
        case .sync: "同步"
        case .backup: "备份"
        case .restore: "恢复"
        case .privacy: "隐私"
        case .lock: "锁定"
        case .healthy: "健康"
        case .attention: "需要关注"
        case .risk: "风险"
        case .info: "信息"
        case .neutral: "中性"
        case .unknown: "未知"
        case .offline: "离线"
        }
    }

    /// Resolve the preferred symbol once at render time and never render a blank glyph.
    @MainActor public var resolvedSymbol: String {
        #if os(iOS)
        UIImage(systemName: symbol) == nil ? fallbackSymbol : symbol
        #elseif os(macOS)
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil) == nil ? fallbackSymbol : symbol
        #else
        fallbackSymbol
        #endif
    }
}

/// Standardized icon renderer. Decorative icons are hidden from VoiceOver; meaningful icons
/// expose a localized semantic label. The parent control should still provide its action label.
public struct YZIcon: View {
    public let name: YZIconName
    public let size: CGFloat
    public let tint: Color
    public let decorative: Bool

    public init(
        _ name: YZIconName,
        size: CGFloat = 18,
        tint: Color = .secondary,
        decorative: Bool = false
    ) {
        self.name = name
        self.size = size
        self.tint = tint
        self.decorative = decorative
    }

    public var body: some View {
        Image(systemName: name.resolvedSymbol)
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .accessibilityHidden(decorative)
            .accessibilityLabel(decorative ? "" : name.accessibilityLabel)
    }
}
