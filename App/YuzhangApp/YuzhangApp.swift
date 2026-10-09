import SwiftUI
import YuzhangShared
import YuzhangDomain
import YuzhangFinance
import YuzhangAI
import YuzhangData
import YuzhangProduct

// 语帐 App 壳：组装依赖图（组合根）并承载根视图。
// 业务逻辑全部在包内；这里只做构造与注入（Product 层经 FinancialAPI 访问内核，INV-04）。

@main
struct YuzhangApp: App {
    @State private var model = AppModel()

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
            try await store.seedDefaultCategories()

            // 冷启动只问主币种一个问题的第一版：若无账户，自动建默认账户（人民币现金）
            if try await store.fetchAccounts().isEmpty {
                _ = try await store.createAccount(
                    name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
                )
            }
            let clock = SystemClock()
            let timeZone = TimeZone.current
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
            // 云端 AI（用户开启后）：RecordingGateway 把每次调用落 ai_runs 审计链
            let gateway: (any LLMGateway)? = nil // Provider 配置接入设置页后: RecordingLLMGateway(inner: OpenAICompatibleProvider(...), recorder: store)
            self.api = FinancialAPI(
                pipeline: pipeline,
                agent: TransactionAgent(gateway: gateway, onDeviceGateway: FoundationModelsProvider()),
                clock: clock, timeZone: timeZone
            )
            _ = UserNotificationReminderPort() // 提醒调度端口（ActionKernel 接线 Phase 5d）
            await refresh()
        } catch {
            bootstrapError = String(describing: error)
        }
    }

    @MainActor
    func refresh() async {
        guard let store, let api else { return }
        accounts = (try? await store.fetchAccounts()) ?? []
        transactions = (try? await store.fetchTransactions()) ?? []
        categories = (try? await store.fetchCategories()) ?? []
        let version = (try? await store.currentLedgerVersion()) ?? 0
        ledgerVersion = version
        homeState = api.homeState(
            accounts: accounts, transactions: transactions,
            ledgerVersion: version, constitutionMinimumBufferMinor: nil
        )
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

    var body: some View {
        @Bindable var model = model
        return TabView {
            homeTab
                .tabItem { Label("首页", systemImage: "house") }
            LedgerScreen()
                .tabItem { Label("账本", systemImage: "list.bullet.rectangle") }
            askTab
                .tabItem { Label("问语帐", systemImage: "bubble.left.and.text.bubble.right") }
            MeScreen()
                .tabItem { Label("我的", systemImage: "person") }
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
    }

    private var homeTab: some View {
        @Bindable var model = model
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: YZSpacing.large) {
                    if let state = model.homeState {
                        SafeToSpendCard(state: state)
                    }

                    RecordInputView(session: $model.session) { text in
                        Task { await model.submitRecord(text) }
                    }

                    ConfirmationCardView(
                        session: $model.session,
                        formatter: { money in
                            String(format: "¥%.2f", Double(money.minorUnits) / 100)
                        },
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
                    HStack {
                        Text(tx.type.rawValue)
                            .font(YZTypography.caption)
                            .frame(width: 36)
                        Text(DateFormatter.shortString(tx.occurredAt))
                            .font(YZTypography.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(String(format: "¥%.2f", Double(tx.amount.minorUnits) / 100))
                            .monospacedDigit()
                    }
                }
            }
        }
    }

    private func hideKeyboardIfPossible() {}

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
