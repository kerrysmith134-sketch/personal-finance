import SwiftUI
import YuzhangDomain

// 币种选择器（U4）：海外消费时记外币账。
//
// 用户需求（原话）："根据位置检测并自动匹配货币，但应该支持修改，
// 比如我在国外可能在国内买东西，就要修改人民币，也可能付的是美金。
// 货币很多的时候就用搜索的关键词，国家和币种等来匹配。"
//
// 三条设计：
// 1. **位置自动匹配**：首次打开时按设备区域推荐币种（JP→JPY、US→USD…），
//    但**不静默替换**——推荐只是默认值，用户可见可改。
// 2. **可修改**：每笔都能改（国外可能用人民币付款、也可能付美金）。
// 3. **搜索**：按中文名/英文名/ISO 代码/国家名匹配（"日"→JPY、"japan"→JPY、"JPY"→JPY）。

/// 一条可选币种：ISO 代码 + 中文名 + 常见国家/地区（供搜索与位置匹配）。
public struct CurrencyOption: Identifiable, Hashable, Sendable {
    public let code: CurrencyCode
    public let chineseName: String
    public let countries: [String]      // 中文国家/地区名（供搜索）
    public let countriesEN: [String]    // 英文国家/地区名（供搜索）
    public let regionCode: String       // ISO 3166-1 alpha-2（供位置匹配）

    public var id: String { code.rawValue }

    public init(code: CurrencyCode, chineseName: String, countries: [String], countriesEN: [String] = [], regionCode: String) {
        self.code = code
        self.chineseName = chineseName
        self.countries = countries
        self.countriesEN = countriesEN
        self.regionCode = regionCode
    }
}

public enum CurrencyCatalog {
    /// 主要币种（按使用频率排序）。不全列——搜索按需匹配，列表太长反而难找。
    public static let options: [CurrencyOption] = [
        CurrencyOption(code: .cny, chineseName: "人民币", countries: ["中国", "中国大陆"], countriesEN: ["China"], regionCode: "CN"),
        CurrencyOption(code: .usd, chineseName: "美元", countries: ["美国", "加拿大", "澳大利亚"], countriesEN: ["United States", "USA", "Canada", "Australia"], regionCode: "US"),
        CurrencyOption(code: .jpy, chineseName: "日元", countries: ["日本"], countriesEN: ["Japan"], regionCode: "JP"),
        CurrencyOption(code: .eur, chineseName: "欧元", countries: ["德国", "法国", "意大利", "西班牙", "荷兰", "葡萄牙", "奥地利", "爱尔兰", "芬兰"], countriesEN: ["Germany", "France", "Italy", "Spain", "Netherlands", "Portugal", "Austria", "Ireland", "Finland"], regionCode: "DE"),
        CurrencyOption(code: CurrencyCode(unchecked: "HKD"), chineseName: "港币", countries: ["中国香港"], countriesEN: ["Hong Kong"], regionCode: "HK"),
        CurrencyOption(code: CurrencyCode(unchecked: "GBP"), chineseName: "英镑", countries: ["英国"], countriesEN: ["United Kingdom", "UK", "Great Britain"], regionCode: "GB"),
        CurrencyOption(code: CurrencyCode(unchecked: "KRW"), chineseName: "韩元", countries: ["韩国"], countriesEN: ["South Korea", "Korea"], regionCode: "KR"),
        CurrencyOption(code: CurrencyCode(unchecked: "THB"), chineseName: "泰铢", countries: ["泰国"], countriesEN: ["Thailand"], regionCode: "TH"),
        CurrencyOption(code: CurrencyCode(unchecked: "SGD"), chineseName: "新加坡元", countries: ["新加坡"], countriesEN: ["Singapore"], regionCode: "SG"),
        CurrencyOption(code: CurrencyCode(unchecked: "AUD"), chineseName: "澳元", countries: ["澳大利亚"], countriesEN: ["Australia"], regionCode: "AU"),
        CurrencyOption(code: CurrencyCode(unchecked: "CAD"), chineseName: "加元", countries: ["加拿大"], countriesEN: ["Canada"], regionCode: "CA"),
        CurrencyOption(code: CurrencyCode(unchecked: "MYR"), chineseName: "马来西亚林吉特", countries: ["马来西亚"], countriesEN: ["Malaysia"], regionCode: "MY"),
    ]

