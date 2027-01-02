import SwiftUI

/// 图标目录预览（docs/47 §8.4）：开发/QA 可见，覆盖语义图标与功能 glyph、多字号。
/// 入口：`yuzhang.debugMeRoute = iconCatalog`（QA 深链，不出现在普通设置列表里）。
public struct YZIconCatalogPreview: View {
    /// 规范要求覆盖的字号阶（pt）。
    public static let sampleSizes: [CGFloat] = [16, 20, 24, 28]

    public init() {}

    public var body: some View {
        List {
            Section {
                ForEach(YZIconName.allCases, id: \.self) { name in
                    HStack(spacing: 12) {
                        ForEach(Array(Self.sampleSizes.enumerated()), id: \.offset) { _, size in
                            YZIcon(name, size: size, tint: .primary, decorative: true)
                        }
                        Text(name.accessibilityLabel)
                            .font(YZTypography.primary)
                        Spacer(minLength: 8)
                        Text(name.rawValue)
                            .font(YZTypography.micro)
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                }
            } header: {
                Text("语义图标 YZIconName（\(YZIconName.allCases.count)）")
            } footer: {
                Text("状态/动作图标：带中文无障碍标签与回退；16 / 20 / 24 / 28pt 四档。")
            }

            Section {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                    ForEach(YZGlyph.allCases, id: \.self) { glyph in
                        VStack(spacing: 4) {
                            Image(systemName: glyph.symbol)
                                .font(YZTypography.icon(20))
                                .frame(width: 36, height: 36)
                                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            Text(glyph.rawValue)
                                .font(YZTypography.micro)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("功能图标 \(glyph.rawValue)")
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("功能 glyph YZGlyph（\(YZGlyph.allCases.count)）")
            }
        }
        .navigationTitle("图标目录")
    }
}
