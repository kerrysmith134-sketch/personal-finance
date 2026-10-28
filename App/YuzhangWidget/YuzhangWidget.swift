import WidgetKit
import SwiftUI
import YuzhangProduct

// 语账小组件：只读 App 写在 App Group 里的**快照 JSON**。
//
// 为什么不在小组件里开库重放：小组件读时限很短，SQLite + 账本重放会超时；
// 而快照是 O(1)，且账本本体不出 App 沙盒（隐私承诺的最小暴露面）。
//
// 数据不完整时（快照带 `dataCompleteness != complete` 或账本被清空）：
// **只展示"暂定/无数据"状态，不展示金额**——小组件上的数字会被当成"现在有多少钱"。

struct YuzhangSummaryEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
    let age: TimeInterval?
    let note: String?
}

struct YuzhangSummaryProvider: TimelineProvider {
    func placeholder(in context: Context) -> YuzhangSummaryEntry {
        YuzhangSummaryEntry(date: Date(), snapshot: nil, age: nil, note: "正在读取…")
    }

    func getSnapshot(in context: Context, completion: @escaping (YuzhangSummaryEntry) -> Void) {
        completion(entry(now: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<YuzhangSummaryEntry>) -> Void) {
        let now = Date()
        let current = entry(now: now)
        // 15 分钟刷新一次：快照本身有 6 小时保鲜期，刷新只是"顺便发现新数据"。
        let next = now.addingTimeInterval(15 * 60)
        completion(Timeline(entries: [current], policy: .after(next)))
    }

    private func entry(now: Date) -> YuzhangSummaryEntry {
        switch WidgetSnapshotStore.read(now: now) {
        case .missing:
            // App Group 未启用 / 从未写过：如实说"打开 App 同步"，而不是显示一个编造的数字。
            return YuzhangSummaryEntry(date: now, snapshot: nil, age: nil, note: "打开 App 同步数据")
        case .fresh(let snapshot):
            return YuzhangSummaryEntry(date: now, snapshot: snapshot, age: nil, note: nil)
        case .stale(let snapshot, let age):
            return YuzhangSummaryEntry(date: now, snapshot: snapshot, age: age, note: "数据较旧")
        }
    }
}

struct YuzhangSummaryWidgetView: View {
    let entry: YuzhangSummaryEntry

    /// 数字旁的完整性标注（nil = 无需说明）。
    private var completenessNote: String? {
        guard let snapshot = entry.snapshot else { return nil }
        return snapshot.completenessNote
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("这个月还能放心花")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let snapshot = entry.snapshot {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(snapshot.safeToSpendText)
                        .font(.title3.weight(.semibold))
                        .monospacedDigit()
                    if let note = completenessNote {
                        Text(note).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Text("已花 " + snapshot.monthSpentText + " · 进度 " + "\(snapshot.monthProgressPercent)%")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if let trend = snapshot.safeToSpendTrend, trend.count > 1 {
                    TrendBars(points: trend)
                        .frame(height: 18)
                        // 趋势条本身是纯视觉元素：给 VoiceOver 一句话，而不是让它去读 7 个数字。
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(WidgetSnapshot.trendSummary(trend) ?? "最近 7 天趋势")
                }
                if let alert = snapshot.budgetAlert {
                    Text(alert).font(.caption2).foregroundStyle(.orange)
                }
                if let note = entry.note {
                    Text(note).font(.caption2).foregroundStyle(.tertiary)
                }
            } else {
                Text(entry.note ?? "打开 App 同步数据")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

/// 7 天趋势：只画"有没有变多/变少"，不显示坐标轴（小组件空间有限）。
/// 高度按当天文本里解析出的数字归一化；解析不出数字的点跳过。
private struct TrendBars: View {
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

@main
struct YuzhangWidget: Widget {
    let kind = "YuzhangSummary"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: YuzhangSummaryProvider()) { entry in
            YuzhangSummaryWidgetView(entry: entry)
        }
        .configurationDisplayName("本月可放心花")
        .description("看这个月还能放心花多少，以及最近 7 天的变化。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
