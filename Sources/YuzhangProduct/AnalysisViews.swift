import SwiftUI
import YuzhangFinance

// 「账本 → 分析」页顶部洞察中枢的两个组件：
//   · AnalysisMetricMatrix —— 多维指标格子（储蓄率/日均/波动/现金流/预测/超支主因）
//   · AnalysisOverviewCard —— AI 概览（可选 LLM 措辞，防火墙 Fail-Closed 回落确定性模板）
//
// 复用首页 SafeToSpendCard 的卡片语言（青色渐变 + 描边 + monospacedDigit）。
// 冷启动（快照无指标）时整块不渲染——绝不摆 0 和 NaN 冒充"分析"。

/// 一格指标：标签 + 数值 + 口径脚注。
public struct AnalysisMetric: Identifiable, Sendable {
    public let id: String
    public let label: String
    public let value: String
    /// 口径脚注（"近 30 天" / "预计 30 天"）——诚实标注窗口，避免误读。
    public let caption: String
    /// 语义色（accent/orange/green/red/teal）。
    public let tint: String

    public init(id: String, label: String, value: String, caption: String, tint: String) {
        self.id = id
        self.label = label
        self.value = value
        self.caption = caption
        self.tint = tint
    }
}

/// 从快照装配指标格子（纯函数，可测）。缺席指标不产出格子。
public enum AnalysisMatrix {
    public static func metrics(from snapshot: AnalysisSnapshot, periodName: String) -> [AnalysisMetric] {
        var out: [AnalysisMetric] = []
        // 收支结余：引擎权威值，记过账就有值——分析卡不该因"没算出高级指标"就消失。
        if let flow = snapshot.cashflow {
            let net = flow.netMinor
            out.append(AnalysisMetric(
                id: "net", label: "结余",
                value: YZMoney.format(minor: net),
                caption: periodName + "·收入−支出",
                tint: net >= 0 ? "green" : "red"
            ))
        }
        if let rate = snapshot.savingsRatePercent {
            // 诚实口径：观察不足一个月时点明窗口，否则 12 天的样本会被当成月储蓄率读。
            let caption: String
            if let days = snapshot.savingsObservedDays, days < 28 {
                caption = "近 \(days) 天·样本不足一月"
            } else {
                caption = periodName + "·结余/收入"
            }
            out.append(AnalysisMetric(
                id: "savings", label: "储蓄率",
                value: String(format: "%.0f%%", rate),
                caption: caption,
                tint: rate >= 20 ? "green" : (rate >= 0 ? "accent" : "red")
            ))
        }
        if let daily = snapshot.dailyExpenseMinor {
            out.append(AnalysisMetric(
                id: "daily", label: "日均支出",
                value: YZMoney.format(minor: daily),
                caption: "近 30 天", tint: "accent"
            ))
        }
        if let vol = snapshot.volatilityPercent {
            out.append(AnalysisMetric(
                id: "volatility", label: "支出波动",
                value: String(format: "%.0f%%", vol),
                caption: vol >= 40 ? "忽多忽少" : (vol >= 15 ? "较稳定" : "很均匀"),
                tint: vol >= 40 ? "orange" : (vol >= 15 ? "teal" : "green")
            ))
        }
        if let min = snapshot.timelineMinimumMinor {
            var caption = "未来 30 天最低点"
            var tint = "accent"
            if let breach = snapshot.timelineBreachDate {
                let days = Int(breach.timeIntervalSinceNow / 86_400)
                caption = "\(max(0, days)) 天后击穿缓冲"
                tint = "red"
            }
            out.append(AnalysisMetric(
                id: "timeline", label: "现金流最低点",
                value: YZMoney.format(minor: min), caption: caption, tint: tint
            ))
        }
        if let p50 = snapshot.forecastP50Minor,
           let p10 = snapshot.forecastP10Minor, let p90 = snapshot.forecastP90Minor {
            // 窗口随引擎（默认 30 天，但不硬编码——口径由引擎给）。
            let window = snapshot.forecastDays.map { "未来 \($0) 天" } ?? "预测"
            out.append(AnalysisMetric(
                id: "forecast", label: "预计支出",
                value: "\(YZMoney.format(minor: p10, approximate: true))–\(YZMoney.format(minor: p90, approximate: true))",
                caption: "\(window)·最可能 \(YZMoney.format(minor: p50, approximate: true))",
                tint: "teal"
            ))
        }
        if let growth = snapshot.topGrowth {
            out.append(AnalysisMetric(
                id: "growth", label: "超支主因",
                value: growth.name,
                caption: growth.changePercent.map { String(format: "%+.0f%%", $0) } ?? "",
                tint: "orange"
            ))
        }
        return out
    }
}

/// 分析页顶部：AI 概览卡（可选措辞）+ 指标矩阵。
/// - aiSummary: nil 或空 → 显示确定性模板 headline（INV-18 离线降级）。
public struct AnalysisOverviewCard: View {
    let snapshot: AnalysisSnapshot
    let periodName: String
    let aiSummary: String?

