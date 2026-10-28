import SwiftUI

/// 小组件的**视觉层**（放在 Product 里而不是扩展里，为的是可渲染、可测）。
///
/// 为什么抽出来：小组件扩展的 UI 在单元测试里跑不起来（需要 WidgetKit 上下文），
/// 而"数据不完整时到底显示了什么"恰恰是最容易出错的一层——
/// 抽成普通 SwiftUI 视图后，App 宿主测试可以 `ImageRenderer` 真渲染成图并断言。
public struct WidgetSummaryView: View {
    public let snapshot: WidgetSnapshot?
    /// 额外说明（"数据较旧"/"打开 App 同步数据"），nil = 不显示。
    public let note: String?

    public init(snapshot: WidgetSnapshot?, note: String? = nil) {
        self.snapshot = snapshot
        self.note = note
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("这个月还能放心花")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let snapshot {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(snapshot.safeToSpendText)
                        .font(.title3.weight(.semibold))
                        .monospacedDigit()
                    if let completeness = snapshot.completenessNote {
                        Text(completeness).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Text("已花 " + snapshot.monthSpentText + " · 进度 " + "\(snapshot.monthProgressPercent)%")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if let trend = snapshot.safeToSpendTrend, trend.count > 1 {
                    WidgetTrendBars(points: trend)
                        .frame(height: 18)
                        // 趋势条是纯视觉元素：给 VoiceOver 一句话，而不是读 7 个数字。
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(WidgetSnapshot.trendSummary(trend) ?? "最近 7 天趋势")
                }
                if let alert = snapshot.budgetAlert {
                    Text(alert).font(.caption2).foregroundStyle(.orange)
                }
                if let note {
                    Text(note).font(.caption2).foregroundStyle(.tertiary)
                }
            } else {
                Text(note ?? "打开 App 同步数据")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }
}

/// 7 天趋势：只画"有没有变多/变少"，不显示坐标轴（小组件空间有限）。
private struct WidgetTrendBars: View {
    let points: [WidgetSnapshot.TrendPoint]

    private func value(_ text: String) -> Double? {
        let digits = text.filter { $0.isNumber || $0 == "." || $0 == "-" }
        return Double(digits)
    }

    var body: some View {
        let values = points.compactMap { value($0.text) }
        let maxValue = values.max() ?? 1
        let minValue = values.min() ?? 0
        let span = max(maxValue - minValue, 1)
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                let height = ((value(point.text) ?? minValue) - minValue) / span
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(point.approximate ? Color.secondary.opacity(0.35) : Color.accentColor.opacity(0.75))
                    .frame(maxWidth: .infinity)
                    .frame(height: 4 + 14 * height)
            }
        }
    }
}
