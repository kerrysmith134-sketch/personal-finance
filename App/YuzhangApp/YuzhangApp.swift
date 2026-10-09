import SwiftUI
import os
#if os(iOS)
import UIKit
#endif
import YuzhangShared
import YuzhangDomain
import YuzhangFinance
import YuzhangAI
import YuzhangData
import YuzhangProduct

// 语帐 App 壳：组装依赖图（组合根）并承载根视图。
// 业务逻辑全部在包内；这里只做构造与注入（Product 层经 FinancialAPI 访问内核，INV-04）。

/// 启动性能观测（PRD §13.2 冷启动 <1.5s 的可测点；os.Logger 可被 Instruments 与 log show 读取）。
enum LaunchMetrics {
    static let processStart = Date()
    private static let logger = Logger(subsystem: "app.yuzhang", category: "launch")

    static func mark(_ label: String) {
        let ms = Int(Date().timeIntervalSince(processStart) * 1000)
        logger.info("[launch] \(label, privacy: .public) +\(ms, privacy: .public)ms")
    }
}

@main
struct YuzhangApp: App {
    @State private var model = AppModel()

    init() {
        LaunchMetrics.mark("app-init")
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .task { await model.bootstrap() }
        }
    }
}

@Observable
final class AppModel {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone.current
        return c
    }()
    private var store: LedgerStore?
    private var api: FinancialAPI?
    private var pipeline: RecordPipeline?
    private let clock = SystemClock()
    private let timeZone = TimeZone.current

    // 云端 AI 设置（「不冻结」层：Provider 可换；Key 存 UserDefaults 属骨架级，正式版迁移 Keychain）
    var cloudAIEnabled: Bool = UserDefaults.standard.bool(forKey: "yuzhang.cloudAI.enabled")
    var cloudAPIKey: String = UserDefaults.standard.string(forKey: "yuzhang.cloudAI.key") ?? ""
    var cloudBaseURL: String = UserDefaults.standard.string(forKey: "yuzhang.cloudAI.baseURL") ?? "https://api.deepseek.com/v1"
    var cloudModel: String = UserDefaults.standard.string(forKey: "yuzhang.cloudAI.model") ?? "deepseek-chat"


    var session = RecordSession()
    private(set) var homeState: HomeState?
    private(set) var accounts: [Account] = []
    private(set) var transactions: [YuzhangDomain.Transaction] = []
    private(set) var categories: [CategoryRecord] = []
    var askInput: String = ""
    private(set) var lastAnswer: FinancialAnswer?
    private(set) var bootstrapError: String?
    private(set) var ledgerVersion: Int64 = 0
    private(set) var csvExport: String?
    var importMessage: String?
    private(set) var recentAIRuns: [AIRun] = []
    private(set) var onboardingDone: Bool = UserDefaults.standard.bool(forKey: "yuzhang.onboarding.done")
    private(set) var weeklyPushEnabled: Bool = UserDefaults.standard.bool(forKey: "yuzhang.weeklyPush.enabled")
    private(set) var evidenceTransactions: [YuzhangDomain.Transaction] = []
    var evidenceTitle: String?

    @MainActor
    func completeOnboarding() {
        UserDefaults.standard.set(true, forKey: "yuzhang.onboarding.done")
        onboardingDone = true
    }

    /// 开启每周摘要推送（首次前弹权限；CocoaPods 无）。每周日 20:00。
    @MainActor
    func enableWeeklyPushFromOnboarding() async {
        let port = UserNotificationReminderPort()
        let nextSunday20 = Self.nextWeekday(1, hour: 20)
        if (try? await port.schedule(title: "本周财务摘要：打开语帐看看这周的钱去了哪", at: nextSunday20)) != nil {
            UserDefaults.standard.set(true, forKey: "yuzhang.weeklyPush.enabled")
            weeklyPushEnabled = true
        }
    }

    static func nextWeekday(_ weekday: Int, hour: Int) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        var comps = DateComponents()
        comps.weekday = weekday
        comps.hour = hour
        comps.minute = 0
        return cal.nextDate(after: Date(), matching: comps, matchingPolicy: .nextTime) ?? Date().addingTimeInterval(7 * 86_400)
    }

    /// Evidence 下钻：加载分类交易 + sheet 标题。
    @MainActor
    func loadEvidence(categoryName: String) async {
        evidenceTitle = categoryName
        evidenceTransactions = await transactions(categoryName: categoryName)
    }
    /// Evidence 下钻：按分类名过滤的交易（Ask 页点击证据行触发）。
    @MainActor
    func deleteCategory(_ category: CategoryRecord) async {
        guard let store else { return }
        try? await store.deleteCategory(category.id)
        await refresh()
    }

    @MainActor
    func setDefaultAccount(_ account: Account) async {
        guard let store else { return }
        try? await store.setDefaultAccount(account.id)
        await refresh()
    }

    @MainActor
    func renameCategory(_ category: CategoryRecord, to newName: String) async {
        guard let store else { return }
        try? await store.renameCategory(category.id, to: newName)
        await refresh()
    }

    @MainActor
    func renameAccount(_ account: Account, to newName: String) async {
        guard let store else { return }
        try? await store.renameAccount(account.id, to: newName)
        await refresh()
    }

    @MainActor
    func loadAIRuns() async {
        guard let store else { return }
        recentAIRuns = (try? await store.fetchRecentAIRuns(limit: 10)) ?? []
    }

    var detailTransaction: YuzhangDomain.Transaction?

    /// 单笔编辑（分类/备注）：金额不可改（改金额 = 删除重记，保不变量）。
    @MainActor
    func updateTransactionMetadata(_ tx: YuzhangDomain.Transaction, categoryID: CategoryID?, note: String?) async {
        guard let store else { return }
        try? await store.updateTransactionMetadata(tx.id, categoryID: categoryID, note: note)
        detailTransaction = nil
        await refresh()
    }

    /// 证据下钻：某分类本月交易。
    @MainActor
    func transactions(categoryName: String) async -> [YuzhangDomain.Transaction] {
        guard let store else { return [] }
        var result: [YuzhangDomain.Transaction] = []
        for tx in transactions {
            guard let cid = tx.categoryID else { continue }
            if let name = try? await store.findCategoryName(cid), name == categoryName {
                result.append(tx)
            }
        }
        return result
    }
    private(set) var autonomySummary: [(String, String)] = [
        ("分类", "自动"), ("提醒", "自动"), ("洞察", "自动"),
        ("记账确认", "需确认"), ("转账", "需确认"),
    ]

    @MainActor
    func bootstrap() async {
        guard store == nil else { return }
        do {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let store = try LedgerStore(path: docs.appending(path: "yuzhang.sqlite").path)
            self.store = store
            LaunchMetrics.mark("store-open")
            try await store.seedDefaultCategories()
            LaunchMetrics.mark("categories-seeded")

            // 冷启动只问主币种一个问题的第一版：若无账户，自动建默认账户（人民币现金）
            if try await store.fetchAccounts().isEmpty {
                _ = try await store.createAccount(
                    name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
                )
            }
            let clock = self.clock
            let timeZone = self.timeZone
            let fx = CachedFXProvider()
            fx.setFetcher { from, to in
                // frankfurter.app（欧洲央行免费汇率，无 Key）：/latest?from=JPY&to=CNY
                guard var comps = URLComponents(string: "https://api.frankfurter.app/latest") else { return nil }
                comps.queryItems = [URLQueryItem(name: "from", value: from.rawValue), URLQueryItem(name: "to", value: to.rawValue)]
                guard let url = comps.url,
                      let (data, resp) = try? await URLSession.shared.data(from: url),
                      (resp as? HTTPURLResponse)?.statusCode == 200,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rates = json["rates"] as? [String: Double],
                      let rate = rates[to.rawValue] else { return nil }
                return Decimal(rate)
            }
            let pipeline = RecordPipeline(
                ledger: store, merchants: store, categories: store,
                clock: clock, timeZone: timeZone, fx: fx
            )
            self.pipeline = pipeline
            LaunchMetrics.mark("pipeline-ready")
            self.api = FinancialAPI(
                pipeline: pipeline,
                agent: TransactionAgent(gateway: buildCloudGateway(), onDeviceGateway: FoundationModelsProvider()),
                clock: clock, timeZone: timeZone
            )
            _ = UserNotificationReminderPort() // 提醒调度端口（ActionKernel 接线 Phase 5d）
            LaunchMetrics.mark("bootstrap-done")
            await refresh()
            LaunchMetrics.mark("refresh-done")
        } catch {
            bootstrapError = String(describing: error)
        }
    }

    /// 云端 AI（用户开启后）：RecordingGateway 装饰器把每次调用落 ai_runs 审计链。
    private func buildCloudGateway() -> (any LLMGateway)? {
        guard cloudAIEnabled, !cloudAPIKey.isEmpty, let url = URL(string: cloudBaseURL), let store else { return nil }
        let provider = OpenAICompatibleProvider(config: OpenAICompatibleConfig(
            baseURL: url, apiKey: cloudAPIKey, model: cloudModel
        ))
        return RecordingLLMGateway(inner: provider, recorder: store)
    }

    /// 保存云端 AI 设置并热重建 agent（无需重启）。
    @MainActor
    func saveCloudSettings() async {
        UserDefaults.standard.set(cloudAIEnabled, forKey: "yuzhang.cloudAI.enabled")
        UserDefaults.standard.set(cloudAPIKey, forKey: "yuzhang.cloudAI.key")
        UserDefaults.standard.set(cloudBaseURL, forKey: "yuzhang.cloudAI.baseURL")
        UserDefaults.standard.set(cloudModel, forKey: "yuzhang.cloudAI.model")
        guard let pipeline else { return }
        api = FinancialAPI(
            pipeline: pipeline,
            agent: TransactionAgent(gateway: buildCloudGateway(), onDeviceGateway: FoundationModelsProvider()),
            clock: clock, timeZone: timeZone
        )
    }

    @MainActor
    func refresh() async {
        guard let store, let api else { return }
        accounts = (try? await store.fetchAccounts()) ?? []
        transactions = (try? await store.fetchTransactions()) ?? []
        categories = (try? await store.fetchCategories()) ?? []
        let version = (try? await store.currentLedgerVersion()) ?? 0
        ledgerVersion = version
        await buildIntelligenceSnapshot()
        homeState = makeHomeState(version: version)
        await maybeNotifyPrimaryInsight()
    }

    /// 引擎层 → 可见层：一次计算，供首页多卡片复用。
    @MainActor
    private func buildIntelligenceSnapshot() async {
        guard let store else { return }
        let goals = (try? await store.fetchGoals()) ?? []
        recurring = RecurringEngine.detect(transactions: transactions, categories: categories, currency: .cny, reference: Date())
        incomeModel = IncomeModelEngine.model(transactions: transactions, currency: .cny, reference: Date())
        goalProgress = goals.map { ($0, GoalEngine.progress(goal: $0, transactions: transactions, reference: Date())) }
        forecast = ForecastEngine.expenseForecast(transactions: transactions, reference: Date(), lookbackDays: 30, days: 30, currency: .cny)

        let cal = calendar
        let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: Date())) ?? Date()
        let lastMonthStart = cal.date(byAdding: .month, value: -1, to: monthStart) ?? monthStart
        hasComparableBaseline = transactions.contains { $0.occurredAt < monthStart }
        brief = BriefEngine.brief(
            transactions: transactions, goals: goals, recurring: recurring,
            current: DateInterval(start: monthStart, duration: Date().timeIntervalSince(monthStart)),
            baseline: DateInterval(start: lastMonthStart, duration: 30 * 86_400),
            currency: .cny, timeZone: timeZone, reference: Date()
        )
    }

    /// 全公式 Safe-to-Spend（docs/01 §4 唯一公式）：
    /// Available Cash + Reliable Expected Income − Expected Obligations
    /// − Required Goal Contribution − Minimum Cash Buffer − Risk Adjustment
    @MainActor
    private func makeHomeState(version: Int64) -> HomeState {
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: Date())) ?? Date()
        let period = DateInterval(start: monthStart, duration: Date().timeIntervalSince(monthStart))
        let flow = CashflowEngine.cashflow(transactions: transactions, period: period, currency: .cny)
        let cashLike = accounts
            .filter { $0.type == .cash || $0.type == .bank || $0.type == .eWallet }
            .reduce(Int64(0)) { $0 + $1.initialBalanceMinor }
        let availableCash = cashLike + flow.netMinor

        // 预期收入（30 天内到期的可靠收入）
        var expectedIncome: Int64? = nil
        if let income = incomeModel, income.reliability != .irregular {
            let days = income.nextExpectedAt.timeIntervalSince(Date()) / 86_400
            if days >= -7 && days <= 30 { expectedIncome = income.medianAmountMinor }
        }
        // 未来 30 天周期义务（含一个周期内可能的第二次扣费）
        var obligations: Int64 = 0
        var obligationCount = 0
        for series in recurring {
            let days = series.nextExpectedAt.timeIntervalSince(Date()) / 86_400
            if days <= 30 {
                obligations += series.medianAmountMinor
                obligationCount += 1
                if days + Double(series.intervalDays) <= 30 {
                    obligations += series.medianAmountMinor
                }
            }
        }
        // 目标月供
        let goalMonthly = goalProgress.compactMap { $0.progress.requiredMonthlyMinor }.reduce(Int64(0), +)
        // 现金缓冲（用户宪法，可空 → 估算档）
        let bufferMinor = UserDefaults.standard.object(forKey: "yuzhang.cashBufferMinor") as? Int
        let buffer = bufferMinor.map(Int64.init)
        // 风险调整：本月剩余天的日常消费（按日均节奏）
        let daysLeft = max(1, (calendar.range(of: .day, in: .month, for: Date())?.count ?? 30) - calendar.component(.day, from: Date()) + 1)
        let pace = Double(flow.expenseMinor) / Double(max(1, period.duration / 86_400))
        let riskAdjustment: Int64? = flow.expenseMinor > 0 ? Int64((pace * Double(daysLeft)).rounded()) : nil

        var input = SafeToSpendInput(
            availableCashMinor: availableCash,
            reliableExpectedIncomeMinor: expectedIncome,
            expectedObligationsMinor: obligationCount > 0 ? obligations : nil,
            requiredGoalContributionMinor: goalMonthly > 0 ? goalMonthly : nil,
            minimumCashBufferMinor: buffer,
            riskAdjustmentMinor: riskAdjustment
        )
        _ = input
        let estimate = SafeToSpendEngine.compute(input)
        let display: HomeState.EstimateDisplay
        switch estimate {
        case .exact(let v): display = .exact(max(0, v))
        case .approximate(let v): display = .approximate(max(0, v))
        case .insufficientData: display = .unavailable
        }

        let primaryHeadline = brief?.items.first(where: { $0.tier == .primary })?.headline
        return HomeState(
            monthSpentMinor: flow.expenseMinor,
            monthIncomeMinor: flow.incomeMinor,
            safeToSpend: display,
            headline: primaryHeadline,
            ledgerVersion: version
        )
    }

    /// 自然语言建目标（复用解析器 + ActionKernel 授权链）。
    @MainActor
    func createGoal(from text: String) async -> String {
        let parsed = ChineseRuleParser.parse(text)
        guard let amount = parsed.extraction.amount else { return "没识别到金额，试试「存 3 万旅行基金」" }
        let name = parsed.extraction.merchant ?? "新目标"
        guard let store else { return "存储未就绪" }
        let kernel = ActionKernel(goals: store, reminders: nil, clock: clock)
        let action = CreateGoalAction(
            idempotencyKey: IdempotencyKey("goal-\(UUID().uuidString)"),
            name: name, targetMinor: amount.minorUnits, currency: amount.currency ?? .cny, deadline: nil
        )
        let outcome = await kernel.perform(action, proof: .approved(actionID: action.actionID))
        await refresh()
        switch outcome.status {
        case .completed: return "已创建目标「\(name)」"
        default: return "创建失败：\(outcome.reason)"
        }
    }

    /// 主动通知（Sprint 91 冻结门槛：仅 Primary 级洞察、每天最多 1 条、需用户已授权通知）。
    @MainActor
    private func maybeNotifyPrimaryInsight() async {
        guard weeklyPushEnabled, accounts.isEmpty == false else { return }
        let key = "yuzhang.lastNotify.day"
        let today = Int(Date().timeIntervalSince1970 / 86_400)
        guard UserDefaults.standard.integer(forKey: key) != today else { return }

        let recurring = RecurringEngine.detect(transactions: transactions, categories: categories, currency: .cny, reference: Date())
        let goals = (try? await store?.fetchGoals()) ?? []
        let brief = BriefEngine.brief(
            transactions: transactions, goals: goals, recurring: recurring,
            current: DateInterval(start: calendar.date(from: calendar.dateComponents([.year, .month], from: Date())) ?? Date(), duration: Date().timeIntervalSince(calendar.date(from: calendar.dateComponents([.year, .month], from: Date())) ?? Date())),
            baseline: DateInterval(start: calendar.date(byAdding: .month, value: -1, to: calendar.date(from: calendar.dateComponents([.year, .month], from: Date())) ?? Date()) ?? Date(), duration: 30 * 86_400),
            currency: .cny, timeZone: timeZone, reference: Date()
        )
        guard let primary = brief.items.first(where: { $0.tier == .primary }) else { return }
        let port = UserNotificationReminderPort()
        if (try? await port.schedule(title: primary.headline, at: Date().addingTimeInterval(60))) != nil {
            UserDefaults.standard.set(today, forKey: key)
        }
    }

    /// 周期现金流（收入/支出/结余分开统计，PRD §9.4）。
    @MainActor
    func cashflow(for period: ReportPeriod) -> CashflowSummary {
        CashflowEngine.cashflow(transactions: transactions, period: period.interval, currency: .cny)
    }

    /// 周期分类分布（下钻用，金额降序）。
    @MainActor
    func distribution(for period: ReportPeriod) -> [(name: String, yuan: Double)] {
        SpendingEngine.byCategory(
            transactions: transactions, categories: categories,
            period: period.interval, currency: .cny
        ).prefix(8).map { ($0.categoryName, Double($0.totalMinor) / 100) }
    }

    /// 近 7 天每日支出（趋势图）。
    @MainActor
    func last7DayExpenses() -> [(day: Date, yuan: Double)] {
        let cal = calendar
        let today = cal.startOfDay(for: Date())
        return (0..<7).reversed().map { offset in
            let dayStart = cal.date(byAdding: .day, value: -offset, to: today)!
            let interval = DateInterval(start: dayStart, duration: 86_400)
            let total = transactions.reduce(Int64(0)) { sum, t in
                guard t.type == .expense, t.financialStatus == .active,
                      interval.contains(t.occurredAt) else { return sum }
                return sum + t.amount.minorUnits
            }
            return (dayStart, Double(total) / 100)
        }
    }

    private(set) var cachedEvents: [EconomicEvent] = []

    // MARK: - 智能快照（引擎 → 产品的可见层）

    /// 首页 AI 发现（BriefEngine）
    private(set) var brief: Brief?
    /// 基线是否充足（上月无可比数据 → 显示"积累中"而非"一切正常"）
    private(set) var hasComparableBaseline = false
    /// 30 天支出预测（ForecastEngine）
    private(set) var forecast: ExpenseForecast?
    /// 目标与进度（GoalEngine）
    private(set) var goalProgress: [(goal: GoalDefinition, progress: GoalProgress)] = []
    /// 周期义务（RecurringEngine）
    private(set) var recurring: [RecurringSeries] = []
    /// 收入建模（IncomeModelEngine）
    private(set) var incomeModel: IncomeModel?
    /// 本周回顾（WeeklyReviewEngine，按需拉取）
    func weeklyReview() -> WeeklyReview {
        WeeklyReviewEngine.weekly(
            transactions: transactions, goals: goalProgress.map(\.goal),
            recurring: recurring, reference: Date(), currency: .cny, timeZone: timeZone
        )
    }

    /// 现金缓冲（用户宪法；Me 页可配置，默认 nil → 估算档）
    var cashBufferYuan: Int64 {
        get { Int64(UserDefaults.standard.integer(forKey: "yuzhang.cashBufferMinor")) }
        set { UserDefaults.standard.set(Int(newValue), forKey: "yuzhang.cashBufferMinor") }
    }

    /// 账本 Tab 专用的重活：事件表延迟加载（不阻塞首页首帧）。
    @MainActor
    func loadEventsIfNeeded() async {
        guard let store, cachedEvents.isEmpty else { return }
        cachedEvents = (try? await store.fetchEvents()) ?? []
    }

    /// 单账户当前余额（重放派生；无事件数据时退回期初）。
    @MainActor
    func balanceYuan(for account: Account) -> Double {
        guard let state = try? FinancialStateEngine.replay(accounts: accounts, events: cachedEvents, ledgerVersion: ledgerVersion),
              let balance = state.balance(of: account.id) else {
            return Double(account.initialBalanceMinor) / 100
        }
        return Double(balance.minorUnits) / 100
    }

    /// 账户余额分布（Ledger 重放派生，刷新时缓存）。
    @MainActor
    func accountBalances() -> [(name: String, yuan: Double)] {
        guard let state = try? FinancialStateEngine.replay(accounts: accounts, events: cachedEvents, ledgerVersion: ledgerVersion) else {
            return []
        }
        return accounts.compactMap { account in
            guard let balance = state.balance(of: account.id) else { return nil }
            return (account.name, Double(balance.minorUnits) / 100)
        }
    }

    /// Ledger Tab：本月分类分布（金额降序前 8）。
    var categoryDistribution: [(name: String, yuan: Double)] {
        guard let api else { return [] }
        let slices = SpendingEngine.byCategory(
            transactions: transactions, categories: categories,
            period: DateInterval(start: monthStart, duration: Date().timeIntervalSince(monthStart)),
            currency: .cny
        )
        return slices.prefix(8).map { ($0.categoryName, Double($0.totalMinor) / 100) }
    }

    private var monthStart: Date {
        calendar.date(from: calendar.dateComponents([.year, .month], from: Date())) ?? Date()
    }

    @MainActor
    func addAccount(name: String) async {
        guard let store else { return }
        _ = try? await store.createAccount(name: name, type: .bank, currency: .cny)
        await refresh()
    }

    @MainActor
    func exportCSV() {
        var merchantNames: [YuzhangDomain.MerchantID: String] = [:]
        Task { @MainActor in
            guard let store else { return }
            for tx in transactions {
                if let mid = tx.merchantID { merchantNames[mid] = (try? await store.findMerchant(id: mid))?.name }
            }
            csvExport = LedgerExporter.csv(
                transactions: transactions,
                merchantNames: merchantNames,
                categoryNames: Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })
            )
        }
    }

    /// 账单文件导入（升级 2：支付宝/微信账单自动探测解析）。
    @MainActor
    func importBillFile(_ data: Data) async -> String {
        guard let store else { return "存储未就绪" }
        guard let text = BillTextDecoder.decode(data) else { return "文件编码无法识别（需 UTF-8 或 GBK）" }
        let (rows, errors, platform) = BillImporter.parse(text: text)
        guard platform != nil, !rows.isEmpty else {
            return errors.first.map { "导入失败：\($0.reason)" } ?? "未识别的账单格式"
        }
        do {
            let result = try await CSVImporter.confirm(rows: rows, ledger: store, merchants: store, categories: store)
            await refresh()
            return "已从\(platform ?? "")导入 \(result.imported) 笔" + (result.failed.isEmpty ? "" : "，失败 \(result.failed.count) 笔")
        } catch {
            return "导入失败：\(error)"
        }
    }

    @MainActor
    func exportBackup() {
        guard let store else { return }
        Task {
            guard let accounts = try? await store.fetchAccounts(),
                  let events = try? await store.fetchEvents() else { return }
            let data = try? LedgerExporter.jsonBackup(accounts: accounts, transactions: transactions, events: events, exportedAt: Date())
            if let data {
                let url = FileManager.default.temporaryDirectory.appending(path: "yuzhang-backup.json")
                try? data.write(to: url)
            }
        }
    }

    @MainActor
    func submitRecord(_ text: String) async {
        guard let api else { return }
        session.beginDrafting(input: text)
        do {
            let draft = try await api.draft(from: text)
            session.showDraft(draft)
            pendingDrafts.append((draft, text))
        } catch {
            session.fail(String(describing: error))
        }
    }

    var pendingDraftCount: Int { pendingDrafts.count }

    /// 批量确认（PRD §9.2：连续多笔语音输入堆叠，可批量确认）。
    @MainActor
    func confirmAll() async {
        guard let api else { return }
        for (draft, raw) in pendingDrafts {
            _ = try? await api.confirm(draft, rawInput: raw, source: .voice)
        }
        pendingDrafts.removeAll()
        session.markRecorded()
        await refresh()
    }
    private var pendingDrafts: [(TransactionDraft, String)] = []

    @MainActor
    func confirmDraft() async {
        guard let api, let draft = session.draft else { return }
        do {
            _ = try await api.confirm(draft, rawInput: session.lastInput, source: .text)
            session.markRecorded()
            await refresh()
        } catch {
            session.fail(String(describing: error))
        }
    }

    @MainActor
    func ask() async {
        guard let api else { return }
        let question = askInput
        askInput = ""
        lastAnswer = api.ask(question, transactions: transactions, categories: categories)
    }
}

