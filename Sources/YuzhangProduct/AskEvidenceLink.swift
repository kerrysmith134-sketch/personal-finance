import Foundation
import YuzhangDomain

/// 把 Ask 答案卡里的证据行解析成**真实的去处**。
///
/// 为什么不能让 UI 靠字符串猜：证据行的形状不止一种——
/// `餐饮：+¥120，贡献 30%`、`区间：2026-10-01 起`、`分类：餐饮 8 笔`、
/// `与首页「可放心使用」卡上的数字一致（…）`。
/// 此前 UI 取冒号前的字串当分类名，于是「区间」「分类」也被当成分类，
/// 点进去是一张空列表——**画着箭头的按钮却什么都不给**。
/// 这里用**用户自己的分类表**校验：冒号前不是真分类，就不给箭头。
public enum AskEvidenceLink: Equatable, Sendable {
    /// 指向该分类的交易明细。
    case category(String)
    /// 没有可下钻的去处。诚实：不给箭头，也不假装能点。
    case none

    public static func resolve(_ line: String, knownCategories: Set<String>) -> AskEvidenceLink {
        guard let separator = firstSeparator(in: line) else { return .none }
        let head = String(line[line.startIndex..<separator]).trimmingCharacters(in: .whitespaces)
        let tail = String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespaces)

        if knownCategories.contains(head) { return .category(head) }
        // `分类：餐饮 8 笔`——前缀是标签，值里的第一个词才是分类名。
        if head == "分类", let first = tail.split(whereSeparator: \.isWhitespace).first,
           knownCategories.contains(String(first)) {
            return .category(String(first))
        }
        return .none
    }

    private static func firstSeparator(in line: String) -> String.Index? {
        let full = line.firstIndex(of: "：")
        let half = line.firstIndex(of: ":")
        switch (full, half) {
        case let (f?, h?): return min(f, h)
        case let (f?, nil): return f
        case let (nil, h?): return h
        case (nil, nil): return nil
        }
    }
}

/// 证据节点 → 原始交易（INV-16：任何结论 ≤3 次点击回到原始交易）。
/// 链上的 `.transaction` 节点 `sourceID` 存的是交易 UUID，但**只有仍在当前已加载窗口里的
/// 交易才点得开**；找不到就如实不给箭头，而不是打开一个空详情页。
public enum LedgerTraceLink {
    public static func transaction(sourceID: String, in transactions: [Transaction]) -> Transaction? {
        guard isUUIDLike(sourceID) else { return nil }
        let target = sourceID.uppercased()
        return transactions.first { $0.id.rawValue.uuidString.uppercased() == target }
    }

    /// UUID 形状判断：用来决定副标题里要不要显示这一串 ID
    /// （对用户没有意义的 `A1B2C3D4…` 此前就在屏幕上）。
    public static func isUUIDLike(_ text: String) -> Bool {
        guard text.count == 36 else { return false }
        let groups = text.split(separator: "-", omittingEmptySubsequences: false).map(\.count)
        return groups == [8, 4, 4, 4, 12]
    }
}
