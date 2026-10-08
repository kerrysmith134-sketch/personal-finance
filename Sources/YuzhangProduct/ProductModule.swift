import Foundation

// Product 包：SwiftUI 视图层（Home / Ledger / Ask / Me 四 Tab，冻结不加第五个）。
// iOS App target 在 Xcode 工程中创建；本包当前仅承载跨平台可编译的产品层类型。
// View 禁止直接接触 Finance/AI/Data 类型（INV-04），一律经 Financial API / ViewModelState。

public enum AppTab: String, CaseIterable, Sendable {
    case home
    case ledger
    case ask
    case me
}

/// 记账目标：输入→解析→Draft→确认→入账 < 10 秒（docs/05 §2）。
public enum PerformanceBudget {
    public static let recordFlowSeconds: TimeInterval = 10
    public static let voiceToCardSeconds: TimeInterval = 1.5
    public static let localParseMilliseconds: Int = 500
    public static let coldStartSeconds: TimeInterval = 60 - 53 // Time to Financial Value < 60s
}