// MARK: - 根视图（Home = State，首卡 Safe-to-Spend）

struct RootView: View {
    @Environment(AppModel.self) private var model

    /// 符号可用性兜底：确保任何系统版本上 Tab 图标不空显。
    static func tabSymbol(_ preferred: String, fallback: String) -> String {
        #if os(iOS)
        if UIImage(systemName: preferred) != nil { return preferred }
        #endif
        return fallback
    }

    /// QA/演示：默认打开哪个 Tab（UserDefaults "yuzhang.debugTab"：home/ledger/ask/me）。
    private static var initialTab: Int {
        switch UserDefaults.standard.string(forKey: "yuzhang.debugTab") {
        case "ledger": return 1
        case "ask": return 2
        case "me": return 3
        default: return 0
        }
    }
    @State private var selectedTab: Int = RootView.initialTab
    @State private var showWeeklyReview = false
    @State private var showGoalCreator = false
    @State private var goalInput = ""

    var body: some View {
        @Bindable var model = model
        return TabView(selection: $selectedTab) {
            homeTab
                .tabItem { Label { Text("首页") } icon: { BrandTabIcon(kind: .home) } }
                .tag(0)
            LedgerScreen()
                // 账本 = 手绘小票（与 App 图标同源，品牌化识别）
                .tabItem { Label { Text("账本") } icon: { BrandTabIcon(kind: .ledger) } }
                .tag(1)
            askTab
                .tabItem { Label { Text("问语帐") } icon: { BrandTabIcon(kind: .ask) } }
                .tag(2)
            MeScreen()
                .tabItem { Label { Text("我的") } icon: { BrandTabIcon(kind: .me) } }
                .tag(3)
        }
        .onChange(of: selectedTab) { _, _ in
            Haptics.selection() // 切换触觉（iOS 原生手感）
        }
        .sheet(isPresented: Binding(
            get: { !model.onboardingDone },
            set: { _ in }
        )) {
            OnboardingView()
                .environment(model)
                .interactiveDismissDisabled()
        }
        .sheet(item: Binding(
            get: { model.evidenceTitle.map(EvidenceTitle.init) },
            set: { if $0 == nil { model.evidenceTitle = nil } }
        )) { title in
            EvidenceSheet(title: title.value, transactions: model.evidenceTransactions)
        }
        .sheet(isPresented: $showWeeklyReview) {
            WeeklyReviewSheet(review: model.weeklyReview())
        }
        .alert("新建目标", isPresented: $showGoalCreator) {
            TextField("例如：存 3 万旅行基金", text: $goalInput)
            Button("取消", role: .cancel) {}
            Button("创建") {
                let text = goalInput
                Task { await model.createGoal(from: text) }
            }
        } message: {
            Text("金额和名称会自动识别")
        }
    }

