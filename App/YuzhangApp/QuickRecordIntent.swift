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

    /// 「还能花多少」的可播报摘要（Siri/快捷指令用）。
    /// 输入装配走 SafeToSpendInputBuilder——与首页卡片同一份实现，不复制公式。
    func safeToSpendSummary() async -> String {
        guard let store = pipeline.ledger as? LedgerStore else {
            return "语账还没准备好，打开 App 一下就好。"
        }
        let transactions = (try? await store.fetchTransactions()) ?? []
        let accounts = (try? await store.fetchAccounts()) ?? []
        let categories = (try? await store.fetchCategories()) ?? []
        let goals = (try? await store.fetchGoals()) ?? []
        let recurring = RecurringEngine.detect(
            transactions: transactions, categories: categories, currency: .cny, reference: Date()
        )
        let incomeModel = IncomeModelEngine.model(transactions: transactions, currency: .cny, reference: Date())
        let buffer = (UserDefaults.standard.object(forKey: "yuzhang.cashBufferMinor") as? Int).map(Int64.init)

        let input = SafeToSpendInputBuilder.build(
            transactions: transactions, accounts: accounts, categories: categories,
            recurring: recurring, incomeModel: incomeModel, goals: goals,
            bufferMinor: buffer, reference: Date(), currency: .cny
        )
        switch SafeToSpendEngine.compute(input) {
        case .exact(let value):
            return "这个月还能放心花约 ¥\(yuanText(value))。"
        case .approximate(let value):
            return "这个月大概还能花 ¥\(yuanText(value))（数据还在积累）。"
        case .insufficientData:
            return "账目还太少，暂时算不出可放心花的额度。先记几笔，我再告诉你。"
        }
    }

    private func yuanText(_ minorUnits: Int64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        formatter.groupingSeparator = ","
        return formatter.string(from: NSNumber(value: Double(minorUnits) / 100)) ?? "0"
    }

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

/// 「还能花多少」——Siri / 快捷指令 / Spotlight 都能问，答案与 App 首页一致。
struct SafeToSpendIntent: AppIntent {
    static var title: LocalizedStringResource { "还能花多少" }
    static var description: IntentDescription {
        IntentDescription("问一下本月还能放心花多少（与首页同一口径）")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let summary = await AppServices.shared.safeToSpendSummary()
        return .result(dialog: IntentDialog(stringLiteral: summary))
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
        AppShortcut(
            intent: SafeToSpendIntent(),
            phrases: [
                "\(.applicationName)还能花多少",
                "这个月还能花多少用\(.applicationName)",
            ],
            shortTitle: "还能花多少",
            systemImageName: "yensign.circle"
        )
    }
}
