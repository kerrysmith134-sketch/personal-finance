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

    var body: some View {
        WidgetSummaryView(snapshot: entry.snapshot, note: entry.note)
            .containerBackground(.fill.tertiary, for: .widget)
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
