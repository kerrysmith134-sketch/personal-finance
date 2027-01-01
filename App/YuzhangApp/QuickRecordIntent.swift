import AppIntents
import Foundation
import YuzhangDomain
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
    ///
    /// ## 为什么是 `async` 工厂而不是同步 `init`（本轮修）
    ///
    /// 此前这里写 `try? LedgerStore(path:)`——**同步初始化**，
    /// 而它要在调用方的线程上完成 `sqlite3_open_v2` + PRAGMA + `Migrations.apply`
    /// （实测首装 2.5s 量级）。这条 lazy 属性又从 `@MainActor` 的 Siri 入口触发，
    /// 于是**用户第一次对 Siri 说"记一笔"时主线程会卡住**，
    /// 而表现是"快捷指令没反应"——与"账本打不开"完全无法区分。
    ///
    /// `LedgerStore.open(path:)` 是 `nonisolated async`（actor 的 static 成员），
    /// 不继承调用方 actor → 建库与迁移在**后台线程**跑（已实测，见那里的注释）。
    private var cachedPipeline: RecordPipeline?

    /// 取（必要时构建）管线。**失败返回 nil**，由入口给人话说明。
    func loadPipeline() async -> RecordPipeline? {
        if let cachedPipeline { return cachedPipeline }
        let docs = AppDataDirectory.url
        guard let store = try? await LedgerStore.open(path: docs.appending(path: "yuzhang.sqlite").path) else {
            return nil
        }
        let built = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            // **学习与归属也要接上**：不接的话，这条入口记的账
            // **永远不会被学到、也不会认归属**——而两者都是静默的
            // （没有编译错、没有运行时错，只是"用 Siri 记的账它从来不学"）。
            // 用户最常用的语音入口恰恰就是这条，所以不能漏。
            beneficiaries: store,
            learning: store,
            // 与首页同一条闸门：不能让"同一句话走 Siri 就绕过你的授权设置"
            autonomy: AutonomyGate(levels: UserChosenAutonomyLevels())
        )
        cachedPipeline = built
        return built
    }

    /// 保证"最小可用状态"：预置分类 + 一个默认现金账户。
    ///
    /// 为什么 Siri 这条路也要做：App 首次启动会建这套基础数据，而 Siri 的管线**不建**——
    /// 于是新装用户如果**先用 Siri 记账**（完全可能），`confirm` 会因为"没有账户"直接失败，
    /// 只能被告知"去 App 里加一个账户"。Siri 入口不该有这种死路。
    /// 失败要如实说（不能假装准备好了）。
    func ensureReady() async throws {
        guard let pipeline = await loadPipeline(),
              let store = pipeline.ledger as? LedgerStore else {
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
        guard let pipeline = await loadPipeline(), let store = pipeline.ledger as? LedgerStore else {
            // 打不开≠没记过账：说清是"打不开"，别让用户以为账丢了
            return "暂时读不到你的账本（可能是数据库被更高版本的语账更新过）。打开 App 看一眼更清楚。"
        }
        // **读失败 ≠ 账目少**。此前四个 fetch 都用 `try?` 折叠成 `[]`，
        // 读挂了会走进 `.insufficientData` 分支，于是 Siri 告诉用户"账目还太少，先记几笔"——
        // 把一个故障说成了用户的错觉，用户会真的去补记（并且怀疑自己的账）。
        let transactions: [Transaction]
        let accounts: [Account]
        let categories: [CategoryRecord]
        let goals: [GoalDefinition]
        do {
            transactions = try await store.fetchTransactions()
            accounts = try await store.fetchAccounts()
            categories = try await store.fetchCategories()
            goals = try await store.fetchGoals()
        } catch {
            return "暂时读不到你的账本（\(ErrorCopy.message(for: error))）。打开 App 看一眼更清楚。"
        }
        let recurring = RecurringEngine.detect(
            transactions: transactions, categories: categories, currency: .cny, reference: Date()
        )
        let incomeModel = IncomeModelEngine.model(transactions: transactions, currency: .cny, reference: Date())
        let buffer = (UserDefaults.standard.object(forKey: "yuzhang.cashBufferMinor") as? Int).map(Int64.init)

        // 与 App 同一口径：余额来自账本重放快照，而不是"期初 + 本月净流"。
        // 读不到事件/构建失败 → 快照为 nil → 引擎拒绝给数（宁可不答，也不给错数）。
        var snapshot: FinancialSnapshot?
        do {
            let snapshotEvents = try await store.fetchEvents()
            let snapshotVersion = try await store.currentLedgerVersion()
            let integrity = await store.integrityReport().summary
            snapshot = try FinancialSnapshotBuilder.build(
                accounts: accounts, events: snapshotEvents,
                ledgerVersion: snapshotVersion, integrity: integrity
            )
        } catch {
            // 读不到/建不成 → 快照为 nil → 引擎拒绝给数（宁可不答，也不给错数）——但要留痕。
            YuzhangLog.warning("Siri 快照构建失败（本次不给数）：\(error)")
        }

        // **与 App 同一口径**（C-45/M）：优先用已验证账本视图——Siri 这条路径
        // 也要"账户/交易/事件同源且完整"才发布数字；没有视图就退回带 completeness 的入口
        //（快照会自己标 degraded，引擎只给"约"或拒绝）。
        // **没有干净视图就明说**（C-45）：Siri 这条路径也不拿残缺数据算数字。
        // 少一个分支，也就少一条"看起来能答、其实用了脏数据"的路。
        let view: VerifiedLedgerView
        do {
            guard let loaded = try await store.verifiedLedgerView() else {
                return "你的账本里有没修好的数据，先打开 App 修一下，我才能算清楚。"
            }
            view = loaded
        } catch {
            return "暂时读不到你的账本（\(ErrorCopy.message(for: error))）。打开 App 看一眼更清楚。"
        }
        let input = SafeToSpendInputBuilder.build(
            view: view,
            recurring: recurring, incomeModel: incomeModel, goals: goals,
            bufferMinor: buffer, reference: Date(), currency: .cny,
            snapshot: snapshot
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
        guard let pipeline = await loadPipeline() else {
            return "暂时读不到你的账本，打开 App 看一眼再试。"
        }
        // 首次使用（可能从没打开过 App）：先把基础数据备好，否则"没有账户"会让这次记账失败
        do {
            try await ensureReady()
        } catch {
            return "暂时读不到你的账本（\(ErrorCopy.message(for: error))）。打开 App 看一眼再试。"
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
