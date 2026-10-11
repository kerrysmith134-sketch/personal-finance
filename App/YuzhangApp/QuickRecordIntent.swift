import AppIntents
import Foundation
import YuzhangFinance
import YuzhangProduct
import YuzhangData
import YuzhangShared

// Siri 快捷指令（原 PRD MVP 项回归）："用语账记一笔 咖啡 35"。
// 走独立组合根（AppServices），与主 App 共享同一 SQLite（WAL 多连接安全）。

/// Siri 入口的失败原因（要给用户看得懂的话）。
enum QuickRecordError: LocalizedError {
    case bookUnavailable

    var errorDescription: String? {
        switch self {
        case .bookUnavailable: return "账本暂时打不开（可能是数据库被更高版本的语账更新过）"
        }
    }
}

final class AppServices: @unchecked Sendable {
    static let shared = AppServices()
    private init() {}

    /// 组合根：**不用 `try!`**。
    /// 账本打不开是真实会发生的（数据库版本比 App 新、文件损坏、磁盘满），
    /// 而这是 Siri 的入口——`try!` 会让"问一句还能花多少"直接崩掉，
    /// 用户只会看到「快捷指令没反应」。改成返回 nil，由各入口给出人话说明。
    private(set) lazy var pipeline: RecordPipeline? = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let store = try? LedgerStore(path: docs.appending(path: "yuzhang.sqlite").path) else {
            return nil
        }
        return RecordPipeline(
            ledger: store, merchants: store, categories: store,
            // 与首页同一条闸门：不能让"同一句话走 Siri 就绕过你的授权设置"
            autonomy: AutonomyGate(levels: UserChosenAutonomyLevels())
        )
    }()

    /// 保证"最小可用状态"：预置分类 + 一个默认现金账户。
    ///
    /// 为什么 Siri 这条路也要做：App 首次启动会建这套基础数据，而 Siri 的管线**不建**——
    /// 于是新装用户如果**先用 Siri 记账**（完全可能），`confirm` 会因为"没有账户"直接失败，
    /// 只能被告知"去 App 里加一个账户"。Siri 入口不该有这种死路。
    /// 失败要如实说（不能假装准备好了）。
    func ensureReady() async throws {
        guard let pipeline, let store = pipeline.ledger as? LedgerStore else {
            throw QuickRecordError.bookUnavailable
        }
        try await store.seedDefaultCategories()
        let accounts = try await store.fetchAccounts()
        if accounts.isEmpty {
            _ = try await store.createAccount(
                name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
            )
        }
    }

    /// 「还能花多少」的可播报摘要（Siri/快捷指令用）。
    /// 输入装配走 SafeToSpendInputBuilder——与首页卡片同一份实现，不复制公式。
    func safeToSpendSummary() async -> String {
        guard let pipeline, let store = pipeline.ledger as? LedgerStore else {
            // 打不开≠没记过账：说清是"打不开"，别让用户以为账丢了
            return "暂时读不到你的账本（可能是数据库被更高版本的语账更新过）。打开 App 看一眼更清楚。"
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
        // 金额直接走 MoneyText（自带 ¥）——**调用点不要再补 ¥**。
        // 此前这里写的是 "约 ¥\(yuanText(...))"，而 yuanText 已经返回带 ¥ 的串，
        // Siri 于是念出「约 ¥¥3,000」（首页卡片的同一数字是对的，只是语音里多了一个符号）。
        case .exact(let value):
            return "这个月还能放心花约 \(MoneyText.format(minor: value))。"
        case .approximate(let value):
            return "这个月大概还能花 \(MoneyText.format(minor: value))（数据还在积累）。"
        case .insufficientData:
            return "账目还太少，暂时算不出可放心花的额度。先记几笔，我再告诉你。"
        }
    }

    /// 记录一句话并自动确认（Siri 场景无确认卡片，靠幂等键 + 学习闭环兜底）。
    func quickRecord(_ text: String) async throws -> String {
        guard let pipeline else {
            return "暂时读不到你的账本，打开 App 看一眼再试。"
        }
        // 首次使用（可能从没打开过 App）：先把基础数据备好，否则"没有账户"会让这次记账失败
        do {
            try await ensureReady()
        } catch {
            return "暂时读不到你的账本（\(error.localizedDescription)）。打开 App 看一眼再试。"
        }
        let draft = try await pipeline.draft(from: text)
        let tx = try await pipeline.confirm(draft, rawInput: text, source: .siri)
        let merchant = draft.extraction.merchant ?? "一笔"
        return "\(merchant) \(MoneyText.format(minor: tx.amount.minorUnits))"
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
