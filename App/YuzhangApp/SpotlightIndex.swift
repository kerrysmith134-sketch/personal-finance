import Foundation
@preconcurrency import CoreSpotlight
import UniformTypeIdentifiers
import YuzhangDomain
import YuzhangShared

// Spotlight 索引：让交易出现在系统搜索里，点一下直接回到账本。
// 这是"系统级惊喜"——用户不必打开 App 也能找到某笔账，而 App 无需为此增加任何按钮。
//
// 复杂度留在我们这边：增量索引（按需重建，删除消失的条目）、
// 标题里包含金额/商户/分类让搜索命中率最大化。

enum SpotlightIndex {
    static let domainIdentifier = "app.yuzhang.transactions"

    /// 重建索引（增量：先删旧再写新，避免残留已删除交易）。
    /// 用完整重建而非逐条 diff：交易量级（万级）下 CoreSpotlight 批处理足够快，
    /// 而增量 diff 的复杂度与 bug 面不值得。
    static func reindex(
        transactions: [Transaction],
        merchantNames: [MerchantID: String],
        categoryNames: [CategoryID: String],
        limit: Int = 3_000
    ) async {
        let index = CSSearchableIndex.default()
        let recent = transactions
            .filter { $0.countsTowardTotals }
            .sorted { $0.occurredAt > $1.occurredAt }
            .prefix(limit)

        var items: [CSSearchableItem] = []
        for transaction in recent {
            let merchant = transaction.merchantID.flatMap { merchantNames[$0] }
            let category = transaction.categoryID.flatMap { categoryNames[$0] }
            let amount = formatYuan(transaction.amount.minorUnits)

            let attributes = CSSearchableItemAttributeSet(contentType: .content)
            attributes.title = [merchant, amount].compactMap { $0 }.joined(separator: " ")
            attributes.displayName = attributes.title
            attributes.contentDescription = [
                transaction.type == .income ? "收入" : (transaction.type == .transfer ? "转账" : "支出"),
                category,
                dateText(transaction.occurredAt),
                transaction.note,
            ].compactMap { $0 }.joined(separator: " · ")
            // 关键词给足：商户、分类、类型、金额、备注都能命中
            attributes.keywords = [merchant, category, amount, transaction.note]
                .compactMap { $0 }
                .filter { !$0.isEmpty }

            let item = CSSearchableItem(
                uniqueIdentifier: "tx-\(transaction.id.rawValue.uuidString)",
                domainIdentifier: domainIdentifier,
                attributeSet: attributes
            )
            item.expirationDate = Date.distantFuture
            items.append(item)
        }

        // 批量删除 + 写入（失败静默：索引是增强能力，不能影响记账主链路）
        let snapshot = items
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            index.deleteSearchableItems(withDomainIdentifiers: [domainIdentifier]) { _ in
                guard !snapshot.isEmpty else { continuation.resume(); return }
                index.indexSearchableItems(snapshot) { _ in continuation.resume() }
            }
        }
    }

    /// 清空本 App 的索引（清空数据时调用）。
    /// 不复用 reindex(transactions: [])：那依赖"重建时一定会先删域"这个实现细节，
    /// 而"清空"是隐私承诺的一部分，值得有自己的、读得懂的入口。
    static func clear() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domainIdentifier]) { _ in
                continuation.resume()
            }
        }
    }

    /// Spotlight 结果 → 交易 ID（App 收到 NSUserActivity 后跳转用）。
    static func transactionID(from uniqueIdentifier: String) -> TransactionID? {
        guard uniqueIdentifier.hasPrefix("tx-") else { return nil }
        let raw = String(uniqueIdentifier.dropFirst(3))
        return UUID(uuidString: raw).map(TransactionID.init)
    }

    /// 统一走 Shared 的 MoneyText（Spotlight 里显示的钱也必须和 App 里一模一样）。
    static func formatYuan(_ minorUnits: Int64) -> String {
        MoneyText.format(minor: minorUnits)
    }

    static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
        return formatter.string(from: date)
    }
}
