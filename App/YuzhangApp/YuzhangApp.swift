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
            let pipeline = RecordPipeline(
                ledger: store, merchants: store, categories: store,
                clock: clock, timeZone: timeZone
            )
            self.pipeline = pipeline
            self.api = FinancialAPI(
                pipeline: pipeline,
                agent: TransactionAgent(gateway: nil), // 云端 AI 开关 Phase 4 接入设置页
                clock: clock, timeZone: timeZone
            )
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
        homeState = api.homeState(
            accounts: accounts, transactions: transactions,
            ledgerVersion: version, constitutionMinimumBufferMinor: nil
        )
    }

    @MainActor
    func submitRecord(_ text: String) async {
        guard let api else { return }
        session.beginDrafting(input: text)
        do {
            let draft = try await api.draft(from: text)
            session.showDraft(draft)
        } catch {
            session.fail(String(describing: error))
        }
    }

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

                    if let answer = model.lastAnswer {
                        answerCard(answer)
                            .padding(.horizontal, YZSpacing.large)
                    }

                    recentTransactions
                        .padding(.horizontal, YZSpacing.large)
                }
                .padding(.vertical, YZSpacing.large)
            }
            .navigationTitle("语帐")
            .safeAreaInset(edge: .bottom) { askBar }
            .onTapGesture { hideKeyboardIfPossible() }
        }
    }

    private var askBar: some View {
        HStack {
            TextField("问语帐：这个月为什么花这么多？", text: Binding(
                get: { model.askInput },
                set: { model.askInput = $0 }
            ))
            .textFieldStyle(.roundedBorder)
            .onSubmit { Task { await model.ask() } }
            Button("问") { Task { await model.ask() } }
                .buttonStyle(.borderedProminent)
        }
        .padding()
        .background(.bar)
    }

    private func answerCard(_ answer: FinancialAnswer) -> some View {
        VStack(alignment: .leading, spacing: YZSpacing.small) {
            Text(answer.headline).font(YZTypography.title)
            ForEach(answer.evidence, id: \.self) { Text("· \($0)").font(YZTypography.caption) }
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
}

extension DateFormatter {
    static let short: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        return f
    }()
    static func shortString(_ date: Date) -> String { short.string(from: date) }
}
