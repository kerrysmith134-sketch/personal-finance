import AppIntents
import Foundation
import YuzhangFinance
import YuzhangData
import YuzhangShared

// Siri 快捷指令（原 PRD MVP 项回归）："用语账记一笔 咖啡 35"。
// 走独立组合根（AppServices），与主 App 共享同一 SQLite（WAL 多连接安全）。

final class AppServices: @unchecked Sendable {
    static let shared = AppServices()
    private init() {}

    private(set) lazy var pipeline: RecordPipeline = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // 构造失败属于致命环境问题（磁盘不可写），App 组合根选择 fatalError 语义由调用方兜底
        let store = try! LedgerStore(path: docs.appending(path: "yuzhang.sqlite").path)
        return RecordPipeline(ledger: store, merchants: store, categories: store)
    }()

    /// 记录一句话并自动确认（Siri 场景无确认卡片，靠幂等键 + 学习闭环兜底）。
    func quickRecord(_ text: String) async throws -> String {
        let draft = try await pipeline.draft(from: text)
        let tx = try await pipeline.confirm(draft, rawInput: text, source: .siri)
        let merchant = draft.extraction.merchant ?? "一笔"
        let amount = Double(tx.amount.minorUnits) / 100
        return String(format: "%@ ¥%.2f", merchant, amount)
    }
}

struct QuickRecordIntent: AppIntent {
    static var title: LocalizedStringResource { "记一笔" }
    static var description: IntentDescription { IntentDescription("说一句话，直接记账（例：咖啡 35）") }

    @Parameter(title: "内容", requestValueDialog: "想记哪一笔？")
    var content: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let summary = try await AppServices.shared.quickRecord(content)
        return .result(dialog: IntentDialog(stringLiteral: "记好了：\(summary)"))
    }
}

struct YuzhangShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: QuickRecordIntent(),
            phrases: ["用\(.applicationName)记一笔", "\(.applicationName) 记一笔"],
            shortTitle: "记一笔",
            systemImageName: "mic.circle"
        )
    }
}
