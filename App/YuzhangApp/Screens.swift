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

struct LedgerScreen: View {
    @State private var showBudgetEditor = false
    @Environment(AppModel.self) private var model
    @State private var period: ReportPeriod = .month
    /// 同一份账本的三种看法（苹果在 Health/Stocks 里的模式）：
    /// 概览＝现在怎么样 · 分析＝为什么这样 · 明细＝具体是什么。
    /// 取代此前"折叠/展开"——切换一键完成，且每组内容都短、互不遮挡。
    @State private var scope: LedgerScope = {
        // QA/截图：yuzhang.debugLedgerScope = overview|analysis|details
        switch UserDefaults.standard.string(forKey: "yuzhang.debugLedgerScope") {
        case "analysis": return .analysis
        case "details": return .details
        default: return .overview
        }
    }()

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
                    Picker("视角", selection: $scope) {
                        ForEach(LedgerScope.allCases) { s in Text(s.rawValue).tag(s) }
                    }
                    .pickerStyle(.segmented)
                    .listRowSeparator(.hidden)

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
                    budgetSection
                }

                // 分析视角：为什么这样（趋势/结构/节奏/异常/去向/累计）
                if scope == .analysis {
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
                                Image(systemName: "chevron.right").font(YZTypography.meta).foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(YZPressable())
                    }
                }

                subscriptionSection
                Section("账户余额") {
                    ForEach(model.accountBalances(), id: \.name) { account in
                        HStack(spacing: 12) {
                            Image(systemName: "creditcard.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(Color.indigo.gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            Text(account.name)
                            Spacer()
                            Text(YZMoney.format(yuan: account.yuan))
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }

                if model.transactions.isEmpty {
                    Section {
                        ContentUnavailableView {
                            Label("还没有账目", systemImage: "tray")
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
                                    Label("复制金额", systemImage: "doc.on.doc")
                                }
                            }
                        }
                        NavigationLink {
                            AllTransactionsScreen()
                        } label: {
                            HStack {
                                Label("查看全部 \(model.transactions.count) 笔", systemImage: "list.bullet.rectangle")
                                Spacer()
                                Image(systemName: "chevron.right").font(YZTypography.meta).foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 44)
                        }
                    }
                }
                }
            }
            .animation(.snappy(duration: 0.28), value: contentTransitionKey)
        .navigationTitle("账本")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    // 周期是"数据窗口"而不是导航层级，放工具栏更贴切；
                    // 且现在它确实作用于这一页的汇总/趋势/明细（此前图表写死 7 天，与它矛盾）
                    Menu {
                        Picker("周期", selection: $period) {
                            ForEach(ReportPeriod.allCases, id: \.self) { p in Text(p.rawValue).tag(p) }
                        }
                    } label: {
                        Label(period.rawValue, systemImage: "calendar")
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
                if UserDefaults.standard.string(forKey: "yuzhang.debugLedgerPush") == "transactions",
                   let route = LedgerRoute.transactions as LedgerRoute? {
                    debugPath.append(route)
                }
            }
            .refreshable { await model.refresh() }
            .task { await model.loadEventsIfNeeded() }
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
                                Text(YZMoney.compactYuan(yuan)).font(.system(size: 11))
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 3)) { value in
                        AxisValueLabel {
                            if let date = value.as(Date.self) {
                                Text("\(Calendar.current.component(.month, from: date))月")
                                    .font(.system(size: 11))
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
                Label("净值走势（近 12 周）", systemImage: "chart.line.uptrend.xyaxis")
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

    /// 分类预算（进度条 + 一句话结论 + 设置入口）。
    /// 判断"超没超"结合月内进度——月中花 60% 不等于超支，避免误报制造焦虑。
    @ViewBuilder
    private var budgetSection: some View {
        Section {
            if model.budgetStatuses.isEmpty {
                Text("还没有设置预算。给常超的分类设一个月度上限，语账会在花得偏快时提醒你。")
                    .font(YZTypography.meta).foregroundStyle(.secondary)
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
                        Image(systemName: "repeat.circle.fill")
                            .font(.system(size: 15, weight: .semibold))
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
                        .foregroundStyle(Color.accentColor)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                        .symbol(.circle)
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine().foregroundStyle(.quaternary)
                        AxisValueLabel {
                            if let yuan = value.as(Double.self) { Text(YZMoney.compactYuan(yuan)).font(.system(size: 11)) }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .month)) { value in
                        AxisValueLabel {
                            if let date = value.as(Date.self) {
                                Text("\(Calendar.current.component(.month, from: date))月").font(.system(size: 11))
                            }
                        }
                    }
                }
                .frame(height: 150)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("近 6 个月收支趋势")
                .accessibilityValue(
                    series.map { point in
                        let month = Calendar.current.component(.month, from: point.monthStart)
                        return "\(month) 月收入 \(YZMoney.format(minor: point.incomeMinor))、支出 \(YZMoney.format(minor: point.expenseMinor))"
                    }.joined(separator: "；")
                )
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
                          systemImage: "sparkles")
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
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Color.orange.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Self.dayLabel(anomaly.day)).font(.subheadline)
                            Text("日常约 \(MoneyText.format(minor: anomaly.baselineMinor)) · 当日 \(String(format: "%.1f", anomaly.multiple)) 倍")
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(MoneyText.format(minor: anomaly.amountMinor))
                            .monospacedDigit().foregroundStyle(.orange)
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
                            if let yuan = value.as(Double.self) { Text(YZMoney.compactYuan(yuan)).font(.system(size: 11)) }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { value in
                        AxisValueLabel {
                            if let date = value.as(Date.self) {
                                Text("\(Calendar.current.component(.month, from: date))/\(Calendar.current.component(.day, from: date))")
                                    .font(.system(size: 11))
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
        "\(scope.rawValue)-\(period.rawValue)-\(model.ledgerVersion)"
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
                .font(.system(size: 15, weight: .semibold))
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
        }
    }

    private func typeTint(_ type: TransactionType) -> Color {
        switch type {
        case .expense: return .teal
        case .income: return .green
        case .transfer: return .blue
        case .refund: return .orange
        }
    }

    private func typeLabel(_ type: TransactionType) -> String {
        switch type {
        case .expense: return "支出"
        case .income: return "收入"
        case .transfer: return "转账"
        case .refund: return "退款"
        }
    }

}

// MARK: - Me Tab

struct MeScreen: View {
    @Environment(AppModel.self) private var model
    @State private var newAccountName = ""
    @State private var showExportShare = false
    @State private var showBillImporter = false
    @State private var showBackupImporter = false
    @State private var showBufferEditor = false
    @State private var bufferInput = ""
    @State private var showWipeConfirm = false

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            List {
                Section(header: Label("账户", systemImage: "creditcard")) {
                    ForEach(model.accounts, id: \.id) { account in
                        HStack(spacing: 12) {
                            Image(systemName: "creditcard.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(Color.indigo.gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            Text(account.name)
                            if account.isDefault { Text("默认").font(YZTypography.meta).padding(3).background(Color.accentColor.opacity(0.15), in: Capsule()).foregroundStyle(Color.accentColor) }
                            Spacer()
                            // 显示重放后的当前余额（与账本 Tab 一致）；账户管理场景看的就是「现在有多少钱」
                            Text(YZMoney.format(yuan: model.balanceYuan(for: account)))
                                .monospacedDigit().foregroundStyle(.secondary)
                                .lineLimit(1)
                                // 大字号（辅助功能级）下金额不应折行——缩一点比断行可读
                                .minimumScaleFactor(0.75)
                        }
                        .swipeActions(edge: .trailing) {
                            if !account.isDefault {
                                Button {
                                    Task { await model.setDefaultAccount(account) }
                                } label: { Label("设默认", systemImage: "star") }
                                .tint(.yellow)
                            }
                        }
                    }
                    HStack {
                        TextField("新账户名称", text: $newAccountName)
                        Button("添加") {
                            Task {
                                await model.addAccount(name: newAccountName)
                                newAccountName = ""
                            }
                        }
                        .disabled(newAccountName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }

                if let profile = model.profile {
                    Section(header: Label("重复记账", systemImage: "arrow.triangle.2.circlepath")) {
                    NavigationLink {
                        RecurringPlansScreen()
                    } label: {
                        HStack(spacing: 10) {
                            Label("订阅 / 房贷 / 房租…", systemImage: "repeat")
                            Spacer()
                            if model.recurringPlans.isEmpty {
                                Text("未设置").font(YZTypography.meta).foregroundStyle(.tertiary)
                            } else {
                                Text("\(model.recurringPlans.filter(\.isActive).count) 个进行中")
                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                            }
                            // 不加自定义箭头：NavigationLink 自带 disclosure indicator，
                            // 自己再加一个就出现两个箭头（截图里看到的「未设置 › ›」）。
                        }
                        .frame(minHeight: 44)
                    }
                }

                Section(header: Label("我的财务画像", systemImage: "person.text.rectangle")) {
                        let columns = [GridItem(.flexible(), alignment: .leading),
                                       GridItem(.flexible(), alignment: .leading)]
                        LazyVGrid(columns: columns, spacing: 12) {
                            profileMetric("月收入", profile.monthlyIncomeMinor.map { YZMoney.format(minor: $0, approximate: true) }, tint: .green)
                            profileMetric("固定支出", profile.monthlyFixedMinor > 0 ? YZMoney.format(minor: profile.monthlyFixedMinor, approximate: true) : nil, tint: .orange)
                            profileMetric("月均支出", profile.monthlyAverageExpenseMinor.map { YZMoney.format(minor: $0, approximate: true) }, tint: .indigo)
                            profileMetric("储蓄率", profile.savingsRatePercent.map { String(format: "%.0f%%", $0) }, tint: .teal)
                            profileMetric("日均消费", profile.dailyPaceMinor > 0 ? YZMoney.format(minor: profile.dailyPaceMinor) : nil, tint: .purple)
                            profileMetric("周末强度", profile.weekendIntensity.map { String(format: "%.1f×", $0) }, tint: .pink)
                        }
                        .padding(.vertical, 4)

                        ForEach(profile.insights, id: \.self) { line in
                            Label(line, systemImage: "sparkle")
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }

                        if !profile.topMerchants.isEmpty {
                            ForEach(profile.topMerchants, id: \.name) { merchant in
                                HStack {
                                    Text(merchant.name).font(.subheadline)
                                    Spacer()
                                    Text("\(merchant.count) 笔").font(YZTypography.meta).foregroundStyle(.tertiary)
                                    // 商户金额是账本事实（旁边的"2 笔"也是精确的），不用近似值。
                                    Text(YZMoney.format(minor: merchant.amountMinor))
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Text("画像由确定性引擎从你近 90 天的账本推导（数据充分度 \(profile.sufficiency)），不推测、不猜测。")
                            .font(YZTypography.meta).foregroundStyle(.tertiary)

                        if let model = model.personalModel {
                            Divider()
                            HStack {
                                Text("个人模型").font(YZTypography.meta).foregroundStyle(.secondary)
                                Spacer()
                                Text(model.maturityStage)
                                    .font(YZTypography.meta.weight(.semibold))
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(Color.indigo.opacity(0.14), in: Capsule())
                                    .foregroundStyle(.indigo)
                            }
                            ForEach(model.patterns, id: \.key) { pattern in
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "waveform.path.ecg")
                                        .font(YZTypography.meta).foregroundStyle(.indigo).frame(width: 14)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(pattern.statement).font(YZTypography.meta)
                                        Text("\(pattern.evidenceCount) 次证据 · 置信 \(Int(pattern.confidence * 100))% · 近 \(pattern.scopeDays) 天")
                                            .font(.system(size: 11)).foregroundStyle(.tertiary)
                                    }
                                }
                            }
                            if model.patterns.isEmpty {
                                Text("行为模式还在积累（至少需要约一周的记账）")
                                    .font(YZTypography.meta).foregroundStyle(.tertiary)
                            }
                        }
                    }
                }

                Section(header: Label("学习防火墙", systemImage: "shield.checkered")) {
                    NavigationLink {
                        LearningFirewallScreen()
                    } label: {
                        HStack {
                            itemRow("学习判决记录", icon: "shield.checkered", tint: .indigo)
                            Spacer()
                            Text(model.learningLog.isEmpty ? "暂无判决" : "\(model.learningLog.count) 条")
                                .foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                    }
                    Text("语账只把「证据充足、前后一致、与你显式设定不冲突」的行为记入长期记忆；被拒的也留档。")
                        .font(YZTypography.meta).foregroundStyle(.tertiary)
                }

                Section(header: Label("语账如何理解我", systemImage: "brain.head.profile")) {
                    // 映射数量随使用增长 → 索引页只给入口，明细下钻（页面不随数据变长）
                    NavigationLink {
                        LearnedMappingsScreen()
                    } label: {
                        HStack {
                            itemRow("已记住的商户分类", icon: "brain.head.profile", tint: .teal)
                            Spacer()
                            Text(model.learnedMappings.isEmpty ? "还没有" : "\(model.learnedMappings.count) 项")
                                .foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                    }
                    Text("这些映射来自你的确认，随时可撤销（AI 学到的东西你能收回）。")
                        .font(YZTypography.meta).foregroundStyle(.tertiary)
                }

                Section(header: Label("安全底线（现金缓冲）", systemImage: "shield.lefthalf.filled")) {
                    HStack {
                        Text("最低现金保有")
                        Spacer()
                        Text(model.bufferMinorValue().map { YZMoney.format(minor: $0) } ?? "未设置")
                            .foregroundStyle(.secondary)
                        Button("设置") {
                            bufferInput = model.bufferMinorValue().map { String($0 / 100) } ?? ""
                            showBufferEditor = true
                        }
                        .font(YZTypography.meta)
                    }
                    Text("设置后再计算「可放心使用」即为精确值（6 项输入齐全）。")
                        .font(YZTypography.meta).foregroundStyle(.tertiary)
                }

                Section(header: Label("分类", systemImage: "tag")) {
                    // 27 个分类不再内联平铺（太长）——索引页保持一行，明细下钻
                    NavigationLink {
                        CategoryManagerScreen()
                    } label: {
                        HStack {
                            itemRow("管理分类", icon: "tag.fill", tint: .teal)
                            Spacer()
                            Text("\(model.categories.count) 个").foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                    }
                }

                Section(header: Label("数据与换机", systemImage: "square.and.arrow.up.on.square")) {
                    // 两个按钮都要**先产出文件再弹面板**：
                    // 此前「导出 CSV」只开 sheet 不生成内容（sheet 里是空的），
                    // 「导出 JSON 备份」写完不提示——都属于"点了没反应"。
                    Button {
                        model.exportCSV()
                        if model.exportFileURL != nil { showExportShare = true }
                    } label: { itemRow("导出 CSV", icon: "tablecells", tint: .teal) }
                    Button {
                        Task {
                            await model.exportBackup()
                            if model.exportFileURL != nil { showExportShare = true }
                        }
                    } label: { itemRow("导出 JSON 备份", icon: "shippingbox.fill", tint: .indigo) }
                    Button { showBackupImporter = true } label: { itemRow("从 JSON 备份恢复", icon: "arrow.counterclockwise.circle.fill", tint: .green) }
                    Button { showBillImporter = true } label: { itemRow("导入支付宝/微信账单", icon: "arrow.down.doc.fill", tint: .orange) }
                    Text("换手机或重装前先导出备份；在新设备上选择「从 JSON 备份恢复」即可迁移。恢复只补齐缺失记录，不覆盖已有数据。")
                        .font(YZTypography.meta).foregroundStyle(.tertiary)
                    if let message = model.importMessage {
                        Text(message).font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                }

                // 危险区：隐私政策承诺"你可以删除全部数据"，就必须真有这个入口
                Section(header: Label("订阅", systemImage: "sparkles")) {
                    // 供 QA 截图定位（首页/我的页都很长）
                    Button {
                        model.showPaywall = true
                    } label: {
                        HStack(spacing: 10) {
                            Label("语账 Pro", systemImage: "sparkles")
                            Spacer()
                            Text(model.subscriptionStatusText)
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                    }
                }
                .id("subscription")

                Section(header: Label("关于与条款", systemImage: "doc.text")) {
                    NavigationLink {
                        LegalDocumentScreen(title: "隐私政策", body_: LegalText.privacyPolicy)
                    } label: {
                        Label("隐私政策", systemImage: "hand.raised").frame(minHeight: 44)
                    }
                    NavigationLink {
                        LegalDocumentScreen(title: "用户协议", body_: LegalText.termsOfService)
                    } label: {
                        Label("用户协议", systemImage: "doc.plaintext").frame(minHeight: 44)
                    }
                    // 政策里承诺"数据只存本机"，这里把**当前的联网事实**直接摊开给用户看：
                    // 说清"现在会不会联网"比让人自己去读政策更有用。
                    LabeledContent("联网状态", value: model.networkUsageSummary)
                }

                Section(header: Label("危险区", systemImage: "exclamationmark.triangle")) {
                    Button(role: .destructive) {
                        showWipeConfirm = true
                    } label: {
                        Label("清空所有数据", systemImage: "trash")
                            .frame(minHeight: 44)
                    }
                    .confirmationDialog("确定清空所有数据？", isPresented: $showWipeConfirm, titleVisibility: .visible) {
                        Button("清空全部数据", role: .destructive) {
                            Task { await model.wipeAllData() }
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("会删除：全部账目、账户、目标、重复计划、小票图片、云端 AI 密钥。此操作不可撤销，也没有服务端副本可恢复。（只想删某几笔，用账本页左滑删除。）")
                    }
                }

                Section(header: Label("iCloud 同步", systemImage: "icloud")) {
                    HStack {
                        itemRow("同步状态", icon: "arrow.triangle.2.circlepath.icloud", tint: .blue)
                        Spacer()
                        Text("未启用").foregroundStyle(.secondary)
                    }
                    Text("自动多设备同步需要 iCloud 容器（需付费开发者账号）。当前请用上方 JSON 备份迁移；开启 iCloud 后历史数据会自动上传，无需重新记账。")
                        .font(YZTypography.meta).foregroundStyle(.tertiary)
                }

                // 次级区（两层披露的上限）：常看不点，但标签要让人知道里面有什么
                DisclosureGroup {
                    HStack { itemRow("数据存储", icon: "internaldrive.fill", tint: .gray); Spacer(); Text("仅本机（SQLite）").foregroundStyle(.secondary) }
                    HStack { itemRow("追踪", icon: "eye.slash.fill", tint: .gray); Spacer(); Text("无").foregroundStyle(.secondary) }
                    HStack { itemRow("收集", icon: "hand.raised.fill", tint: .gray); Spacer(); Text("无").foregroundStyle(.secondary) }
                } label: {
                    Label("隐私：数据只在本机，不追踪、不收集", systemImage: "lock.shield")
                }

                DisclosureGroup {
                    ForEach(model.autonomySummary, id: \.0) { capability, level in
                        LabeledContent(capability, value: level)
                    }
                } label: {
                    Label("自主授权：语账能自己做什么", systemImage: "slider.horizontal.3")
                }

                DisclosureGroup {
                    // 门控 3/3：云端 AI 要调用第三方模型（有真实成本）→ Pro
                    if !model.allows(.cloudAI) {
                        ProLockedCard(feature: .cloudAI)
                    }
                    Toggle("开启云端 AI", isOn: Binding(
                        get: { model.cloudAIEnabled },
                        set: { model.cloudAIEnabled = $0 }
                    ))
                    if model.cloudAIEnabled {
                        TextField("API 地址", text: Binding(
                            get: { model.cloudBaseURL },
                            set: { model.cloudBaseURL = $0 }
                        ))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        TextField("模型名", text: Binding(
                            get: { model.cloudModel },
                            set: { model.cloudModel = $0 }
                        ))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        SecureField("API Key", text: Binding(
                            get: { model.cloudAPIKey },
                            set: { model.cloudAPIKey = $0 }
                        ))
                        Button("保存并生效") { Task { await model.saveCloudSettings() } }
                        // 说实话：开关开着但没配好时，实际仍走本地规则
                        let status = CloudAIStatus.resolve(
                            enabled: model.cloudAIEnabled,
                            hasKey: !model.cloudAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            baseURL: model.cloudBaseURL,
                            model: model.cloudModel
                        )
                        Label(status.headline, systemImage: status.isDegraded ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(YZTypography.meta)
                            .foregroundStyle(status.isDegraded ? Color.orange : Color.secondary)
                    } else {
                        Text("默认：本地规则 + 端侧 AI（免费/离线/私有）。云端仅在低置信度时补充。")
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                } label: {
                    Label("云端 AI（可选增强）", systemImage: "cloud")
                }

                DisclosureGroup {
                    if model.recentAIRuns.isEmpty {
                        Text("暂无记录（本地规则引擎调用不产生云端审计）").font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                    ForEach(model.recentAIRuns, id: \.id) { run in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(run.model).font(YZTypography.meta)
                                Spacer()
                                Text(run.status.rawValue).font(YZTypography.meta)
                                    .foregroundStyle(run.status == .completed ? .green : .orange)
                            }
                            Text(DateFormatter.short.string(from: run.startedAt))
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                    }
                } label: {
                    Label("AI 运行记录（审计链）", systemImage: "cpu")
                }

                DisclosureGroup {
                    LabeledContent("版本", value: "0.1.0 (架构冻结 v1.0)")
                    LabeledContent("Ledger 版本", value: "\(model.ledgerVersion)")
                    // 冷启动实测（真机验证性能用——不必翻容器就能读到）
                    LabeledContent("上次冷启动",
                                   value: LaunchMetrics.lastLaunchMs.map { "\($0) ms" } ?? "未记录")
                    if let stages = LaunchMetrics.lastStagesSummary {
                        Text(stages).font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                } label: {
                    Label("关于", systemImage: "info.circle")
                }
            }
            .navigationTitle("我的")
        .task {
            // QA/截图：滚到指定区块（我的页也很长）
            guard let target = UserDefaults.standard.string(forKey: "yuzhang.debugScrollTo"), !target.isEmpty else { return }
            try? await Task.sleep(for: .seconds(1.2))
            proxy.scrollTo(target, anchor: .top)
        }
        }
        
            .task {
                await model.loadEventsIfNeeded()
                await model.loadAIRuns()
            }
            .alert("安全底线（元）", isPresented: $showBufferEditor) {
                TextField("例如 20000", text: $bufferInput)
                    .keyboardType(.numberPad)
                Button("取消", role: .cancel) {}
                Button("保存") {
                    let yuan = Int64(bufferInput.trimmingCharacters(in: .whitespaces)) ?? 0
                    Task { await model.setCashBuffer(yuan: yuan > 0 ? yuan : nil) }
                }
            } message: {
                Text("这笔钱永远不会被建议花掉")
            }
            .sheet(isPresented: $showExportShare, onDismiss: { model.exportFileURL = nil }) {
                if let url = model.exportFileURL {
                    ShareSheet(items: [url])
                }
            }
            .fileImporter(isPresented: $showBillImporter, allowedContentTypes: [.data]) { result in
                if case let .success(url) = result {
                    let secured = url.startAccessingSecurityScopedResource()
                    defer { if secured { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        Task { model.importMessage = await model.importBillFile(data) }
                    }
                }
            }
            .fileImporter(isPresented: $showBackupImporter, allowedContentTypes: [.json, .data]) { result in
                if case let .success(url) = result {
                    let secured = url.startAccessingSecurityScopedResource()
                    defer { if secured { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        Task { model.importMessage = await model.restoreBackupFile(data) }
                    }
                }
            }
        }
    }
}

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
}


// MARK: - Evidence 下钻（INV-16：每条结论可追溯到交易）

extension MeScreen {
    /// 行前彩色小图标（数据/隐私等设置行统一视觉）。
    @ViewBuilder
    func itemRow(_ title: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 29, height: 29)
                .background(tint.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text(title).foregroundStyle(.primary)
        }
    }

    /// 财务画像的单个指标格（值缺失时显示「积累中」而非空白/编造）。
    @ViewBuilder
    func profileMetric(_ title: String, _ value: String?, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(YZTypography.meta).foregroundStyle(.tertiary)
            Text(value ?? "积累中")
                .font(.title3.weight(.semibold))
                .foregroundStyle(value == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(tint))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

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
    @State private var loaded = false

    private var amountMinor: Int64? {
        let trimmed = amountText.replacingOccurrences(of: ",", with: "")
        guard let yuan = Double(trimmed), yuan > 0 else { return nil }
        return Int64((yuan * 100).rounded())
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
                        Label("这一笔是按重复计划自动生成的，确认后才进账本。", systemImage: "arrow.triangle.2.circlepath")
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
                        model.updatePendingDraft(entry.id, amountMinor: amountMinor, categoryID: categoryID, accountID: accountID)
                        model.notice("已修改这一笔")
                        dismiss()
                    } label: {
                        Text("保存这一笔").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        guard let amountMinor else { model.notice("金额要大于 0", isError: true); return }
                        model.updatePendingDraft(entry.id, amountMinor: amountMinor, categoryID: categoryID, accountID: accountID)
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
        }
    }

    private var amendment: TransactionAmendment? {
        let trimmed = editAmountText.replacingOccurrences(of: ",", with: "")
        guard let yuan = Double(trimmed) else { return nil }
        let minor = Int64((yuan * 100).rounded())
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
                       let image = UIImage(contentsOfFile: url.path) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("小票原图").font(YZTypography.meta).foregroundStyle(.secondary)
                            Image(uiImage: image)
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
                        Label("删除（这笔没发生）", systemImage: "trash")
                            .frame(minHeight: 44)
                    }
                    Button {
                        correctionReason = ""
                        correctionMode = .reverse
                        showCorrection = true
                    } label: {
                        Label("冲销（记错了，重新记）", systemImage: "arrow.uturn.backward")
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
                editAmountText = String(format: "%.2f", Double(transaction.amount.minorUnits) / 100)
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
    let review: WeeklyReview

    var body: some View {
        NavigationStack {
            List {
                ForEach(review.sections, id: \.title) { section in
                    Section(section.title) {
                        ForEach(section.lines, id: \.self) { line in
                            Text(line).font(.subheadline)
                        }
                    }
                }
            }
            .navigationTitle("本周回顾")
            .navigationBarTitleDisplayMode(.inline)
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
                } footer: {
                    Text("只填你在意的几个分类即可；留空表示不设上限（语账不会替你假设）。")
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
                                    if existing?.monthlyMinor != yuan * 100 {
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
                Text("左滑重命名或删除。删除后该分类的交易会归入「其他」，账本不丢数据。")
            }
        }
        .navigationTitle("分类")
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
            Text(category.kind == .income ? "收入" : "")
                .font(YZTypography.meta).foregroundStyle(.secondary)
        }
        .frame(minHeight: 44)
        .swipeActions(edge: .leading) {
            Button {
                renameTarget = category
                renameText = category.name
            } label: { Label("重命名", systemImage: "pencil") }
            .tint(.blue)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                Task { await model.deleteCategory(category) }
            } label: { Label("删除", systemImage: "trash") }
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
    }

    private var computeKey: ComputeKey {
        ComputeKey(query: query, filter: filter, ledgerVersion: model.ledgerVersion)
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
                                Label("编辑", systemImage: "pencil")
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
                ContentUnavailableView("还没有账目", systemImage: "tray", description: Text("回首页说一句「咖啡 35」"))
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
                    systemImage: "arrow.triangle.2.circlepath",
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
            } label: { Label("删除", systemImage: "trash") }
        }
        .swipeActions(edge: .leading) {
            Button {
                Task { await model.setRecurringPlanPaused(plan, paused: plan.isActive) }
            } label: {
                plan.isActive
                    ? Label("暂停", systemImage: "pause.circle")
                    : Label("恢复", systemImage: "play.circle")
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
                        Text(model.effectiveEntitlement.isPro
                             ? "你已开通 Pro，谢谢支持。"
                             : "记账永远免费。Pro 买的是**深度与算力**。")
                            .font(YZTypography.primary).foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Pro 包含").font(YZTypography.sectionHeader)
                        ForEach(FeatureGate.paywallFeatures, id: \.rawValue) { feature in
                            VStack(alignment: .leading, spacing: 3) {
                                Label(feature.displayName, systemImage: "sparkles")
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
                            Label(line, systemImage: "checkmark")
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                    }
                    .padding(YZSpacing.large)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))

                    if model.effectiveEntitlement.isPro {
                        if let renewal = model.effectiveEntitlement.renewalDescription {
                            Text(renewal).font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                    } else if model.proProducts.isEmpty {
                        Text("暂时没有可订阅的商品（可能是还没配置或未登录 App Store）。免费功能不受影响。")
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

                    Text("订阅由 App Store 结算，可随时在系统「设置 → Apple ID → 订阅」里取消。取消后 Pro 功能在到期日停止，已记录的账目不受影响。")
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
            Label(feature.displayName, systemImage: "lock")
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

/// 已记住的商户→分类映射（可撤销）。数量随使用增长，故独立成页。
struct LearnedMappingsScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            if model.learnedMappings.isEmpty {
                ContentUnavailableView(
                    "还没有学习记录", systemImage: "brain.head.profile",
                    description: Text("你每次确认或修改分类，语账都会记住。")
                )
            } else {
                Section {
                    ForEach(model.learnedMappings, id: \.merchant) { mapping in
                        HStack(spacing: 12) {
                            CategoryBadge(name: mapping.category)
                            Text(mapping.merchant)
                            Spacer()
                            Image(systemName: "arrow.right").font(YZTypography.meta).foregroundStyle(.tertiary)
                            Text(mapping.category).font(.subheadline).foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                Task { await model.forgetMapping(mapping.merchant) }
                            } label: { Label("撤销", systemImage: "arrow.uturn.backward") }
                        }
                    }
                } footer: {
                    Text("左滑撤销：AI 学到的东西，你随时能收回。撤销只影响以后的自动分类，不改动已有账目。")
                }
            }
        }
        .navigationTitle("语账如何理解我")
    }
}

/// 学习防火墙判决记录（哪些被记入、哪些被拒、为什么）。
struct LearningFirewallScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            if model.learningLog.isEmpty {
                ContentUnavailableView(
                    "还没有判决记录", systemImage: "shield.checkered",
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
