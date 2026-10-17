import Foundation

// **备份里的个人化数据**（跨设备可移植的形状）。
//
// ## 为什么必须单独定义，而不是直接塞模型类型
//
// 这些数据在两台设备间**不能靠 ID 对齐**：分类、标签、交易都是随机 UUID，
// 换机后新库不可能有同样的 ID。所以备份里要存的是**名字**（唯一能跨设备对齐的键），
// 恢复时按名字重建引用——这与 `Backup.categoryNames` / `merchantNames` 是同一个道理。
//
// ## 为什么必须进备份（这件事曾经是个静默缺口）
//
// 这个 App 的价值有相当一部分在**学到的东西**上：记住的说法、归属、小票拆分。
// 备份如果只装"账号/交易/事件"，换机后这些全部丢失，
// 而**账目看起来完好**——备份成功、恢复成功、余额对得上，只有用户自己知道少了东西。
// 这类缺口最危险的地方正是"没有任何机制会报错"。

/// 一个身份标签（按**名字**跨设备对齐）。
public struct BackupBeneficiaryTag: Codable, Hashable, Sendable {
    /// 源设备上的 UUID。**不带它就没法重连**：备份里的交易存着源设备的
    /// `beneficiary_tag_id`，而本机重建标签会得到新 ID——
    /// 不建"旧 ID → 新 ID"的映射，插入交易时会**外键失败**（实测踩到：
    /// 整个恢复事务因此回滚，连账目都恢复不了）。
    public let id: UUID
    public let name: String
    public let sortOrder: Int

    public init(id: UUID, name: String, sortOrder: Int) {
        self.id = id
        self.name = name
        self.sortOrder = sortOrder
    }
}

/// 一条学到的"词 → 分类"映射（按**名字**跨设备对齐）。
///
/// 这是用户"手动改一次就记住"的那份数据，丢了等于学习从零开始。
public struct BackupLearnedKeyword: Codable, Hashable, Sendable {
    public let keyword: String
    public let categoryName: String
    public let sourceMerchant: String?

    public init(keyword: String, categoryName: String, sourceMerchant: String? = nil) {
        self.keyword = keyword
        self.categoryName = categoryName
        self.sourceMerchant = sourceMerchant
    }
}

/// 一笔交易的分类拆分（购物小票：一笔支付 × 多个分类）。
///
/// 用**交易的旧 UUID** 关联：备份里本来就带着交易本身（`Backup.transactions`），
/// 所以恢复时能知道"这笔的旧 ID 映射到了新库的哪个 ID"。
///
/// 为什么不用幂等键：它保存在单独的 `transaction_operations` 表里、**不进备份**，
/// 用它关联会得到一个查不到的键（实测踩到：`transactions` 表根本没有那一列）。
public struct BackupCategorySplit: Codable, Hashable, Sendable {
    /// 交易在**源设备**上的 UUID（恢复时据此重连到新库的新 ID）。
    public let transactionID: UUID
    public let categoryName: String
    public let amountMinor: Int64
    public let itemNames: [String]

    public init(
        transactionID: UUID, categoryName: String,
        amountMinor: Int64, itemNames: [String] = []
    ) {
        self.transactionID = transactionID
        self.categoryName = categoryName
        self.amountMinor = amountMinor
        self.itemNames = itemNames
    }
}

/// 备份里的全部个人化数据。
public struct BackupPersonalization: Codable, Hashable, Sendable {
    public let beneficiaryTags: [BackupBeneficiaryTag]
    public let learnedKeywords: [BackupLearnedKeyword]
    public let categorySplits: [BackupCategorySplit]

    public init(
        beneficiaryTags: [BackupBeneficiaryTag] = [],
        learnedKeywords: [BackupLearnedKeyword] = [],
        categorySplits: [BackupCategorySplit] = []
    ) {
        self.beneficiaryTags = beneficiaryTags
        self.learnedKeywords = learnedKeywords
        self.categorySplits = categorySplits
    }

    public var isEmpty: Bool {
        beneficiaryTags.isEmpty && learnedKeywords.isEmpty && categorySplits.isEmpty
    }
}
