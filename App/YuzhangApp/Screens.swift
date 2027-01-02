import SwiftUI
import Charts
import UIKit
import UserNotifications
import YuzhangShared
import YuzhangDomain
import YuzhangFinance
import YuzhangData
import YuzhangProduct

// 账本 Tab（流水 + 简易分类分布）与我的 Tab（账户/分类/导出/隐私/自主授权）。
// 视图只渲染状态（INV-04），写操作走 FinancialAPI/ActionKernel。

// MARK: - Ledger Tab

/// 余额校准（对账）：用户只声明「实际余额是多少」，
/// 加钱/扣钱的差额与方向由系统算——不让人算术，更不让人选方向。
/// 差额落成一笔「余额校准」记录：改余额，但不进任何收支口径。
struct BalanceCalibrationSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let account: AppModel.AccountBalanceView

    @State private var expectedText = ""
    @State private var result: String?
    @State private var isSaving = false

    /// 差额预览：能先看到"会加多少/扣多少"再确认，而不是点完才知道。
    private var deltaPreview: String? {
        guard let yuan = Double(expectedText.replacingOccurrences(of: ",", with: "")), yuan > 0 else { return nil }
        // 安全换算：非法/超范围 → 预览不显示（而不是 Int64(Double) 越界 trap）。
        guard let expectedMinor = YuanConversion.minorUnits(fromYuan: yuan),
              let currentMinor = YuanConversion.minorUnits(fromYuan: account.yuan) else { return nil }
        let delta = expectedMinor - currentMinor
        guard delta != 0 else { return "差额为 0：已对平，不会记新账" }
        return (delta > 0 ? "将补记 " : "将核减 ") + MoneyText.format(minor: abs(delta))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("系统当前", value: YZMoney.format(yuan: account.yuan))
                    HStack {
                        Text("实际余额")
                        Spacer()
                        TextField("例如 8500", text: $expectedText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                    }
                    if let deltaPreview {
                        Label(deltaPreview, systemImage: deltaPreview.hasPrefix("差额为 0") ? "checkmark.circle" : "scalemass")
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                } header: {
                    Text(account.name)
                } footer: {
                    Text("差额会记为一笔「余额校准」：它修正余额，但不算支出也不算收入。")
                }

                if let result {
                    Text(result).font(YZTypography.meta).foregroundStyle(.secondary)
                }

                Button {
                    isSaving = true
                    Task {
                        result = await model.calibrateBalance(accountID: account.id, expectedYuanText: expectedText)
                        isSaving = false
                    }
                } label: {
                    if isSaving {
                        ProgressView().frame(maxWidth: .infinity)
                    } else {
                        Text("校准并记录").frame(maxWidth: .infinity)
                    }
                }
                .disabled(expectedText.isEmpty || isSaving)
            }
            .navigationTitle("余额校准")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

struct LedgerScreen: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showBudgetEditor = false
    /// 对账：正在校准的账户（非 nil 时弹校准 sheet）。
    @State private var calibratingAccount: AppModel.AccountBalanceView?
    @Environment(AppModel.self) private var model
    @State private var period: ReportPeriod = .month
    /// 收支趋势图的读数选中月（点选/长按 → 显示该月精确数字）。
    @State private var selectedMonth: MonthlyPoint?
    /// 深链带过来的期望视角（U2）：读到即消费（置 nil），所以不覆盖用户手动切换。
    /// 初始值来自注入——不能用 .onReceive 直接写 @State（SwiftUI 在视图身份建立后才处理通知，
    /// 早于那一刻的赋值会被丢弃），而注入是构造期的，必定生效。
    @State private var scope: LedgerScope
    /// 一次性深链入口：RootView 的期望值变了才传进来（id 驱动 .task）。
    private let requestedScopeID: UUID?
    /// 同一份账本的三种看法（苹果在 Health/Stocks 里的模式）：
    /// 概览＝现在怎么样 · 分析＝为什么这样 · 明细＝具体是什么。
    /// 取代此前"折叠/展开"——切换一键完成，且每组内容都短、互不遮挡。
    ///
    /// 优先级：深链期望 > QA 强制 > 默认概览。深链只在构造时读一次，
    /// 之后用户怎么切都由他自己说了算。
    /// 可用视角（IA 方案 B：账本页只留"概览/明细"，分析归财务页；
    /// 财务页通过 NavigationLink 以 `[.analysis]` 复用同一套分析视图）。
    private let availableScopes: [LedgerScope]
    /// 全局助手入口（docs/47 §3）：由根视图注入，打开同一个「问语账」。
    private let onOpenAssistant: (() -> Void)?

    init(
        requestedScope: LedgerScreen.LedgerScope? = nil,
        requestedScopeID: UUID? = nil,
        availableScopes: [LedgerScreen.LedgerScope] = LedgerScreen.LedgerScope.allCases,
        initialScopeOverride: LedgerScreen.LedgerScope? = nil,
        onOpenAssistant: (() -> Void)? = nil
    ) {
        self.onOpenAssistant = onOpenAssistant
        self.availableScopes = availableScopes
        let initial: LedgerScreen.LedgerScope
        if let initialScopeOverride {
            initial = initialScopeOverride
        } else if let requestedScope {
            initial = requestedScope
        } else {
            // QA/截图：yuzhang.debugLedgerScope = overview|analysis|details
            switch DebugFlags.string("yuzhang.debugLedgerScope") {
            case "analysis": initial = .analysis
            case "details": initial = .details
            default: initial = .overview
            }
        }
        _scope = State(initialValue: initial)
        self.requestedScopeID = requestedScopeID
    }

    enum LedgerScope: String, CaseIterable, Identifiable {
        case overview = "概览"
        case analysis = "分析"
        case details = "明细"
        var id: String { rawValue }
    }

    /// QA/截图：yuzhang.debugLedgerPush = transactions 时直接推入「全部交易」页。
    enum LedgerRoute: Hashable { case transactions }
    @State private var debugPath = NavigationPath()

    var body: some View {
        NavigationStack(path: $debugPath) {
            List {
                Section {
                    if availableScopes.count > 1 {
                        Picker("视角", selection: $scope) {
                            ForEach(availableScopes) { s in Text(s.rawValue).tag(s) }
                        }
                        .pickerStyle(.segmented)
                        .listRowSeparator(.hidden)
                    }

                    let flow = model.cashflow(for: period)
                    HStack {
                        summaryCell("收入", flow.incomeMinor, .green)
                        Divider()
                        summaryCell("支出", flow.expenseMinor, .primary)
                        Divider()
                        summaryCell("结余", flow.netMinor, flow.netMinor >= 0 ? .green : .red)
                    }
                    .frame(maxWidth: .infinity)
                }

                // 账本主视图 = 可扫描的事件时间线（docs/47 §5）：商户/对象优先、类别次级、
                // 类型语义（收入/支出/转账/退款/余额校准）+ 按天分组与当日净额。
                if scope == .overview {
                    eventTimelineSection
                }

                if scope == .overview, !model.transactions.isEmpty {
                    let trend = model.spendingTrend(for: period)
                    let peak = trend.map(\.yuan).max() ?? 0
                    Section(period == .year ? "逐月支出" : "逐日支出") {
                        Chart(trend, id: \.date) { point in
                            BarMark(
                                x: .value("时间", point.date, unit: period == .year ? .month : .day),
                                y: .value("支出", point.yuan),
                                width: .fixed(period == .year ? 24 : 18)
                            )
                            .foregroundStyle(barStyle(point.yuan, peak: peak))
                            .cornerRadius(5)
                            .annotation(position: .top, spacing: 4) {
                                if peak > 0, point.yuan == peak {
                                    Text(String(format: "%.0f", point.yuan))
                                        .font(YZTypography.meta.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .chartXAxis {
                            AxisMarks(values: period == .year
                                      ? .stride(by: .month)
                                      : .stride(by: .day, count: period == .month ? 5 : 5)) { value in
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                                    .foregroundStyle(.quaternary)
                                AxisValueLabel {
                                    if let date = value.as(Date.self) {
                                        let c = Calendar.current
                                        // 中文数字日期/月份，避免英文 "Oct"
                                        Text(period == .year
                                             ? "\(c.component(.month, from: date))月"
                                             : "\(c.component(.month, from: date))/\(c.component(.day, from: date))")
                                    }
                                }
                            }
                        }
                        .chartYAxis {
                            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                                    .foregroundStyle(.quaternary)
                                AxisValueLabel()
                            }
                        }
                        .frame(height: 132)
                    }
                }

                if scope == .overview {
                    nudgeSection
                    budgetSection
                }

                // 分析视角：为什么这样（洞察中枢 → 趋势/结构/节奏/异常/去向/累计）
                if scope == .analysis {
                // 顶部洞察中枢：AI 概览 + 多维指标矩阵（储蓄率/日均/波动/现金流/预测/超支主因）
                let snapshot = model.analysisSnapshot(for: period)
                if snapshot.hasAnyMetric {
                    Section {
                        AnalysisOverviewCard(
                            snapshot: snapshot,
                            periodName: periodName,
                            aiSummary: model.analysisAIHeadline(for: period)
                        )
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }

                monthlyTrendSection

                categoryTrendSection


                spendingRhythmSection

                // 门控 1/3：异常检测需要基线模型 → Pro
                if model.allows(.advancedAnalysis) {
                    anomalySection
                } else {
                    ProLockedCard(feature: .advancedAnalysis)
                        .padding(.horizontal, YZSpacing.large)
                }

                netWorthTrendSection

                merchantRankSection

                savingsCurveSection
                }

                // 明细视角：具体是什么（分类/订阅/账户/交易）
                if scope == .details {
                Section("分类明细（点击看证据）") {
                    ForEach(model.distribution(for: period), id: \.name) { slice in
                        Button {
                            Task { await model.loadEvidence(categoryName: slice.name) }
                        } label: {
                            HStack(spacing: 12) {
                                CategoryBadge(name: slice.name)
                                Text(slice.name)
                                Spacer()
                                Text(YZMoney.format(yuan: slice.yuan)).monospacedDigit()
                                    .contentTransition(.numericText())
                                Image(systemName: YZGlyph.chevronRight.symbol).font(YZTypography.meta).foregroundStyle(.tertiary)
                                    // 纯装饰箭头：旁边已有文字可读，VoiceOver 不该念"chevron right"
                                    .accessibilityHidden(true)
                            }
                        }
                        .buttonStyle(YZPressable())
                    }
                }

                subscriptionSection
                Section("账户余额") {
                    ForEach(model.accountBalances()) { account in
                        HStack(spacing: 12) {
                            Image(systemName: YZGlyph.creditcardFill.symbol)
                                .font(YZTypography.primary)
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(Color.indigo.gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            Text(account.name)
                            Spacer()
                            Text(YZMoney.format(yuan: account.yuan))
                                .monospacedDigit().foregroundStyle(.secondary)
                            Button {
                                calibratingAccount = account
                            } label: {
                                Text("校准")
                                    .font(YZTypography.meta.weight(.semibold))
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                if model.transactions.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("还没有账目", systemImage: YZGlyph.tray.symbol)
                        } description: {
                            Text("回首页说一句「咖啡 35」，3 秒记好第一笔")
                        }
                    }
                } else {
                    Section("全部交易") {
                        // 只内联最近 5 笔（明细下钻）——否则账本页会因为交易变多而无限变长
                        ForEach(model.transactions.reversed().prefix(5), id: \.id) { tx in
                            Button {
                                model.detailTransaction = tx
                            } label: {
                                transactionRow(tx)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    UIPasteboard.general.string = String(format: "%.2f", Double(tx.amount.minorUnits) / 100)
                                    Haptics.selection()
                                } label: {
                                    Label("复制金额", systemImage: YZGlyph.docOnDoc.symbol)
                                }
                            }
                        }
                        NavigationLink {
                            AllTransactionsScreen()
                        } label: {
                            HStack {
                                Label("查看全部 \(model.transactions.count) 笔", systemImage: YZGlyph.listBulletRectangle.symbol)
                                Spacer()
                                Image(systemName: YZGlyph.chevronRight.symbol).font(YZTypography.meta).foregroundStyle(.tertiary)
                                    // 纯装饰箭头：旁边已有文字可读，VoiceOver 不该念"chevron right"
                                    .accessibilityHidden(true)
                            }
                            .frame(minHeight: 44)
                        }
                    }
                }
                }
            }
            .animation(YZMotion.respectingReduceMotion(reduceMotion, .snappy(duration: 0.28)), value: contentTransitionKey)
        .navigationTitle("账本")
            .toolbar {
                if let onOpenAssistant {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: onOpenAssistant) {
                            Label("问语账", systemImage: YZGlyph.sparkles.symbol)
                        }
                        .accessibilityLabel("问语账")
                        .accessibilityIdentifier("openAskAssistant")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    // 周期是"数据窗口"而不是导航层级，放工具栏更贴切；
                    // 且现在它确实作用于这一页的汇总/趋势/明细（此前图表写死 7 天，与它矛盾）
                    Menu {
                        Picker("周期", selection: $period) {
                            ForEach(ReportPeriod.allCases, id: \.self) { p in Text(p.rawValue).tag(p) }
                        }
                    } label: {
                        Label(period.rawValue, systemImage: YZGlyph.calendar.symbol)
                            .font(.subheadline)
                    }
                }
            }
            .navigationDestination(for: LedgerRoute.self) { route in
                switch route {
                case .transactions: AllTransactionsScreen()
                }
            }
            .onAppear {
                guard debugPath.isEmpty else { return }
                if DebugFlags.string("yuzhang.debugLedgerPush") == "transactions",
                   let route = LedgerRoute.transactions as LedgerRoute? {
                    debugPath.append(route)
                }
            }
            .refreshable { await model.refresh() }
            .task { await model.loadEventsIfNeeded() }
            // 分析页顶部洞察中枢的 AI 措辞：切到分析视角时按需加载一次（同周期缓存）。
            .task(id: "analysis-ai-\(scope.rawValue)-\(period.rawValue)") {
                if scope == .analysis { await model.loadAnalysisAIHeadline(for: period) }
            }
            .sheet(item: $calibratingAccount) { account in
                BalanceCalibrationSheet(account: account)
            }
            .sheet(isPresented: $showBudgetEditor) {
                BudgetEditorSheet()
            }
        }
    }


    /// 净值走势（近 12 周）——从首页「财务状态」卡移来。
    /// 理由：那张卡原本塞了**两张图**（30 天现金流 + 净值走势），而交付清单只要求
    /// "含曲线"（单数）；且"看趋势"本就是分析页的职责，首页每多一屏都要用户多滚一次。
    @ViewBuilder
    private var netWorthTrendSection: some View {
        if model.netWorthHistory.count > 1 {
            Section {
                Chart(model.netWorthHistory, id: \.date) { point in
                    LineMark(
                        x: .value("周", point.date),
                        y: .value("净值", Double(point.netWorthMinor) / 100)
                    )
                    .foregroundStyle(.teal)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                    AreaMark(
                        x: .value("周", point.date),
                        y: .value("净值", Double(point.netWorthMinor) / 100)
                    )
                    .foregroundStyle(
                        LinearGradient(colors: [.teal.opacity(0.2), .teal.opacity(0.02)],
                                       startPoint: .top, endPoint: .bottom)
                    )
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine().foregroundStyle(.secondary.opacity(0.12))
                        AxisValueLabel {
                            if let yuan = value.as(Double.self) {
                                Text(YZMoney.compactYuan(yuan)).font(YZTypography.micro)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 3)) { value in
                        AxisValueLabel {
                            if let date = value.as(Date.self) {
                                Text("\(Calendar.current.component(.month, from: date))月")
                                    .font(YZTypography.micro)
                            }
                        }
                    }
                }
                .frame(height: 120)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("净值走势，近 12 周")
                .accessibilityValue({
                    let first = model.netWorthHistory.first?.netWorthMinor ?? 0
                    let last = model.netWorthHistory.last?.netWorthMinor ?? 0
                    let delta = last - first
                    let trend = delta >= 0 ? "增加" : "减少"
                    return "从 \(YZMoney.format(minor: first)) 到 \(YZMoney.format(minor: last))，\(trend) \(YZMoney.format(minor: abs(delta)))"
                }())
            } header: {
                Label("净值走势（近 12 周）", systemImage: YZGlyph.chartLineUptrendXyaxis.symbol)
            }
        }
    }

    /// 支出强度热力：低=灰青 → 中=主青 → 高=琥珀（一眼看出"哪天花得多"）
    private func barStyle(_ value: Double, peak: Double) -> AnyShapeStyle {
        guard peak > 0, value > 0 else { return AnyShapeStyle(Color.gray.opacity(0.25)) }
        let ratio = value / peak
        if ratio >= 0.67 { return AnyShapeStyle(Color.orange.gradient) }
        if ratio >= 0.34 { return AnyShapeStyle(Color.teal.gradient) }
        return AnyShapeStyle(Color.teal.opacity(0.45).gradient)
    }

    /// **语账主动提醒**：在用户没问的时候说一句有用的。
    ///
    /// 三类：分类环比异常、额度撑不到月底、垫款该报了。
    /// 刻意**没有"知道了"按钮**——这些都是当前事实，条件自己会消失
    /// （月底过了、报了销、调了额度）。给它一个确认键反而会变成
    /// "点了没反应/点了还来"那类问题。
    @ViewBuilder
    private var nudgeSection: some View {
        if !model.proactiveNudges.isEmpty {
            Section {
                ForEach(model.proactiveNudges, id: \.id) { nudge in
                    VStack(alignment: .leading, spacing: 4) {
                        Label(nudge.headline, systemImage: nudgeIcon(nudge.kind))
                            .font(YZTypography.primary)
                        Text(nudge.detail)
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(nudge.actionHint)
                            .font(YZTypography.micro).foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        // V6 证据链：构成这条提醒的那几笔（点开即见来源，INV-16）
                        if !nudge.evidence.isEmpty {
                            DisclosureGroup {
                                ForEach(nudge.evidence, id: \.self) { line in
                                    Text(line).font(YZTypography.meta).foregroundStyle(.secondary)
                                }
                            } label: {
                                Label("这些钱花在哪", systemImage: YZGlyph.listBulletRectangle.symbol)
                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(minHeight: 44)
                }
            } header: {
                Text("语账提醒你")
            }
        }
    }

    private func nudgeIcon(_ kind: ProactiveNudge.Kind) -> String {
        switch kind {
        case .categorySpike: return "chart.line.uptrend.xyaxis"
        case .budgetRunningOut: return "gauge.with.needle"
        case .staleReimbursement: return "doc.text.magnifyingglass"
        case .verifiedSaving: return "checkmark.seal.fill"
        case .paydayPattern: return "banknote"
        case .weekendPattern: return "calendar"
        case .anomalousDay: return "exclamationmark.circle"
        }
    }

    /// 分类预算（进度条 + 一句话结论 + 设置入口）。
    /// 判断"超没超"结合月内进度——月中花 60% 不等于超支，避免误报制造焦虑。
    @ViewBuilder
    private var budgetSection: some View {
        Section {
            if model.budgetStatuses.isEmpty {
                // 空态不再让用户"自己想个数字"——把入口直接指向语账算好的建议
                VStack(alignment: .leading, spacing: 6) {
                    Text("还没有设置额度。语账可以按你最近几个月的实际消费，直接给每个分类一个建议值。")
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                    Button("看看建议") { showBudgetEditor = true }
                        .font(YZTypography.meta)
                        .frame(minHeight: 44)
                }
            } else {
                ForEach(model.budgetStatuses, id: \.categoryID) { status in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            CategoryBadge(name: status.categoryName)
                            Text(status.categoryName)
                            Spacer()
                            Text("\(MoneyText.format(minor: status.spentMinor)) / \(MoneyText.format(minor: status.budgetMinor))")
                                .font(.subheadline).monospacedDigit()
                                .foregroundStyle(status.pace == .over ? .red : .primary)
                        }
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.quaternary)
                                Capsule()
                                    .fill(budgetTint(status.pace).gradient)
                                    .frame(width: max(3, geometry.size.width * min(1, status.usagePercent)))
                                // 月内进度刻度：超过它才叫"偏快"
                                Rectangle()
                                    .fill(.primary.opacity(0.35))
                                    .frame(width: 1.5)
                                    .offset(x: geometry.size.width * min(1, status.monthProgressPercent / 100))
                            }
                        }
                        .frame(height: 6)
                        Text(budgetConclusion(status))
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 3)
                }
            }
            Text("预算只是你设的上限；实际支出永远按账本现算。")
                .font(YZTypography.meta).foregroundStyle(.tertiary)
        } header: {
            HStack {
                Text("分类预算")
                Spacer()
                Button("设置") { showBudgetEditor = true }
                    .font(YZTypography.meta)
                    .frame(minHeight: 44)
            }
        }
    }

    private func budgetTint(_ pace: CategoryBudgetStatus.Pace) -> Color {
        switch pace {
        case .onTrack: return .teal
        case .watch: return .orange
        case .over: return .red
        case .noBudget: return .gray
        }
    }

    private func budgetConclusion(_ status: CategoryBudgetStatus) -> String {
        switch status.pace {
        case .over:
            return "已超预算 \(MoneyText.format(minor: status.overMinor))（按当前节奏月末约 \(MoneyText.format(minor: status.projectedMonthEndMinor))）"
        case .watch:
            return "花得比计划快（月内进度 \(Int(status.monthProgressPercent))%）· 余下每天约 \(MoneyText.format(minor: status.suggestedDailyRemainingMinor))"
        case .onTrack:
            return "节奏正常 · 余下每天约 \(MoneyText.format(minor: status.suggestedDailyRemainingMinor))"
        case .noBudget:
            return ""
        }
    }

    /// 订阅与周期义务（订阅发现：月度成本 + 下次扣费，按时间升序）。
    @ViewBuilder
    private var subscriptionSection: some View {
        let subscriptions = model.subscriptionSummary
        if !subscriptions.isEmpty {
            let total = subscriptions.reduce(Int64(0)) { $0 + $1.monthlyMinor }
            Section("订阅与周期（每月固定 \(MoneyText.format(minor: total))）") {
                ForEach(subscriptions, id: \.name) { subscription in
                    HStack(spacing: 12) {
                        Image(systemName: YZGlyph.repeatCircleFill.symbol)
                            .font(YZTypography.primary)
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(Color.indigo.gradient, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(subscription.name).font(.subheadline)
                            let days = Int(subscription.nextCharge.timeIntervalSinceNow / 86_400)
                            Text(days >= 0 ? "下次扣费 \(days == 0 ? "今天" : "\(days) 天后")" : "待确认")
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(MoneyText.format(minor: subscription.monthlyMinor))/月")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Text("由确定性引擎从你的账本节奏识别（多次同额扣费才会判定为订阅）。")
                    .font(YZTypography.meta).foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - 统计与洞察（账本页核心价值区）

    /// 近 6 个月收支趋势：柱=收入/支出，折线=结余。看的是「趋势」，不是某一笔。
    @ViewBuilder
    private var monthlyTrendSection: some View {
        let series = model.monthlySeries(months: 6)
        if series.contains(where: { $0.incomeMinor > 0 || $0.expenseMinor > 0 }) {
            Section("收支趋势（近 6 个月）") {
                Chart {
                    ForEach(series, id: \.monthStart) { point in
                        BarMark(
                            x: .value("月", point.monthStart, unit: .month),
                            y: .value("金额", Double(point.expenseMinor) / 100)
                        )
                        .position(by: .value("类型", "支出"))
                        .foregroundStyle(Color.orange.gradient)
                        .cornerRadius(3)
                        BarMark(
                            x: .value("月", point.monthStart, unit: .month),
                            y: .value("金额", Double(point.incomeMinor) / 100)
                        )
                        .position(by: .value("类型", "收入"))
                        .foregroundStyle(Color.green.gradient)
                        .cornerRadius(3)
                    }
                    ForEach(series, id: \.monthStart) { point in
                        LineMark(
                            x: .value("月", point.monthStart, unit: .month),
                            y: .value("结余", Double(point.netMinor) / 100)
                        )
                        // 结余 = 净值类指标，与「财务状态 / 净值走势」同一支青色
                        // （此前用 accentColor，同一页里两支青并排会显"脏"）。
                        .foregroundStyle(.teal)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                        .symbol(.circle)
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine().foregroundStyle(.quaternary)
                        AxisValueLabel {
                            if let yuan = value.as(Double.self) { Text(YZMoney.compactYuan(yuan)).font(YZTypography.micro) }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .month)) { value in
                        AxisValueLabel {
                            if let date = value.as(Date.self) {
                                Text("\(Calendar.current.component(.month, from: date))月").font(YZTypography.micro)
                            }
                        }
                    }
                }
                .frame(height: 150)
                // 长按读数：按住任一月读出该月收支与结余（此前只能看柱高估读数）。
                .chartOverlay { proxy in
                    GeometryReader { geo in
                        Rectangle().fill(.clear).contentShape(Rectangle())
                            .gesture(
                                SpatialTapGesture()
                                    .onEnded { value in
                                        if let date = proxy.value(atX: value.location.x, as: Date.self) {
                                            selectedMonth = nearestMonth(to: date, in: series)
                                        } else { selectedMonth = nil }
                                    }
                            )
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("近 6 个月收支趋势")
                .accessibilityValue(
                    series.map { point in
                        let month = Calendar.current.component(.month, from: point.monthStart)
                        return "\(month) 月收入 \(YZMoney.format(minor: point.incomeMinor))、支出 \(YZMoney.format(minor: point.expenseMinor))"
                    }.joined(separator: "；")
                )
                // 读数条：点选/长按后显示该月精确数字，松开前常驻。
                if let month = selectedMonth ?? series.last {
                    let m = Calendar.current.component(.month, from: month.monthStart)
                    HStack(spacing: 14) {
                        Text("\(m) 月").font(YZTypography.meta.weight(.semibold)).foregroundStyle(.primary)
                        legendDot(.green, "收 \(YZMoney.format(minor: month.incomeMinor))")
                        legendDot(.orange, "支 \(YZMoney.format(minor: month.expenseMinor))")
                        legendDot(.teal, "结 \(YZMoney.format(minor: month.netMinor))")
                        Spacer()
                    }
                    .font(YZTypography.meta).foregroundStyle(.secondary)
                    .transition(.opacity)
                } else {
                    HStack(spacing: 14) {
                        legendDot(.green, "收入")
                        legendDot(.orange, "支出")
                        legendDot(Color.accentColor, "结余")
                        Spacer()
                    }
                    .font(YZTypography.meta).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 找离给定日期最近的一个月点（chartOverlay 点击 → 数据点）。
    private func nearestMonth(to date: Date, in series: [MonthlyPoint]) -> MonthlyPoint? {
        series.min { abs($0.monthStart.timeIntervalSince(date)) < abs($1.monthStart.timeIntervalSince(date)) }
    }

    /// 分类环比：占比 + 环比涨跌（涨跌是「洞见」最直接的入口）。
    @ViewBuilder
    private var categoryTrendSection: some View {
        let trends = model.categoryTrends(for: period)
        // 没有上期数据时**不能叫"变化"**：标题「环比上月」配上每行只有「占本期 79%」，
        // 是承诺了一个数据里并不存在的对比（新用户/首月必然遇到）。
        let hasBaseline = trends.contains { $0.changePercent != nil }
        if !trends.isEmpty {
            Section(hasBaseline ? "分类变化（环比\(periodTitle)）" : "分类构成（\(periodName)）") {
                ForEach(trends, id: \.name) { trend in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 10) {
                            CategoryBadge(name: trend.name)
                            Text(trend.name)
                            Spacer()
                            Text(YZMoney.format(minor: trend.currentMinor))
                                .monospacedDigit()
                            if let change = trend.changePercent {
                                Text(String(format: "%+.0f%%", change))
                                    .font(YZTypography.meta.weight(.semibold)).monospacedDigit()
                                    .foregroundStyle(change > 5 ? .orange : (change < -5 ? .green : .secondary))
                            }
                        }
                        // 占比条（一眼看出结构）
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.quaternary)
                                Capsule()
                                    .fill(Color.accentColor.opacity(0.65))
                                    .frame(width: max(3, geo.size.width * min(1, trend.sharePercent / 100)))
                            }
                        }
                        .frame(height: 5)
                        Text(String(format: "占本期 %.0f%%", trend.sharePercent))
                            .font(YZTypography.meta).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                    // 分类下钻：点一行看这笔钱由哪些交易构成（INV-16 证据链）。
                    .contentShape(Rectangle())
                    .onTapGesture {
                        Task { await model.loadEvidence(categoryName: trend.name) }
                    }
                }
            }
        }
    }

    /// 消费节奏：工作日 vs 周末日均（可压缩空间通常在周末）。
    @ViewBuilder
    private var spendingRhythmSection: some View {
        let profile = model.weekdayProfile(for: period)
        if profile.weekdayDailyMinor > 0 || profile.weekendDailyMinor > 0 {
            Section("消费节奏") {
                HStack(spacing: 0) {
                    rhythmCell("工作日日均", profile.weekdayDailyMinor, .teal)
                    rhythmCell("周末日均", profile.weekendDailyMinor, .orange)
                    VStack(spacing: 2) {
                        Text("周末强度").font(YZTypography.meta).foregroundStyle(.secondary)
                        Text(profile.ratio.map { String(format: "%.1f×", $0) } ?? "积累中")
                            .font(.headline).monospacedDigit()
                            .foregroundStyle(profile.ratio == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                    }
                    .frame(maxWidth: .infinity)
                }
                if let ratio = profile.ratio, ratio >= 1.3 {
                    Label("周末日均是工作日的 \(String(format: "%.1f", ratio)) 倍——这里是可压缩空间",
                          systemImage: YZGlyph.sparkles.symbol)
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 异常支出日：显著高于你日常水平的单日（冷启动不出强异常）。
    @ViewBuilder
    private var anomalySection: some View {
        let anomalies = model.anomalousDays(for: period)
        if !anomalies.isEmpty {
            Section("异常支出日") {
                ForEach(anomalies, id: \.day) { anomaly in
                    HStack(spacing: 12) {
                        Image(systemName: YZGlyph.exclamationmarkTriangleFill.symbol)
                            .font(YZTypography.meta)
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Color.orange.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            // 纯视觉强调（异常日有文字标题），不重复朗读
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Self.dayLabel(anomaly.day)).font(.subheadline)
                            Text("日常约 \(MoneyText.format(minor: anomaly.baselineMinor)) · 当日 \(String(format: "%.1f", anomaly.multiple)) 倍")
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(MoneyText.format(minor: anomaly.amountMinor))
                            .monospacedDigit().foregroundStyle(.orange)
                    }
                    // 异常日下钻：点一行看这一天每一笔构成（INV-16 证据链）。
                    .contentShape(Rectangle())
                    .onTapGesture {
                        Task { await model.loadEvidence(onDay: anomaly.day) }
                    }
                }
            }
        }
    }

    /// 消费去向：钱花在哪几家（Top 商户）。
    @ViewBuilder
    private var merchantRankSection: some View {
        let ranks = model.topMerchants(for: period)
        if !ranks.isEmpty {
            Section("消费去向") {
                ForEach(Array(ranks.enumerated()), id: \.element.name) { index, rank in
                    HStack(spacing: 12) {
                        Text("\(index + 1)")
                            .font(.caption.weight(.bold)).monospacedDigit()
                            .foregroundStyle(index == 0 ? .orange : .secondary)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(rank.name).font(.subheadline)
                            Text("\(rank.count) 笔").font(YZTypography.meta).foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Text(MoneyText.format(minor: rank.amountMinor))
                            .monospacedDigit()
                    }
                }
            }
        }
    }

    /// 累计结余曲线：储蓄是一点点攒起来的，看的是形状。
    @ViewBuilder
    private var savingsCurveSection: some View {
        let curve = model.savingsCurve(for: period)
        if curve.count > 1 {
            Section("累计结余") {
                Chart(curve, id: \.day) { point in
                    AreaMark(
                        x: .value("日期", point.day),
                        y: .value("累计", Double(point.cumulativeMinor) / 100)
                    )
                    .foregroundStyle(
                        LinearGradient(colors: [Color.accentColor.opacity(0.28), Color.accentColor.opacity(0.02)],
                                       startPoint: .top, endPoint: .bottom)
                    )
                    LineMark(
                        x: .value("日期", point.day),
                        y: .value("累计", Double(point.cumulativeMinor) / 100)
                    )
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine().foregroundStyle(.quaternary)
                        AxisValueLabel {
                            if let yuan = value.as(Double.self) { Text(YZMoney.compactYuan(yuan)).font(YZTypography.micro) }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { value in
                        AxisValueLabel {
                            if let date = value.as(Date.self) {
                                Text("\(Calendar.current.component(.month, from: date))/\(Calendar.current.component(.day, from: date))")
                                    .font(YZTypography.micro)
                            }
                        }
                    }
                }
                .frame(height: 120)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("累计结余曲线")
                .accessibilityValue(curve.last.map { "期末累计 \(YZMoney.format(minor: $0.cumulativeMinor))" } ?? "暂无数据")
                if let last = curve.last {
                    Text("期末累计 \(MoneyText.format(minor: last.cumulativeMinor))")
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var periodTitle: String {
        switch period {
        case .month: return "上月"
        case .last30: return "前 30 天"
        case .year: return "去年同期"
        }
    }

    /// 当前期自身的名字（与"对比期"区分：一期一对比，两个名字都要有）。
    private var periodName: String {
        switch period {
        case .month: return "本月"
        case .last30: return "近 30 天"
        case .year: return "今年"
        }
    }

    private func legendDot(_ color: Color, _ title: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(title)
        }
    }

    private func rhythmCell(_ title: String, _ minor: Int64, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text(title).font(YZTypography.meta).foregroundStyle(.secondary)
            Text(minor > 0 ? YZMoney.format(minor: minor) : "—")
                .font(.headline).monospacedDigit().foregroundStyle(color)
        }
        .frame(maxWidth: .infinity)
    }

    static func dayLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 EEEE"
        return formatter.string(from: date)
    }

    private func summaryCell(_ label: String, _ minor: Int64, _ color: Color) -> some View {
        VStack(spacing: 2) {
            Text(label).font(YZTypography.meta).foregroundStyle(.secondary)
            // 数字变化（切周期 / 记完一笔）走滚动过渡：直接换掉会"啪"一下，
            // 顿挫感多半来自这类突变，而不是动画不够多。
            Text(YZMoney.format(minor: minor))
                .font(.headline).monospacedDigit().foregroundStyle(color)
                .contentTransition(.numericText())
        }
        .frame(maxWidth: .infinity)
    }

    /// 切换「概览/分析/明细」与「本月/近 30 天/今年」时的整体过渡：
    /// 让内容随之淡入，而不是整屏瞬间替换（这是"顺不顺"最直接的来源）。
    private var contentTransitionKey: String {
        "\(scope.rawValue)-\(period.rawValue)-\(model.ledgerVersion)-\(model.analysisVersion)"
    }

    // MARK: - 事件时间线（docs/47 §5：Financial Record 主视图）

    /// 最近若干天的事件时间线（最多 3 天 / 15 行，其余走「查看全部」）。
    @ViewBuilder
    private var eventTimelineSection: some View {
        let days = LedgerEventTimelineBuilder.days(
            transactions: model.transactions,
            categoryNames: model.categoryNameByID,
            merchantNames: model.merchantNames,
            currency: .cny,
            calendar: Calendar.current
        )
        if days.isEmpty {
            Section {
                YZEmptyState(
                    icon: .ledger, title: "还没有事件",
                    detail: "回首页说一句「咖啡 35」，或到「我的 → 数据与隐私」导入账单，账本就会开始记事件。"
                )
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
        } else {
            ForEach(Array(days.prefix(3).enumerated()), id: \.offset) { _, day in
                Section {
                    ForEach(Array(day.rows.prefix(8).enumerated()), id: \.offset) { _, row in
                        Button { model.detailTransaction = row.transaction } label: { timelineRow(row) }
                            .buttonStyle(.plain)
                    }
                } header: {
                    HStack {
                        Text(DateFormatter.dayHeader.string(from: day.day))
                        Spacer()
                        Text("当日净额 " + YZMoney.format(minor: day.netMinor))
                            .monospacedDigit()
                            .foregroundStyle(day.netMinor >= 0 ? YZSemanticColor.foreground(.healthy) : .secondary)
                    }
                    .font(YZTypography.meta)
                }
            }
            Section {
                NavigationLink {
                    AllTransactionsScreen()
                } label: {
                    Label("查看全部 \(model.transactions.count) 笔", systemImage: YZIconName.audit.symbol)
                        .frame(minHeight: 44)
                }
            }
        }
    }

    /// 一行事件：类型图标（语义色）+ 商户/对象优先 + 类别/类型次级 + 右对齐等宽金额。
    private func timelineRow(_ row: LedgerTimelineRow) -> some View {
        HStack(spacing: 12) {
            YZIcon(row.kind.icon, size: 14, tint: YZSemanticColor.foreground(row.kind.level), decorative: true)
                .frame(width: 30, height: 30)
                .background(YZSemanticColor.tint(row.kind.level), in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(row.primary)
                    .font(YZTypography.primary)
                    .strikethrough(row.isCorrected)
                    .foregroundStyle(row.isCorrected ? Color.secondary : Color.primary)
                Text(row.secondary + (row.isCorrected ? " · 已更正" : ""))
                    .font(YZTypography.micro)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(row.amountText)
                .font(YZTypography.primary.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(
                    row.isCorrected ? Color.secondary : (row.kind == .income ? Color.green : Color.primary)
                )
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.kind.title)：\(row.primary)，\(row.secondary)，\(row.amountText)")
    }

    @ViewBuilder
    private func transactionRow(_ tx: YuzhangDomain.Transaction) -> some View {
        // 统一走 TransactionListBuilder.amountText：符号口径（收入 +、支出 −、转账不带）只定义一次。
        // 此前这里自己拼 sign + 金额，于是同一笔账在「明细」里是「¥45」、
        // 点「查看全部」进全部交易页又变成「−¥45」——差一次点击，两种写法。
        let amountText = TransactionListBuilder.amountText(tx)
        let amountColor: Color = tx.type == .income ? .green : .primary
        // 已更正（删除/冲销）的记录仍然可见但明确标注：
        // 直接隐藏会让用户以为"没生效"，也不利于回查——账本要可审计。
        let isCorrected = tx.financialStatus != .active
        HStack(spacing: 12) {
            Image(systemName: typeSymbol(tx.type))
                .font(YZTypography.primary)
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(typeTint(tx.type).gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(typeLabel(tx.type)).font(.subheadline)
                    if isCorrected {
                        Text(tx.financialStatus == .deleted ? "已删除" : "已冲销")
                            .font(YZTypography.meta.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.18), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                }
                Text(DateFormatter.short.string(from: tx.occurredAt))
                    .font(YZTypography.meta).foregroundStyle(.secondary)
            }
            Spacer()
            Text(amountText)
                .monospacedDigit()
                .foregroundStyle(amountColor)
        }
        .opacity(isCorrected ? 0.45 : 1)
    }

    private func typeSymbol(_ type: TransactionType) -> String {
        switch type {
        case .expense: return "arrow.up.right"
        case .income: return "arrow.down.left"
        case .transfer: return "arrow.left.arrow.right"
        case .refund: return "arrow.uturn.left"
        case .adjustment: return "scalemass"
        }
    }

    private func typeTint(_ type: TransactionType) -> Color {
        switch type {
        case .expense: return .teal
        case .income: return .green
        case .transfer: return .blue
        case .refund: return .orange
        case .adjustment: return .gray
        }
    }

    private func typeLabel(_ type: TransactionType) -> String {
        switch type {
        case .expense: return "支出"
        case .income: return "收入"
        case .transfer: return "转账"
        case .refund: return "退款"
        case .adjustment: return "余额校准"
        }
    }

}

// MARK: - Me Tab

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - 提醒真实调度（UNUserNotificationCenter 实现 ReminderSchedulingPort）

struct UserNotificationReminderPort: ReminderSchedulingPort {
    func schedule(title: String, at date: Date) async throws -> String {
        let center = UNUserNotificationCenter.current()
        try await center.requestAuthorization(options: [.alert, .sound])
        let content = UNMutableNotificationContent()
        content.title = "语账提醒"
        content.body = title
        let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        let id = UUID().uuidString
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        try await center.add(request)
        return id
    }

    /// 每周摘要：**固定标识符 + 每周重复**。
    /// 之前是"下一次周日 + 只响一次 + 随机 ID"——名不副实（一辈子只响一次），
    /// 且重复开启会叠加多条、关了也取消不掉（没有 ID 可取消）。
    /// - Parameter body: 通知正文。传 nil 用中性文案。
    ///   用**同一个固定标识符**排程 → 再次调用是**覆盖**，不会叠加。
    func scheduleWeekySummary(body: String? = nil) async throws {
        let center = UNUserNotificationCenter.current()
        let granted = try await center.requestAuthorization(options: [.alert, .sound])
        // 权限被拒时**必须抛**：此前 `try?` 会吞掉它，开关显示"已开启"但通知永远不来
        guard granted else { throw NotificationPermissionError.denied }
        let content = UNMutableNotificationContent()
        content.title = "语账"
        content.body = body ?? WeeklySummaryContent.generic.body
        let trigger = UNCalendarNotificationTrigger(
            dateMatching: WeeklySummarySchedule.triggerComponents(), repeats: true
        )
        try await center.add(UNNotificationRequest(
            identifier: WeeklySummarySchedule.identifier, content: content, trigger: trigger
        ))
    }

    func cancelWeeklySummary() {
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: [WeeklySummarySchedule.identifier])
    }

    /// 每日简报：**固定标识符**（同一天重复调用是覆盖而不是叠加），推在下一次 9:00。
    ///
    /// `title` 是通知标题行（锁屏上最醒目的一行），`body` 是可选解释。
    /// 分开传的理由：AI 洞察的 headline 与 detail 天然是这两段，
    /// 而规则简报只有一句话——两者都要能落到同一套通知里。
    func scheduleDailyBrief(
        title: String, body: String? = nil, at date: Date, identifier: String
    ) async throws {
        let center = UNUserNotificationCenter.current()
        let granted = try await center.requestAuthorization(options: [.alert, .sound])
        guard granted else { throw NotificationPermissionError.denied }
        let content = UNMutableNotificationContent()
        content.title = "语账"
        // 标题行放结论（最长一行够读），解释放正文；没有解释时退回用结论当正文（老行为）。
        content.body = body.map { "\(title)\n\($0)" } ?? title
        let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
    }

    /// 当前系统通知授权状态（界面据此如实说明"通知会不会真的送达"）。
    func notificationAuthorizationDenied() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .denied
    }

    /// 秘书开口（U3）：控制塔判为 urgentAlert 的干预**立即**推送。
    /// 与定时简报的区别：这是"现在就该知道的事"（现金击穿风险级），
    /// 不等 9:00。identifier 固定含 episodeKey（同一条不叠加），userInfo 带
    /// 分型路由——点击直达对应页面，不再一律跳周报。
    func pushUrgentNow(title: String, body: String, episodeKey: String, route: String) async throws {
        let center = UNUserNotificationCenter.current()
        let granted = try await center.requestAuthorization(options: [.alert, .sound])
        guard granted else { throw NotificationPermissionError.denied }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = [NotificationRoute.userInfoKey: route]
        // 2 秒后弹出：立即（0s）偶发被系统吞，2s 是实测可靠下限
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 2, repeats: false)
        let identifier = "yuzhang.urgent.\(episodeKey)"
        try await center.add(UNNotificationRequest(
            identifier: identifier, content: content, trigger: trigger
        ))
    }
}


// MARK: - Evidence 下钻（INV-16：每条结论可追溯到交易）

struct EvidenceTitle: Identifiable {
    let value: String
    var id: String { value }
}

struct EvidenceSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let transactions: [YuzhangDomain.Transaction]

    var body: some View {
        NavigationStack {
            List {
                ForEach(transactions, id: \.id) { tx in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tx.note ?? tx.type.rawValue).font(.subheadline)
                            Text(DateFormatter.short.string(from: tx.occurredAt))
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(YZMoney.format(minor: tx.amount.minorUnits))
                            .monospacedDigit()
                    }
                }
                if transactions.isEmpty {
                    Text("该分类本月暂无交易").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("「\(title)」明细")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}


// MARK: - 交易详情（元数据编辑；金额/方向不可就地改——删除重记）

struct TransactionBox: Identifiable {
    let value: YuzhangDomain.Transaction
    var id: UUID { value.id.rawValue }
}

/// 待确认草稿的单笔编辑器。
/// 必要性：队列卡片此前只把 `editingDraftID` 赋值却没有任何 sheet 承载它——
/// 用户点了草稿"什么都没发生"，这是与"提示 2 笔却点不开"同一类的半成品交互。
struct DraftEditorSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let entry: AppModel.PendingDraft

    @State private var amountText = ""
    @State private var categoryID: CategoryID?
    @State private var accountID: AccountID?
    /// 记账日期。**必须能改**：补记昨天/前天忘了的账是刚需，
    /// 而"说得出昨天"只是其中一半情况（想不起来说、或说的是"上周五"这种没解析出来的说法时，就要靠这里）。
    @State private var date = Date()
    @State private var loaded = false

    private var amountMinor: Int64? {
        let trimmed = amountText.replacingOccurrences(of: ",", with: "")
        guard let yuan = Double(trimmed), yuan > 0 else { return nil }
        // 安全换算：超范围返回 nil → 发送按钮保持禁用，而不是越界 trap。
        return YuanConversion.minorUnits(fromYuan: yuan)
    }

    /// 支出分类（草稿默认是支出；收入草稿由识别结果决定）。
    private var categoryOptions: [CategoryRecord] {
        model.categories.filter { $0.kind == (entry.draft.type == .income ? .income : .expense) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("识别结果") {
                    LabeledContent("商户", value: entry.draft.extraction.merchant ?? "—")
                    HStack {
                        Text("金额")
                        Spacer()
                        TextField("0.00", text: $amountText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                    }
                }
                Section {
                    DatePicker("日期", selection: $date, displayedComponents: [.date])
                        .frame(minHeight: 44)
                    // 「昨天」是补记最高频的一天（今天想起昨天的事），所以给一个一键；
                    // 再给「今天」是为了点错了能退回来。
                    HStack(spacing: 12) {
                        Button("昨天") { date = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? date }
                        Button("前天") { date = Calendar.current.date(byAdding: .day, value: -2, to: Date()) ?? date }
                        Button("今天") { date = Date() }
                        Spacer()
                    }
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
                } header: {
                    Text("日期")
                } footer: {
                    Text("忘了记的可以补到这里。日期决定它算进哪个月的统计。")
                }
                Section("分类与账户") {
                    Picker("分类", selection: $categoryID) {
                        Text("未分类").tag(CategoryID?.none)
                        ForEach(categoryOptions, id: \.id) { category in
                            Text(category.name).tag(CategoryID?.some(category.id))
                        }
                    }
                    Picker("账户", selection: $accountID) {
                        Text("默认账户").tag(AccountID?.none)
                        ForEach(model.accounts, id: \.id) { account in
                            Text(account.name).tag(AccountID?.some(account.id))
                        }
                    }
                }
                // 重复记账：用户说过"每个月15号都还"这类话时，明确告诉他"以后会自动记"，
                // 并允许当场关掉——自动记账必须建立在用户知情之上。
                Section {
                    if entry.isFromPlan {
                        Label("这一笔是按重复计划自动生成的，确认后才进账本。", systemImage: YZGlyph.arrowTriangle2Circlepath.symbol)
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    } else if let detected = model.detectedRecurrence(for: entry.draft, raw: entry.raw) {
                        Toggle(isOn: Binding(
                            get: { !model.recurrenceOptOut.contains(entry.id) && detected.isExplicit },
                            set: { on in
                                if on { model.recurrenceOptOut.remove(entry.id) } else { model.recurrenceOptOut.insert(entry.id) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("以后\(detected.cadence.summary)自动记一笔")
                                Text(detected.isExplicit
                                     ? "来自你的原话「\(detected.evidence)」。这一笔算本期，下期起自动生成待确认的一笔"
                                     : "看起来像固定支出（命中「\(detected.evidence)」），默认不开启，需要就打开")
                                    .font(YZTypography.micro).foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text("这次没有识别到重复。想让它每月自动记，在输入里说明「每月X号」，或记完后到「我的 · 重复记账」里添加。")
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("重复")
                }
                Section {
                    Button {
                        guard let amountMinor else { model.notice("金额要大于 0", isError: true); return }
                        model.updatePendingDraft(
                            entry.id, amountMinor: amountMinor, categoryID: categoryID,
                            accountID: accountID, date: date
                        )
                        model.notice("已修改这一笔")
                        dismiss()
                    } label: {
                        Text("保存这一笔").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        guard let amountMinor else { model.notice("金额要大于 0", isError: true); return }
                        model.updatePendingDraft(
                            entry.id, amountMinor: amountMinor, categoryID: categoryID,
                            accountID: accountID, date: date
                        )
                        Task {
                            await model.confirmPendingDraft(entry.id)
                            dismiss()
                        }
                    } label: {
                        Text("保存并记账").frame(maxWidth: .infinity, minHeight: 44)
                    }

                    Button(role: .destructive) {
                        model.discardDraft(entry.id)
                        dismiss()
                    } label: {
                        Text("不记这笔").frame(maxWidth: .infinity, minHeight: 44)
                    }
                } footer: {
                    Text("不确认就不会进账本。识别原文见下方，可据此核对金额。")
                }
                if !entry.raw.isEmpty {
                    Section("识别原文") {
                        Text(entry.raw)
                            .font(YZTypography.micro)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .navigationTitle("确认这一笔")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .onAppear {
                guard !loaded else { return }
                loaded = true
                amountText = String(format: "%.2f", Double(entry.draft.resolvedAmount?.minorUnits ?? 0) / 100)
                categoryID = entry.draft.resolvedCategoryID
                accountID = entry.draft.resolvedAccountID
                // **预填解析出的日期**：用户说「昨天停车费」时，这里要显示昨天——
                // 而不是空白或今天（否则他一打开就以为没识别出来）。
                date = entry.draft.resolvedDate ?? Date()
            }
        }
    }
}

struct TransactionDetailSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let transaction: YuzhangDomain.Transaction
    @State private var note: String = ""
    @State private var categoryID: CategoryID?
    @State private var showCorrection = false
    @State private var correctionMode: CorrectionMode = .delete
    @State private var correctionReason = ""
    // 可编辑字段（初始化为现值）
    @State private var editType: TransactionType = .expense
    @State private var editAmountText: String = ""
    @State private var editDate: Date = Date()
    @State private var loaded = false
    @State private var correctedAmountText: String = ""

    private func applyFxCorrection() async {
        let trimmed = correctedAmountText.replacingOccurrences(of: ",", with: "")
        // 校正的是**折算后**金额，币种是 effectCurrency（入账账户币种），按其精度换算。
        let effectCode = transaction.effectCurrency ?? transaction.amount.currency
        guard let minor = YuanConversion.minorUnits(fromText: trimmed, scale: effectCode.minorUnitScale),
              minor > 0 else { return }
        await model.correctEffectAmount(transaction.id, correctedMinor: minor)
        dismiss()
    }

    static func sourceLabel(_ source: TransactionSource) -> String {
        switch source {
        case .voice: return "语音"
        case .text: return "文字"
        case .manual: return "手动"
        case .siri: return "Siri"
        case .receipt: return "小票识别"
        case .recurring: return "按重复计划生成"
        case .importing: return "账单导入"
        }
    }

    static func typeLabel(_ type: TransactionType) -> String {
        switch type {
        case .expense: return "支出"
        case .income: return "收入"
        case .transfer: return "转账"
        case .refund: return "退款"
        case .adjustment: return "余额校准"
        }
    }

    private var amendment: TransactionAmendment? {
        let trimmed = editAmountText.replacingOccurrences(of: ",", with: "")
        // 按交易币种精度换算（C-35）：日元 500 就是 500 个最小单位，不能 ×100。
        guard let minor = YuanConversion.minorUnits(
            fromText: trimmed, scale: transaction.amount.currency.minorUnitScale
        ) else { return nil }
        return TransactionAmendment(
            type: editType, amountMinor: minor, currency: transaction.amount.currency,
            accountID: transaction.accountID,
            destinationAccountID: editType == .transfer ? transaction.destinationAccountID : nil,
            categoryID: categoryID, merchantID: transaction.merchantID,
            occurredAt: editDate,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : note
        )
    }

    /// 唯一的保存动作。「保存」按钮此前有两个：底部那个改金额，右上角那个只改分类/备注——
    /// 用户改了金额点右上角，改动被静默丢弃（这就是"历史支出无法修改"的根因）。
    /// 现在无论从哪按，都按同一逻辑落库：动了金额/时间/类型就冲销重记，只动分类备注就原地更新。
    private func saveEverything() async {
        guard let amendment, amendment.amountMinor > 0 else {
            model.session.fail("金额要大于 0")
            return
        }
        if amendment.differs(from: transaction) {
            await model.amendTransaction(transaction.id, to: amendment)
        } else {
            await model.updateTransactionMetadata(
                transaction, categoryID: categoryID,
                note: note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : note
            )
        }
        dismiss()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("类型", selection: $editType) {
                        ForEach([TransactionType.expense, .income, .transfer], id: \.self) { type in
                            Text(Self.typeLabel(type)).tag(type)
                        }
                    }
                    HStack {
                        Text("金额")
                        Spacer()
                        TextField("0.00", text: $editAmountText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                    }
                    DatePicker("时间", selection: $editDate, displayedComponents: [.date, .hourAndMinute])
                } header: {
                    Text("可修改")
                } footer: {
                    // 讲清"能改"与"怎么改"——账本历史不重写，但用户不必自己删了重记
                    Text("修改会保留原记录（冲销 + 按新值重记一笔），账本历史仍可追溯。")
                }
                // 溯源：这笔怎么来的、原话是什么、小票长什么样。
                // 用户反馈"点开也没保存原始的输入（语音和图片），做不到追溯和手动修正"——
                // 没有这一块，看到金额不对时无从判断是识别错了还是当时说错了。
                Section {
                    LabeledContent("来源", value: Self.sourceLabel(transaction.source))
                    if let raw = transaction.rawInput, !raw.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("原始输入").font(YZTypography.meta).foregroundStyle(.secondary)
                            Text(raw)
                                .font(YZTypography.primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if let path = transaction.receiptPath,
                       let url = AppModel.receiptImageURL(named: path),
                       // **降采样解码**：`UIImage(contentsOfFile:)` 会把整张图解进内存
                       // （4800 万像素 HEIC 足以在低内存设备上触发 OOM）；
                       // 这一行只需要 220pt 高的预览，没必要解全图。
                       let cgImage = ReceiptImageNormalizer.downsampledCGImage(contentsOf: url, maxPixel: 1_600) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("小票原图").font(YZTypography.meta).foregroundStyle(.secondary)
                            Image(decorative: cgImage, scale: 1)
                                .resizable()
                                .scaledToFit()
                                .frame(maxHeight: 220)
                                .clipShape(RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
                        }
                    }
                } header: {
                    Text("这笔是怎么来的")
                } footer: {
                    if transaction.rawInput == nil, transaction.receiptPath == nil {
                        Text("这笔没有留下原始输入（可能是早前版本记的或导入的账）。")
                    }
                }
                Section("分类与备注") {
                    Picker("分类", selection: $categoryID) {
                        Text("未分类").tag(CategoryID?.none)
                        ForEach(model.categories, id: \.id) { category in
                            Text(category.name).tag(CategoryID?.some(category.id))
                        }
                    }
                    TextField("备注", text: $note, axis: .vertical)
                }
                // U5 单笔汇率校正：外币交易显示快照折算 vs 银行实际入账。
                if transaction.amount.currency != .cny,
                   let snapshotEffect = transaction.effectAmountMinor {
                    Section {
                        LabeledContent("原币金额", value: MoneyText.format(minor: transaction.amount.minorUnits, currencyCode: transaction.amount.currency.rawValue, minorUnitScale: transaction.amount.currency.minorUnitScale))
                        if let rate = transaction.fxRate {
                            LabeledContent("汇率快照", value: String(format: "%.6f", NSDecimalNumber(decimal: rate).doubleValue))
                        }
                        // 折算金额的币种是**入账账户币种**（effectCurrency），不是恒为人民币。
                        let effectCode = transaction.effectCurrency ?? .cny
                        LabeledContent("折算金额", value: MoneyText.format(
                            minor: snapshotEffect,
                            currencyCode: effectCode.rawValue,
                            minorUnitScale: effectCode.minorUnitScale
                        ))
                        if let corrected = transaction.correctedEffectAmountMinor {
                            LabeledContent("已校正", value: MoneyText.format(
                                minor: corrected,
                                currencyCode: effectCode.rawValue,
                                minorUnitScale: effectCode.minorUnitScale
                            ))
                        }
                        HStack {
                            Text("银行实际入账")
                            Spacer()
                            TextField("金额", text: $correctedAmountText)
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .monospacedDigit()
                                .frame(width: 120)
                        }
                        Button {
                            Task { await applyFxCorrection() }
                        } label: {
                            Text("校正入账金额").frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(correctedAmountText.isEmpty)
                    } footer: {
                        Text("银行账单里的实际汇率常含货币转换费（如 1.5%），与中间价不同。改这里只影响这笔的入账金额与统计，不改汇率快照。")
                    }
                }
                Section {
                    Button { Task { await saveEverything() } } label: {
                        Text("保存修改").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(amendment == nil)
                }
                Section {
                    Button(role: .destructive) {
                        correctionReason = ""
                        correctionMode = .delete
                        showCorrection = true
                    } label: {
                        Label("删除（这笔没发生）", systemImage: YZGlyph.trash.symbol)
                            .frame(minHeight: 44)
                    }
                    Button {
                        correctionReason = ""
                        correctionMode = .reverse
                        showCorrection = true
                    } label: {
                        Label("冲销（记错了，重新记）", systemImage: YZGlyph.arrowUturnBackward.symbol)
                            .frame(minHeight: 44)
                    }
                } footer: {
                    Text("整笔记错了就删除，只有部分不对就直接在上面改。两者都不会计入统计，原记录仍可回溯。")
                }
            }
            .navigationTitle("交易详情")
            .onAppear {
                guard !loaded else { return }
                loaded = true
                editType = transaction.type
                // 按交易自己的币种精度回填（JPY 500 → "500"，不是 "5.00"）。
                let scale = transaction.amount.currency.minorUnitScale
                var factor = 1.0
                for _ in 0..<scale { factor *= 10 }
                editAmountText = String(format: "%.\(scale)f", Double(transaction.amount.minorUnits) / factor)
                editDate = transaction.occurredAt
                note = transaction.note ?? ""
                categoryID = transaction.categoryID
            }
            .alert(correctionMode == .delete ? "删除这笔？" : "冲销这笔？", isPresented: $showCorrection) {
                TextField("原因（可选）", text: $correctionReason)
                Button("取消", role: .cancel) {}
                Button(correctionMode == .delete ? "删除" : "冲销", role: .destructive) {
                    Task {
                        await model.correct(transactionID: transaction.id, mode: correctionMode, reason: correctionReason)
                        dismiss()
                    }
                }
            } message: {
                Text(correctionMode.explanation)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await saveEverything() } }
                        .disabled(amendment == nil)
                }
            }
        }
    }
}


// MARK: - 本周回顾（WeeklyReviewEngine 的产品面，30 秒读完）

struct WeeklyReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model
    /// nil = **账本不完整**：周报里有真金额，残缺数据算出的环比/结余会是错的
    /// （与首页「可放心花」同一原则——宁可不给，也不给错的）。
    let review: WeeklyReview?

    var body: some View {
        NavigationStack {
            Group {
                if let review {
                    List {
                        // U5 秘书归纳：云端可用时的一段贴心总结（数字全部来自周报本身，
                        // 防火墙验证；无云端 = 不显示，周报本来就有数字）。
                        if let intro = model.weeklyVoiceIntro {
                            Section {
                                Text(intro).font(.subheadline)
                            }
                        }
                        ForEach(review.sections, id: \.title) { section in
                            Section(section.title) {
                                ForEach(section.lines, id: \.self) { line in
                                    Text(line).font(.subheadline)
                                }
                            }
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "账本数据不完整",
                        systemImage: YZGlyph.exclamationmarkTriangle.symbol,
                        description: Text("有一部分账目暂时读不出来，周报需要完整数据才算得准。修复后重试。")
                    )
                }
            }
            .navigationTitle("本周回顾")
            .navigationBarTitleDisplayMode(.inline)
            .task { await model.loadWeeklyVoiceIntro(review) }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}


/// 分类预算编辑：只列支出分类，输入"每月上限"（元）。留空即清除。
/// 设计取舍：不做多级预算/结转/模板——那会背离"复杂留给我们、简单留给用户"。
struct BudgetEditorSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var drafts: [CategoryID: String] = [:]
    @FocusState private var focused: CategoryID?

    private var expenseCategories: [CategoryRecord] {
        model.categories.filter { $0.kind == .expense }
    }

    var body: some View {
        NavigationStack {
            List {
                // **建议在前**：用户不必知道"合理数是多少"，只需核对与采纳。
                // 这是把"逐个手填"变成"核对一次"的地方（用户原话：
                // "点开每一步设置分项设置预算，和整体 app 自动、智能不匹配"）。
                if let plan = model.budgetSuggestionPlan {
                    Section {
                        if plan.suggestions.isEmpty {
                            Text("还没有足够的历史给出建议——记满两个月消费，语账就会按你的实际情况给额度。")
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        } else {
                            ForEach(plan.suggestions, id: \.categoryID) { suggestion in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 10) {
                                        CategoryBadge(name: suggestion.categoryName)
                                        Text(suggestion.categoryName)
                                        Spacer()
                                        Text("\(MoneyText.format(minor: suggestion.suggestedMinor))/月")
                                            .font(.subheadline).monospacedDigit()
                                        Button("采纳") {
                                            Task { await model.adoptBudgetSuggestion(suggestion) }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .frame(minHeight: 44)
                                    }
                                    // 每条建议都要能解释依据（用户要能核对，而不是"AI 说了算"）
                                    Text(suggestion.explanation + "（把握度 \(Int(suggestion.confidence * 100))%）")
                                        .font(YZTypography.micro).foregroundStyle(.secondary)
                                }
                                .frame(minHeight: 44)
                            }
                            Button {
                                Task { await model.adoptAllBudgetSuggestions() }
                            } label: {
                                Label("全部采纳（合计 \(MoneyText.format(minor: plan.totalSuggestedMinor))/月）",
                                      systemImage: YZGlyph.wandAndStars.symbol)
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    } header: {
                        Text("语账的建议")
                    } footer: {
                        if let note = plan.note {
                            Text(note).font(YZTypography.meta)
                        } else {
                            Text("依据是最近 3 个月里有消费月份的中位水平，并已按「收入 − 目标月供」核对过合计。")
                                .font(YZTypography.meta)
                        }
                    }
                }
                Section {
                    ForEach(expenseCategories, id: \.id) { category in
                        HStack(spacing: 12) {
                            CategoryBadge(name: category.name)
                            Text(category.name)
                            Spacer()
                            TextField("未设置", text: binding(for: category.id))
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .monospacedDigit()
                                .frame(maxWidth: 120)
                                .focused($focused, equals: category.id)
                            Text("元/月").font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                    }
                } header: {
                    Text("手动微调")
                } footer: {
                    Text("建议不合意时可以自己改；留空表示不设上限（语账不会替你假设）。")
                }
            }
            .navigationTitle("每月预算")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Task {
                            for category in expenseCategories {
                                let text = drafts[category.id] ?? ""
                                let yuan = Int64(text.trimmingCharacters(in: .whitespaces))
                                let existing = model.categoryBudgets.first { $0.categoryID == category.id }
                                if let yuan, yuan > 0 {
                                    if existing?.monthlyMinor != YuanConversion.minorUnits(fromYuanInt: yuan) {
                                        await model.setCategoryBudget(category.id, monthlyYuan: yuan)
                                    }
                                } else if existing != nil {
                                    await model.setCategoryBudget(category.id, monthlyYuan: nil)
                                }
                            }
                            dismiss()
                        }
                    }
                }
            }
            .onAppear {
                for budget in model.categoryBudgets {
                    drafts[budget.categoryID] = String(budget.monthlyMinor / 100)
                }
            }
        }
    }

    private func binding(for id: CategoryID) -> Binding<String> {
        Binding(
            get: { drafts[id] ?? "" },
            set: { drafts[id] = $0 }
        )
    }
}


// MARK: - 下钻子页（长列表移出索引页）

/// 分类管理：重命名 / 删除。索引页只保留入口，避免 27 行把「我的」拉得很长。
struct CategoryManagerScreen: View {
    @Environment(AppModel.self) private var model
    @State private var renameTarget: CategoryRecord?
    @State private var renameText = ""
    @State private var showCreate = false
    @State private var newName = ""
    @State private var newKind: CategoryKind = .expense

    private var expenseCategories: [CategoryRecord] { model.categories.filter { $0.kind == .expense } }
    private var incomeCategories: [CategoryRecord] { model.categories.filter { $0.kind == .income } }

    var body: some View {
        List {
            Section {
                ForEach(expenseCategories, id: \.id) { category in row(category) }
            } header: {
                Text("支出分类（\(expenseCategories.count)）")
            }
            Section {
                ForEach(incomeCategories, id: \.id) { category in row(category) }
            } header: {
                Text("收入分类（\(incomeCategories.count)）")
            } footer: {
                // 左滑/右滑是 iOS 惯例，但**发现不了就等于没有**（用户报过"这里也做不了编辑"），
                // 所以：右上角给显式「新增」，每行也给显式「编辑」按钮。
                Text("左滑或点「编辑」重命名，右滑删除。删除后该分类的交易会归入「其他」，账本不丢数据。")
            }
        }
        .navigationTitle("分类")
        // 显式入口：此前只能新建不了（store 有 rename/delete 但没有 create 的界面）
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showCreate = true } label: { Label("新增分类", systemImage: YZGlyph.plus.symbol) }
            }
        }
        .alert("新增分类", isPresented: $showCreate) {
            TextField("分类名（例如：咖啡）", text: $newName)
            Picker("类型", selection: $newKind) {
                Text("支出").tag(CategoryKind.expense)
                Text("收入").tag(CategoryKind.income)
            }
            Button("取消", role: .cancel) { newName = "" }
            Button("添加") {
                let name = newName
                newName = ""
                Task { await model.createCategory(name: name, kind: newKind) }
            }
            .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
        } message: {
            Text("支出与收入分开；重名会被拒绝（否则「按名字找分类」就不确定了）。")
        }
        .alert("重命名分类", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("分类名", text: $renameText)
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("保存") {
                if let target = renameTarget {
                    Task { await model.renameCategory(target, to: renameText) }
                }
                renameTarget = nil
            }
        }
    }

    private func row(_ category: CategoryRecord) -> some View {
        HStack(spacing: 12) {
            CategoryBadge(name: category.name)
            Text(category.name)
            Spacer()
            // 每行一个显式「编辑」：滑动操作藏起来就等于没做
            Button {
                renameTarget = category
                renameText = category.name
            } label: {
                Text("编辑").font(YZTypography.meta)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Color.accentColor)
        }
        .frame(minHeight: 44)
        .swipeActions(edge: .leading) {
            Button {
                renameTarget = category
                renameText = category.name
            } label: { Label("重命名", systemImage: YZGlyph.pencil.symbol) }
            .tint(.blue)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                Task { await model.deleteCategory(category) }
            } label: { Label("删除", systemImage: YZGlyph.trash.symbol) }
        }
    }
}

/// 全部交易：按日分组，点进详情可编辑分类/备注或更正（删除/冲销）。
/// 移到子页后，账本页不再随交易数量无限变长。
struct AllTransactionsScreen: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var filter: TransactionListFilter = .all
    /// 分组结果**缓存**在状态里：原先它是计算属性，SwiftUI 每次渲染都会重算
    /// （筛选取一次 O(n)、分组一次 O(n)、合计再一次 O(n)），2 万笔账时是实打实的卡顿。
    /// 现在只在"查询条件或账本版本变化"时重算一次。
    @State private var groups: [TransactionDayGroup] = []
    @State private var expenseTotalMinor: Int64 = 0
    @State private var matchCount = 0
    /// 从哪一行点进了明细。编辑一笔会让账本版本变化、列表整体重建——
    /// 没有这个锚点，用户改完一笔就被扔回列表顶部，在长历史里等于"又要重新翻一遍"。
    @State private var openedFromID: YuzhangDomain.TransactionID?

    private struct ComputeKey: Equatable {
        let query: String
        let filter: TransactionListFilter
        let ledgerVersion: Int64
        /// 元数据（分类名/备注/报销状态）变化也会让列表过期——金融版本察觉不到这类变化。
        let analysisVersion: Int64
    }

    private var computeKey: ComputeKey {
        ComputeKey(
            query: query, filter: filter,
            ledgerVersion: model.ledgerVersion, analysisVersion: model.analysisVersion
        )
    }

    var body: some View {
        ScrollViewReader { proxy in
            transactionList
                .task(id: computeKey) {
                    await recompute()
                    // 重建后回到刚才那一行（若它还在列表里；被删了就什么都不做）。
                    guard let target = openedFromID else { return }
                    openedFromID = nil
                    guard groups.contains(where: { $0.transactions.contains { $0.id == target } }) else { return }
                    // 让 SwiftUI 先把新内容布局出来，再定位。
                    try? await Task.sleep(for: .milliseconds(60))
                    proxy.scrollTo(target, anchor: .center)
                }
        }
    }

    private var transactionList: some View {
        List {
            Section {
                HStack {
                    Text("\(matchCount) 笔").font(.subheadline)
                    Spacer()
                    if expenseTotalMinor > 0 {
                        Text("支出合计 ").font(YZTypography.meta).foregroundStyle(.secondary)
                        + Text(YZMoney.format(minor: expenseTotalMinor)).font(.subheadline.weight(.semibold)).monospacedDigit()
                    }
                }
                .frame(minHeight: 44)
            }
            ForEach(groups) { group in
                Section(Self.dayTitle(group.day)) {
                    ForEach(group.transactions, id: \.id) { tx in
                        Button {
                            openedFromID = tx.id
                            model.detailTransaction = tx
                        } label: {
                            HStack(spacing: 12) {
                                CategoryBadge(name: Self.label(for: tx, model: model))
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(Self.label(for: tx, model: model)).font(.subheadline)
                                        if tx.financialStatus != .active {
                                            Text(tx.financialStatus == .deleted ? "已删除" : "已冲销")
                                                .font(YZTypography.meta.weight(.semibold))
                                                .padding(.horizontal, 6).padding(.vertical, 1)
                                                .background(Color.secondary.opacity(0.18), in: Capsule())
                                                .foregroundStyle(.secondary)
                                        }
                                        // 防御性标注：当前设计下拒绝只发生在草稿阶段、不会进账本，
                                        // 但**万一**出现，绝不能让它看起来像一笔正常账。
                                        if tx.workflowStatus != .confirmed {
                                            Text(tx.workflowStatus == .rejected ? "已拒绝" : "未确认")
                                                .font(YZTypography.meta.weight(.semibold))
                                                .padding(.horizontal, 6).padding(.vertical, 1)
                                                .background(Color.orange.opacity(0.18), in: Capsule())
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    Text(DateFormatter.short.string(from: tx.occurredAt))
                                        .font(YZTypography.meta).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(TransactionListBuilder.amountText(tx))
                                    .monospacedDigit()
                                    .foregroundStyle(tx.type == .income ? .green : .primary)
                            }
                            .opacity(tx.financialStatus == .active ? 1 : 0.45)
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(YZPressable())
                        .id(tx.id)
                        // 左滑直达编辑：改错一笔不该先"点进详情再找按钮"
                        .swipeActions(edge: .trailing) {
                            Button {
                                openedFromID = tx.id
                                model.detailTransaction = tx
                            } label: {
                                Label("编辑", systemImage: YZGlyph.pencil.symbol)
                            }
                            .tint(.accentColor)
                        }
                    }
                }
            }
        }
        // 常显：默认的可折叠搜索框在有数据后会藏进导航栏，用户得下拉才找得到。
        // 账目变多时搜索是主要入口，不该藏。
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜分类或金额")
        .searchScopes($filter) {
            ForEach(TransactionListFilter.allCases) { option in
                Text(option.rawValue).tag(option)
            }
        }
        .navigationTitle("全部交易")
        .overlay {
            if model.transactions.isEmpty {
                ContentUnavailableView("还没有账目", systemImage: YZGlyph.tray.symbol, description: Text("回首页说一句「咖啡 35」"))
            } else if groups.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    /// 只在条件变化时重算一次（而不是每次渲染）。
    private func recompute() async {
        let matched = TransactionListBuilder.matches(
            model.transactions, filter: filter, query: query,
            categoryNames: model.categoryNameByID, merchantNames: model.merchantNames
        )
        matchCount = matched.count
        expenseTotalMinor = TransactionListBuilder.expenseTotal(matched)
        let next = TransactionListBuilder.groups(matched)
        // 内容没变就别换数组：换掉就是给 List 换身份，滚动位置会莫名其妙回到顶部
        // （后台快照/刷新也会 bump 账本版本，用户什么都没做却被弹回顶部）。
        if next != groups { groups = next }
    }

    static func label(for tx: YuzhangDomain.Transaction, model: AppModel) -> String {
        TransactionListBuilder.label(for: tx, categoryNames: model.categoryNameByID, merchantNames: model.merchantNames)
    }

    static func amountText(_ tx: YuzhangDomain.Transaction) -> String {
        TransactionListBuilder.amountText(tx)
    }

    static func dayTitle(_ day: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 EEEE"
        return formatter.string(from: day)
    }
}


/// 隐私政策 / 用户协议（离线可读）。
///
/// 文本来自 `LegalText`（Sources/YuzhangProduct/LegalText.swift）——
/// 与代码行为的一致性由 `LegalTextTests` 守着，避免"政策腐烂"。
struct LegalDocumentScreen: View {
    let title: String
    let body_: String

    var body: some View {
        ScrollView {
            Text(body_)
                .font(YZTypography.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(YZSpacing.large)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}


/// 重复记账管理页：看清"哪些会自动记、下次什么时候、多少钱"，可暂停/删除。
struct RecurringPlansScreen: View {
    @Environment(AppModel.self) private var model

    private var activePlans: [RecurringPlan] { model.recurringPlans.filter(\.isActive) }
    private var pausedPlans: [RecurringPlan] { model.recurringPlans.filter { !$0.isActive } }

    var body: some View {
        List {
            if model.recurringPlans.isEmpty {
                ContentUnavailableView(
                    "还没有重复记账",
                    systemImage: YZGlyph.arrowTriangle2Circlepath.symbol,
                    description: Text("记账时说一句「房贷还款 4823 每个月15号都还」，语账就会每月自动生成待确认的一笔。")
                )
            } else {
                if !activePlans.isEmpty {
                    Section("进行中") {
                        ForEach(activePlans, id: \.id) { plan in
                            row(plan)
                        }
                    }
                }
                if !pausedPlans.isEmpty {
                    Section("已暂停") {
                        ForEach(pausedPlans, id: \.id) { plan in
                            row(plan)
                        }
                    }
                }
                Section {
                    Text("到期的每一笔都会先进「待确认」，你确认后才写进账本——不会悄悄扣账。")
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("重复记账")
        .task { await model.reloadRecurringPlans() }
    }

    @ViewBuilder
    private func row(_ plan: RecurringPlan) -> some View {
        HStack(spacing: 12) {
            CategoryBadge(name: plan.name)
            VStack(alignment: .leading, spacing: 2) {
                Text(plan.name).font(YZTypography.primary)
                Text("\(plan.cadence.summary) · 下次 \(DateFormatter.short.string(from: plan.nextDueAt))")
                    .font(YZTypography.meta).foregroundStyle(.secondary)
            }
            Spacer()
            Text(YZMoney.format(minor: plan.amountMinor))
                .font(.body.weight(.semibold)).monospacedDigit()
        }
        .frame(minHeight: 44)
        .opacity(plan.isActive ? 1 : 0.5)
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                Task { await model.deleteRecurringPlan(plan) }
            } label: { Label("删除", systemImage: YZGlyph.trash.symbol) }
        }
        .swipeActions(edge: .leading) {
            Button {
                Task { await model.setRecurringPlanPaused(plan, paused: plan.isActive) }
            } label: {
                plan.isActive
                    ? Label("暂停", systemImage: YZGlyph.pauseCircle.symbol)
                    : Label("恢复", systemImage: YZGlyph.playCircle.symbol)
            }
            .tint(plan.isActive ? .orange : .green)
        }
    }
}


/// 付费墙。
///
/// 三条自我约束：
///   · **先讲清楚什么免费**（记账、账本、导出都在免费里），再讲 Pro 多什么——
///     否则用户会以为"记账要收费"而直接离开；
///   · 价格只用 StoreKit 给的本地化字符串，不自己拼；
///   · 没有可售商品时如实说明（未配置/未登录），不假装能买。
struct PaywallScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: YZSpacing.large) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("语账 Pro").font(.title.bold())
                        // 拆成两个 Text：三元表达式会把字面量推断成 String，
                        // 而 Text(String) 走的是纯文本初始化器，`**` 会原样显示成星号。
                        if model.effectiveEntitlement.isPro {
                            Text("你已开通 Pro，谢谢支持。")
                                .font(YZTypography.primary).foregroundStyle(.secondary)
                        } else {
                            Text("记账永远免费。Pro 买的是**深度与算力**。")
                                .font(YZTypography.primary).foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Pro 包含").font(YZTypography.sectionHeader)
                        ForEach(FeatureGate.paywallFeatures, id: \.rawValue) { feature in
                            VStack(alignment: .leading, spacing: 3) {
                                Label(feature.displayName, systemImage: YZGlyph.sparkles.symbol)
                                    .font(YZTypography.primary)
                                Text(feature.detail)
                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(YZSpacing.large)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))

                    VStack(alignment: .leading, spacing: 8) {
                        Text("免费就有").font(YZTypography.sectionHeader)
                        ForEach(FeatureGate.freeHighlights, id: \.self) { line in
                            Label(line, systemImage: YZGlyph.checkmark.symbol)
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                    }
                    .padding(YZSpacing.large)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))

                    if model.effectiveEntitlement.isPro {
                        if let renewal = model.effectiveEntitlement.renewalDescription {
                            Text(renewal).font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                    } else if !model.proProductsLoaded {
                        // 还在拉商品列表：显示进度，而不是把"加载中"说成"没有商品"
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在获取可订阅的方案…").font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                    } else if let failure = model.proProductsLoadFailure {
                        // **失败要能重试**：此前失败与"没有商品"落到同一个分支，
                        // 一次临时网络失败被说成"没有可订阅的商品"，用户不会想到重试。
                        VStack(alignment: .leading, spacing: 8) {
                            Text(failure).font(YZTypography.meta).foregroundStyle(.secondary)
                            Text("免费功能不受影响。").font(YZTypography.meta).foregroundStyle(.secondary)
                            Button {
                                Task { await model.loadProProducts() }
                            } label: {
                                Label("重新加载", systemImage: YZGlyph.arrowClockwise.symbol).font(YZTypography.meta)
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    } else if model.proProducts.isEmpty {
                        Text("订阅暂时不可用。所有记账功能（账本、预算、目标、导出与备份）都免费，不受影响。")
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    } else {
                        ForEach(model.proProducts, id: \.id) { product in
                            Button {
                                Task { await model.purchase(product.id) }
                            } label: {
                                HStack {
                                    Text(product.displayName).font(YZTypography.primary)
                                    Spacer()
                                    Text("\(product.displayPrice) / \(product.periodDescription)")
                                        .font(YZTypography.meta).monospacedDigit()
                                }
                                .frame(minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.purchaseInFlight)
                        }
                    }

                    Button("恢复购买") { Task { await model.restorePurchases() } }
                        .font(YZTypography.meta)
                    // 恢复购买**不因商品列表为空而禁用**：换新设备时列表可能拉不到，恢复正是那时的出路。

                    // Guideline 3.1.2：自动续期订阅的购买页必须能读到 Terms of Use (EULA) 与
                    // Privacy Policy。这里用 App 内的离线文本（LegalText 单一来源）——
                    // 无网也 functional；ASC 元数据里另需填同一份内容的公网 URL。
                    HStack(spacing: YZSpacing.large) {
                        NavigationLink {
                            LegalDocumentScreen(title: "用户协议", body_: LegalText.termsOfService)
                        } label: {
                            Label("用户协议", systemImage: YZGlyph.docPlaintext.symbol).font(YZTypography.meta)
                        }
                        NavigationLink {
                            LegalDocumentScreen(title: "隐私政策", body_: LegalText.privacyPolicy)
                        } label: {
                            Label("隐私政策", systemImage: YZGlyph.handRaised.symbol).font(YZTypography.meta)
                        }
                    }
                    .frame(minHeight: 44)

                    // 3.1.2 要求的完整披露：自动续期 + 扣费主体 + 取消方式（价格由 StoreKit 本地化给出）。
                    Text("订阅在确认购买后按所选周期自动续期，费用从你的 Apple ID 账户扣取；可随时在系统「设置 → Apple ID → 订阅」里取消，取消在当期结束时生效。买断为一次性付费，不自动续期。取消后 Pro 功能在到期日停止，已记录的账目不受影响。")
                        .font(YZTypography.micro).foregroundStyle(.tertiary)
                }
                .padding(YZSpacing.large)
            }
            .navigationTitle("订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .task {
                await model.loadProProducts()
                await model.refreshEntitlement()
            }
        }
    }
}


/// 被 Pro 锁住的功能卡（替代直接藏掉数据：告诉用户"这里有东西，且怎么解锁"）。
struct ProLockedCard: View {
    @Environment(AppModel.self) private var model
    let feature: ProFeature

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(feature.displayName, systemImage: YZGlyph.lock.symbol)
                .font(YZTypography.primary)
            Text(feature.detail)
                .font(YZTypography.meta).foregroundStyle(.secondary)
            Button("了解 Pro") { model.showPaywall = true }
                .font(YZTypography.meta.weight(.semibold))
                .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YZSpacing.large)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
    }
}

/// 语账如何理解我：① 商户→分类映射；② **长期记忆（偏好/行为模式）**。
/// 两者都要可见、可收回——记忆此前只有后端接口、界面无处可点，
/// 等于"AI 学到的东西你能收回"在界面上没兑现。
struct LearnedMappingsScreen: View {
    @Environment(AppModel.self) private var model

    private var activeMemories: [MemoryItem] { model.memories.filter(\.isActive) }

    var body: some View {
        List {
            Section {
                if model.learnedMappings.isEmpty {
                    Text("还没有记住的商户分类").font(YZTypography.meta).foregroundStyle(.secondary)
                }
                ForEach(model.learnedMappings, id: \.merchant) { mapping in
                    HStack(spacing: 12) {
                        CategoryBadge(name: mapping.category)
                        Text(mapping.merchant)
                        Spacer()
                        Image(systemName: YZGlyph.arrowRight.symbol).font(YZTypography.meta).foregroundStyle(.tertiary)
                        Text(mapping.category).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Task { await model.forgetMapping(mapping.merchant) }
                        } label: { Label("撤销", systemImage: YZGlyph.arrowUturnBackward.symbol) }
                    }
                }
            } header: {
                Text("商户 → 分类（\(model.learnedMappings.count)）")
            } footer: {
                Text("左滑撤销：撤销只影响以后的自动分类，不改动已有账目。")
            }

            Section {
                if activeMemories.isEmpty {
                    Text("还没有记住的偏好或行为模式").font(YZTypography.meta).foregroundStyle(.secondary)
                }
                ForEach(activeMemories, id: \.id) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(item.value).font(YZTypography.primary)
                            Spacer()
                            Text(kindLabel(item.kind))
                                .font(YZTypography.micro)
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                        Text("证据 \(item.evidenceCount) 次 · 置信 \(Int(item.confidence * 100))% · 有效 \(item.scopeDays) 天")
                            .font(YZTypography.micro).foregroundStyle(.tertiary)
                    }
                    .frame(minHeight: 44)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Task { await model.revokeMemory(item) }
                        } label: { Label("收回", systemImage: YZGlyph.arrowUturnBackward.symbol) }
                    }
                }
            } header: {
                Text("语账记住的事（\(activeMemories.count)）")
            } footer: {
                Text("这些是语账从重复行为里确认的偏好（经过学习防火墙：证据充足、前后一致、金额够显著）。左滑收回后，它不会再自动学回来。")
            }
        }
        .navigationTitle("语账如何理解我")
    }

    private func kindLabel(_ kind: MemoryKind) -> String {
        switch kind {
        case .userStatement: return "你说的"
        case .explicitPreference: return "你的设定"
        case .behavioralPattern: return "行为模式"
        case .inferredPreference: return "推断"
        case .merchantMapping: return "商户映射"
        case .calibration: return "校准"
        }
    }
}

/// 学习防火墙判决记录（哪些被记入、哪些被拒、为什么）。
struct LearningFirewallScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            if model.learningLog.isEmpty {
                ContentUnavailableView(
                    "还没有判决记录", systemImage: YZGlyph.shieldCheckered.symbol,
                    description: Text("语账会在账本积累出足够证据后开始评估行为模式。")
                )
            } else {
                Section {
                    ForEach(Array(model.learningLog.enumerated()), id: \.offset) { _, entry in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: entry.accepted ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .font(.callout)
                                .foregroundStyle(entry.accepted ? .green : .secondary)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.value).font(.subheadline)
                                Text(entry.accepted ? "已记入长期记忆（\(entry.key)）"
                                                    : entry.reasons.joined(separator: "；"))
                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                            }
                        }
                        .frame(minHeight: 44)
                    }
                } footer: {
                    Text("被拒的记录也保留：你可以看到语账「没学」什么、以及为什么。")
                }
            }
        }
        .navigationTitle("学习防火墙")
    }
}