    /// 按 ISO 区域码找推荐币种（位置自动匹配的入口）。
    public static func option(forRegion regionCode: String) -> CurrencyOption? {
        options.first { $0.regionCode == regionCode.uppercased() }
    }

    /// 按币种代码取展示用的中文名（"JPY" → "日元"）。
    /// 用于提示/文案里给币种一个可读名字，而不是把裸 ISO 码丢给用户。
    public static func chineseName(for code: CurrencyCode) -> String? {
        options.first { $0.code == code }?.chineseName
    }

    /// 按关键词搜索：ISO 代码 / 中文名 / 国家名，前缀匹配优先。
    public static func search(_ query: String) -> [CurrencyOption] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return options }
        let scored = options.compactMap { option -> (CurrencyOption, Int)? in
            if option.code.rawValue.lowercased() == q { return (option, 0) }
            if option.code.rawValue.lowercased().hasPrefix(q) { return (option, 1) }
            if option.chineseName.contains(q) { return (option, 2) }
            if option.countries.contains(where: { $0.contains(q) }) { return (option, 3) }
            if option.countriesEN.contains(where: { $0.lowercased().contains(q) }) { return (option, 4) }
            if option.code.rawValue.lowercased().contains(q) { return (option, 5) }
            return nil
        }
        return scored.sorted { $0.1 < $1.1 }.map { $0.0 }
    }
}

/// 币种选择 sheet：搜索 + 位置推荐 + 手动选。
public struct CurrencyPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    /// 位置推荐的币种（首次进入时按设备区域设置；用户可随时改）。
    let recommended: CurrencyOption?
    let onSelect: (CurrencyOption) -> Void

    public init(recommended: CurrencyOption?, onSelect: @escaping (CurrencyOption) -> Void) {
        self.recommended = recommended
        self.onSelect = onSelect
    }

    private var results: [CurrencyOption] {
        query.isEmpty ? CurrencyCatalog.options : CurrencyCatalog.search(query)
    }

    public var body: some View {
        NavigationStack {
            List {
                if !query.isEmpty, recommended != nil, results.isEmpty {
                    Section("没找到") {
                        Text("试试搜中文名（日元）、英文名（JPY）或国家（日本）")
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                }
                if query.isEmpty, let rec = recommended {
                    Section {
                        Button {
                            onSelect(rec); dismiss()
                        } label: {
                            HStack {
                                Label("推荐：\(rec.chineseName)（\(rec.code.rawValue)）", systemImage: YZGlyph.locationFill.symbol)
                                    .foregroundStyle(Color.accentColor)
                                Spacer()
                                Image(systemName: YZGlyph.checkmarkCircleFill.symbol).foregroundStyle(Color.accentColor)
                            }
                        }
                    } footer: {
                        Text("按设备当前位置推荐。如果你在用别国货币（比如在国外用人民币付款），直接搜或选。")
                    }
                }
                Section(query.isEmpty ? "常用币种" : "搜索结果") {
                    ForEach(results) { option in
                        Button {
                            onSelect(option); dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(option.chineseName)（\(option.code.rawValue)）")
                                        .font(YZTypography.primary)
                                        .foregroundStyle(.primary)
                                    if !option.countries.isEmpty {
                                        Text(option.countries.prefix(3).joined(separator: "、"))
                                            .font(YZTypography.meta)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "搜币种、国家或代码（如 日元 / Japan / JPY）")
            .navigationTitle("选择币种")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}