import SwiftUI

// 首页「最近上新」卡。逻辑（目录/已看过滤）在 ReleaseHighlights；
// 本视图只管亮相与退场：看过即隐，不与主流程抢位。
// 视觉沿用 SafeToSpendCard 的卡片语言（青色渐变 + 描边 + 竖排品牌间距）。

public struct ReleaseHighlightsCard: View {
    let items: [ReleaseHighlight]
    /// 点条目：标记已看 + 跳到建议的标签页。
    let onOpen: @MainActor (ReleaseHighlight) -> Void
    /// 「知道了」：全部标记已看（卡片整张退场）。
    let onDismissAll: @MainActor () -> Void

    @State private var appeared = false

    public init(
        items: [ReleaseHighlight],
        onOpen: @escaping @MainActor (ReleaseHighlight) -> Void,
        onDismissAll: @escaping @MainActor () -> Void
    ) {
        self.items = items
        self.onOpen = onOpen
        self.onDismissAll = onDismissAll
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: YZSpacing.medium) {
            HStack {
                Label("最近上新", systemImage: "sparkles")
                    .font(YZTypography.meta.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Spacer()
                Button {
                    Haptics.selection()
                    onDismissAll()
                } label: {
                    Text("知道了")
                        .font(YZTypography.meta)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.quaternary, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("知道了，不再展示上新提示")
            }
            ForEach(items) { item in
                Button {
                    Haptics.selection()
                    onOpen(item)
                } label: {
                    HStack(alignment: .top, spacing: YZSpacing.medium) {
                        Image(systemName: item.icon)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 30, height: 30)
                            .background(Color.accentColor.opacity(0.12), in: Circle())
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title)
                                .font(YZTypography.primary.weight(.medium))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            Text(item.detail)
                                .font(YZTypography.meta)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                        if item.tab.map({ itemsHaveTab($0) }) == true {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(minHeight: 44)   // 触控目标下限，与输入条控件同标准
                .accessibilityElement(children: .combine)
                .accessibilityHint(item.tab == nil ? "看过后不再展示" : "跳转并标记已看")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YZSpacing.large)
        .background(
            LinearGradient(
                colors: [Color.accentColor.opacity(0.14), Color.accentColor.opacity(0.05)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.15), lineWidth: 1)
        )
        .padding(.horizontal, YZSpacing.large)
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 10)
        .onAppear {
            withAnimation(.snappy(duration: 0.35)) { appeared = true }
        }
    }

    /// 建议跳转的标签页是否真实存在（防目录写错 tab 越界跳转）。
    private func itemsHaveTab(_ tab: Int) -> Bool {
        (0...3).contains(tab)
    }
}