    private var homeTab: some View {
        @Bindable var model = model
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: YZSpacing.large) {
                    if let state = model.homeState {
                        SafeToSpendCard(state: state)
                            .onAppear { LaunchMetrics.mark("home-first-frame") }
                    }

                    RecordInputView(session: $model.session) { text in
                        Task { await model.submitRecord(text) }
                    }

                    ConfirmationCardView(
                        session: $model.session,
                        formatter: { money in
                            String(format: "¥%.2f", Double(money.minorUnits) / 100)
                        },
                        categories: model.categories,
                        accounts: model.accounts,
                        onConfirm: { Task { await model.confirmDraft() } },
                        onDiscard: { model.session.reset() }
                    )
                    .padding(.horizontal, YZSpacing.large)

                    if model.pendingDraftCount > 1 {
                        Button("全部确认（\(model.pendingDraftCount) 笔）") {
                            Task { await model.confirmAll() }
                        }
                        .buttonStyle(.borderedProminent)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, YZSpacing.large)
                    }

                    aiBriefSection
                    forecastCard
                    goalsSection
                    recentTransactions
                        .padding(.horizontal, YZSpacing.large)
                }
                .padding(.vertical, YZSpacing.large)
            }
            .navigationTitle("语帐")
            .refreshable { await model.refresh() }
        }
    }

    private var askTab: some View {
        @Bindable var model = model
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: YZSpacing.large) {
                    if let answer = model.lastAnswer {
                        answerCard(answer).padding(.horizontal, YZSpacing.large)
                    } else {
                        VStack(spacing: 14) {
                            Image("AppIconPreview")
                                .resizable()
                                .frame(width: 72, height: 72)
                                .clipShape(RoundedRectangle(cornerRadius: 72 * 0.2237, style: .continuous))
                                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                                .padding(.top, 32)
                            Text("问我关于你的钱")
                                .font(.title3.weight(.semibold))
                            Text("所有回答都基于你自己的账本，附计算口径")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            VStack(spacing: 10) {
                                askSuggestion("这个月为什么花这么多？", icon: "chart.line.uptrend.xyaxis")
                                askSuggestion("这个月花了多少？", icon: "yensign.circle")
                                askSuggestion("结余多少？", icon: "banknote")
                            }
                            .padding(.top, 10)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, YZSpacing.large)
                    }
                }
                .padding(.vertical, YZSpacing.large)
            }
            .navigationTitle("问语帐")
            .safeAreaInset(edge: .bottom) {
                HStack {
                    TextField("问语帐：这个月为什么花这么多？", text: $model.askInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await model.ask() } }
                    Button("问") { Task { await model.ask() } }
                        .buttonStyle(.borderedProminent)
                }
                .padding()
                .background(.bar)
            }
        }
    }

    /// 品牌化建议问题胶囊（图标 + 文字，品牌色系）。
    private func askSuggestion(_ text: String, icon: String) -> some View {
        Button {
            model.askInput = text
            Task { await model.ask() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(text).font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(Color.accentColor.opacity(0.12), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func answerCard(_ answer: FinancialAnswer) -> some View {
        VStack(alignment: .leading, spacing: YZSpacing.small) {
            Text(answer.headline).font(YZTypography.title)
            ForEach(answer.evidence, id: \.self) { line in
                // 证据下钻（INV-16）：点击查看该分类的交易明细
                Button {
                    if let name = Self.categoryName(fromEvidence: line) {
                        Task { await model.loadEvidence(categoryName: name) }
                    }
                } label: {
                    HStack {
                        Text("· \(line)").font(YZTypography.caption)
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
            }
            if !answer.caveats.isEmpty {
                Text(answer.caveats.joined(separator: "；"))
                    .font(YZTypography.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YZSpacing.large)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card))
    }

    @ViewBuilder
    private var recentTransactions: some View {
        if !model.transactions.isEmpty {
            VStack(alignment: .leading, spacing: YZSpacing.small) {
                Text("最近交易").font(YZTypography.caption).foregroundStyle(.secondary)
                ForEach(model.transactions.suffix(8).reversed(), id: \.id) { tx in
                    HStack(spacing: 10) {
                        Image(systemName: Self.typeSymbol(tx.type))
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(Self.typeTint(tx.type).gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Self.typeLabel(tx.type)).font(YZTypography.caption)
                            Text(DateFormatter.shortString(tx.occurredAt))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(String(format: "¥%.2f", Double(tx.amount.minorUnits) / 100))
                            .monospacedDigit()
                            .foregroundStyle(tx.type == .income ? .green : .primary)
                    }
                }
            }
        }
    }

    // MARK: - AI 可见层（引擎 → 卡片）

    @ViewBuilder
    private var aiBriefSection: some View {
        if let brief = model.brief {
            VStack(alignment: .leading, spacing: YZSpacing.small) {
                HStack {
                    Label("AI 观察", systemImage: "sparkles")
                        .font(YZTypography.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Spacer()
                    Button("本周回顾") { showWeeklyReview = true }
                        .font(YZTypography.caption)
                }
                if brief.isAllClear {
                    // 「一切正常」是合法且高质量的状态（冻结设计）；
                    // 基线不足时不得冒充"一切正常"，要说明正在积累
                    HStack(spacing: 10) {
                        Image(systemName: model.hasComparableBaseline ? "checkmark.seal.fill" : "hourglass")
                            .foregroundStyle(model.hasComparableBaseline ? .green : .orange)
                        Text(model.hasComparableBaseline
                             ? "本月支出节奏在预期内，没有需要你处理的事。"
                             : "账本正在积累中。记满一个完整月后，我就能发现你的异常、趋势和目标偏离。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .padding(YZSpacing.large)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
                } else {
                    ForEach(brief.items, id: \.self) { item in
                        briefCard(item)
                    }
                }
            }
            .padding(.horizontal, YZSpacing.large)
        }
    }

    private func briefCard(_ item: BriefItem) -> some View {
        let tint: Color = item.category == .spending ? .orange
            : item.category == .goal ? .red
            : item.category == .forecast ? .indigo
            : .teal
        let symbol: String = item.category == .spending ? "chart.line.uptrend.xyaxis"
            : item.category == .goal ? "target"
            : item.category == .forecast ? "chart.bar.xaxis"
            : "repeat.circle"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text(item.headline).font(.subheadline.weight(.semibold))
                Spacer()
                if item.tier == .primary {
                    Text("重点").font(.caption2.weight(.semibold))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(tint.opacity(0.13), in: Capsule())
                }
            }
            Text(item.detail).font(.caption).foregroundStyle(.secondary)
        }
        .padding(YZSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
    }

    @ViewBuilder
    private var forecastCard: some View {
        if let forecast = model.forecast {
            let flow = model.cashflow(for: .month)
            let projectedNet = flow.incomeMinor - forecast.p50Minor
            VStack(alignment: .leading, spacing: 8) {
                Label("本月预测", systemImage: "chart.line.flattrend.xyaxis")
                    .font(YZTypography.caption.weight(.semibold))
                    .foregroundStyle(.indigo)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("约 " + YZMoney.format(minor: forecast.p50Minor, approximate: true))
                        .font(.title2.weight(.semibold)).monospacedDigit()
                    Text("预计支出").font(.caption).foregroundStyle(.secondary)
                }
                // 区间可信度门槛：p10 过低（数据稀疏、波动过大）时只报 P50，不展示荒诞区间
                if forecast.p10Minor >= forecast.p50Minor * 2 / 5 {
                    Text("区间 " + YZMoney.format(minor: forecast.p10Minor, approximate: true)
                         + "–" + YZMoney.format(minor: forecast.p90Minor, approximate: true)
                         + " · 预计结余 约 " + YZMoney.format(minor: projectedNet, approximate: true))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("预计结余 约 " + YZMoney.format(minor: projectedNet, approximate: true)
                         + " · 记账天数越多，区间越准")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(YZSpacing.large)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
            .padding(.horizontal, YZSpacing.large)
        } else if !model.transactions.isEmpty {
            Text("再记几天账，我就能预测这个月的支出和结余。")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, YZSpacing.large)
        }
    }

    @ViewBuilder
    private var goalsSection: some View {
        VStack(alignment: .leading, spacing: YZSpacing.small) {
            HStack {
                Label("目标", systemImage: "target")
                    .font(YZTypography.caption.weight(.semibold))
                    .foregroundStyle(.red)
                Spacer()
                Button {
                    goalInput = ""
                    showGoalCreator = true
                } label: {
                    Label("用一句话建目标", systemImage: "plus.circle.fill")
                        .font(YZTypography.caption)
                }
            }
            if model.goalProgress.isEmpty {
                Text("还没有目标。试试输入「存 3 万旅行基金」。")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ForEach(model.goalProgress, id: \.goal.id) { entry in
                    goalCard(entry.goal, entry.progress)
                }
            }
        }
        .padding(.horizontal, YZSpacing.large)
    }

    private func goalCard(_ goal: GoalDefinition, _ progress: GoalProgress) -> some View {
        let (label, tint): (String, Color) = {
            switch progress.status {
            case .onTrack: return ("正常", .green)
            case .atRisk: return ("有风险", .orange)
            case .offTrack: return ("落后", .red)
            case .achieved: return ("已达成", .teal)
            case .insufficientData: return ("观察中", .gray)
            }
        }()
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(goal.name).font(.subheadline.weight(.semibold))
                Spacer()
                Text(label).font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(tint.opacity(0.13), in: Capsule())
            }
            ProgressView(value: min(progress.percent, 100), total: 100)
                .tint(tint)
            HStack {
                Text("已存 " + YZMoney.format(minor: progress.savedMinor))
                Spacer()
                Text("目标 " + YZMoney.format(minor: goal.targetMinor))
            }
            .font(.caption).foregroundStyle(.secondary)
            if let monthly = progress.requiredMonthlyMinor, monthly > 0 {
                Text("每月需存约 " + YZMoney.format(minor: monthly, approximate: true))
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(YZSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
    }

    private func hideKeyboardIfPossible() {}

    static func typeSymbol(_ type: TransactionType) -> String {
        switch type {
        case .expense: return "arrow.up.right"
        case .income: return "arrow.down.left"
        case .transfer: return "arrow.left.arrow.right"
        case .refund: return "arrow.uturn.left"
        }
    }

    static func typeTint(_ type: TransactionType) -> Color {
        switch type {
        case .expense: return .teal
        case .income: return .green
        case .transfer: return .blue
        case .refund: return .orange
        }
    }

    static func typeLabel(_ type: TransactionType) -> String {
        switch type {
        case .expense: return "支出"
        case .income: return "收入"
        case .transfer: return "转账"
        case .refund: return "退款"
        }
    }

    /// 「餐饮：+¥420，贡献 66%」→ 餐饮
    static func categoryName(fromEvidence line: String) -> String? {
        guard let colon = line.firstIndex(of: "：") ?? line.firstIndex(of: ":") else { return nil }
        let name = String(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }
}

extension DateFormatter {
    static let short: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        return f
    }()
    static func shortString(_ date: Date) -> String { short.string(from: date) }
}