    public init(snapshot: AnalysisSnapshot, periodName: String, aiSummary: String?) {
        self.snapshot = snapshot
        self.periodName = periodName
        self.aiSummary = aiSummary
    }

    /// 确定性 headline（INV-18 离线降级路径，也是 AI 文案的"底"）：样本充足时挑最有信息量的一句。
    /// 优先级：支出波动 > 超支主因 > 现金流击穿 > 储蓄率。数字全部来自引擎。
    public static func deterministicHeadline(snapshot: AnalysisSnapshot, periodName: String) -> String {
        if let vol = snapshot.volatilityPercent, vol >= 40 {
            return "\(periodName)支出忽多忽少，波动 \(String(format: "%.0f", vol))%——试着把大额支出摊平"
        }
        if let growth = snapshot.topGrowth, let change = growth.changePercent {
            return "\(growth.name)比上期涨了 \(String(format: "%.0f", change))%，是超支主因"
        }
        if let breach = snapshot.timelineBreachDate {
            let days = Int(breach.timeIntervalSinceNow / 86_400)
            return "现金流 \(max(0, days)) 天后可能击穿缓冲，留意大额支出"
        }
        if let rate = snapshot.savingsRatePercent {
            return "\(periodName)储蓄率 \(String(format: "%.0f", rate))%"
        }
        return "\(periodName)收支概览"
    }

    var templateHeadline: String {
        Self.deterministicHeadline(snapshot: snapshot, periodName: periodName)
    }

    public var body: some View {
        let metrics = AnalysisMatrix.metrics(from: snapshot, periodName: periodName)
        Section {
            VStack(alignment: .leading, spacing: YZSpacing.medium) {
                HStack(spacing: 6) {
                    Image(systemName: YZGlyph.sparkles.symbol)
                        .font(YZTypography.icon(12))
                        .foregroundStyle(Color.accentColor.opacity(0.7))
                    Text("洞察")
                        .font(YZTypography.meta.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                if metrics.isEmpty {
                    // 空态：数据不足时如实说明，而不是整卡消失（用户会以为功能没做）。
                    Text("数据还在积累中。记满一周、或在「我的」里设一个现金底线，这里就会出现储蓄率、支出波动、超支归因等多维分析。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    // AI 措辞优先；无措辞/空 → 确定性模板（数字全部来自引擎）
                    Text(aiSummary?.isEmpty == false ? aiSummary! : templateHeadline)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    // 指标矩阵（2 列网格）
                    let columns = [GridItem(.flexible(), spacing: YZSpacing.medium),
                                   GridItem(.flexible(), spacing: YZSpacing.medium)]
                    LazyVGrid(columns: columns, spacing: YZSpacing.medium) {
                        ForEach(metrics) { metric in
                            AnalysisMetricCell(metric: metric)
                        }
                    }

                    // 超支归因：引擎已按正贡献归一化降序，取前 3——回答"为什么多了"。
                    // 全线下跌或空账本时 contribution 为空，整块不渲染（不摆 0 冒充归因）。
                    if !snapshot.contribution.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("超支归因")
                                .font(YZTypography.meta.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(snapshot.contribution.prefix(3), id: \.categoryName) { slice in
                                HStack(spacing: YZSpacing.small) {
                                    Text(slice.categoryName)
                                        .font(YZTypography.meta)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: YZSpacing.small)
                                    // 占比条（一眼看出是"谁"在推高）
                                    GeometryReader { geo in
                                        ZStack(alignment: .trailing) {
                                            Capsule().fill(.quaternary)
                                            Capsule()
                                                .fill(Color.orange.opacity(0.6))
                                                .frame(width: max(3, geo.size.width * min(1, slice.sharePercent / 100)))
                                        }
                                    }
                                    .frame(height: 5)
                                    .frame(maxWidth: 90)
                                    Text("+\(YZMoney.format(minor: slice.deltaMinor))")
                                        .font(YZTypography.meta)
                                        .monospacedDigit()
                                        .foregroundStyle(.orange)
                                    Text(String(format: "%.0f%%", slice.sharePercent))
                                        .font(YZTypography.micro)
                                        .monospacedDigit()
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 34, alignment: .trailing)
                                }
                            }
                        }
                        .padding(.top, YZSpacing.small)
                    }
                }
            }
            .padding(YZSpacing.large)
            .frame(maxWidth: .infinity, alignment: .leading)
            .yzBrandCard()
            .padding(.horizontal, YZSpacing.large)
            .listRowSeparator(.hidden)
        }
    }
}

struct AnalysisMetricCell: View {
    let metric: AnalysisMetric

    private var tint: Color {
        switch metric.tint {
        case "green": return .green
        case "orange": return .orange
        case "red": return .red
        case "teal": return .teal
        default: return Color.accentColor
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(metric.label)
                .font(YZTypography.meta)
                .foregroundStyle(.secondary)
            Text(metric.value)
                .font(.headline)
                .monospacedDigit()
                .foregroundStyle(tint)
                .contentTransition(.numericText())
                .minimumScaleFactor(0.7)
                .lineLimit(1)
            Text(metric.caption)
                .font(YZTypography.micro)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YZSpacing.medium)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
