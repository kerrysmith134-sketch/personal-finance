import Foundation

// 备份恢复 / 账单导入的**用户可见结果文案**（AppModel 拆分第二梯队第四批）。
//
// 为什么下沉：这两段原来长在 AppModel 里，多分支、易回归、**零测试**
// （App target 没有测试入口）。它们属于项目最在意的「诚实文案」类，
// 每一条分支都对应一次真实缺陷：
//   - 部分恢复说成「恢复完成」（C-06/C-32）→ 用户以为账目齐全；
//   - 静默副作用不报（新建分类/账户、清空商户列）→ 用户只看到"东西变少了"；
//   - 解析跳过的行不报 → 少了几笔钱用户还不知道。
// 下沉后用测试钉住每条分支的措辞与顺序；Product 不引 YuzhangData，
// 恢复报告的输入用本层的 Input（AppModel 薄映射）。

// MARK: - 备份恢复

public enum RestoreOutcomeCopy {
    /// 恢复报告里**用户可见**的那部分事实（AppModel 从 `RestoreReport` 薄映射过来）。
    public struct Input: Sendable, Equatable {
        /// 有记录被跳过/回滚 → 界面必须改口径，不能说"恢复完成"（C-06/C-32）。
        public let isPartial: Bool
        public let insertedTotal: Int
        public let skippedTotal: Int
        public let transactionsInserted: Int
        public let transactionsExisting: Int
        /// 备份文件里原本有多少笔交易（与报告对不上时要说清）。
        public let backupTransactionCount: Int
        /// 恢复后自检发现的不一致（含分类/商户悬空）。
        public let inconsistencies: [String]
        public let staleTracesCleared: Int
        public let personalizationRestored: Int

        public init(
            isPartial: Bool, insertedTotal: Int, skippedTotal: Int,
            transactionsInserted: Int, transactionsExisting: Int, backupTransactionCount: Int,
            inconsistencies: [String], staleTracesCleared: Int, personalizationRestored: Int
        ) {
            self.isPartial = isPartial
            self.insertedTotal = insertedTotal
            self.skippedTotal = skippedTotal
            self.transactionsInserted = transactionsInserted
            self.transactionsExisting = transactionsExisting
            self.backupTransactionCount = backupTransactionCount
            self.inconsistencies = inconsistencies
            self.staleTracesCleared = staleTracesCleared
            self.personalizationRestored = personalizationRestored
        }
    }

    /// 顺序固定：先计数结论 → 备份总数（对不上时）→ 不一致（只展示第一条）
    /// → 恢复语义副作用（作废留痕/个人化数据）。
    public static func message(_ input: Input) -> String {
        var message = input.isPartial
            ? "恢复了一部分：新增 \(input.insertedTotal) 条，已存在跳过 \(input.skippedTotal) 条"
            : "恢复完成：新增 \(input.insertedTotal) 条，已存在跳过 \(input.skippedTotal) 条"
        if input.transactionsInserted + input.transactionsExisting != input.backupTransactionCount {
            message += "；备份中共 \(input.backupTransactionCount) 笔交易"
        }
        if !input.inconsistencies.isEmpty {
            message += "。有 \(input.inconsistencies.count) 处不一致已跳过：\(input.inconsistencies.first ?? "")"
        }
        // 旧留痕被作废要说原因：否则用户看到"上次回答的证据"消失，会以为程序丢数据。
        if input.staleTracesCleared > 0 {
            message += "；恢复语义是回到备份那一刻，已作废 \(input.staleTracesCleared) 条旧问答留痕"
        }
        // 个人化数据恢复量要如实报：这些丢了不影响金额，没有别的机制会提醒用户。
        if input.personalizationRestored > 0 {
            message += "；另恢复了 \(input.personalizationRestored) 项个人化数据（标签/学到的词/小票明细）"
        }
        return message
    }
}

// MARK: - 账单导入

/// 账单导入的结果事实（AppModel 从 `ImportResult` + 解析错误薄映射过来）。
public struct ImportOutcome: Sendable, Equatable {
    public let platform: String
    public let imported: Int
    public let duplicatesSkipped: Int
    public let categoriesCreated: Int
    /// 文件里的账户列会在本机**新建账户**——与分类同理，用户有权知道。
    public let accountsCreated: Int
    public let failedCount: Int
    /// 解析阶段被跳过的行原因（不计收支/交易关闭/字段异常…）——静默丢行等于少记账。
    public let skippedLineReasons: [String]

    public init(
        platform: String, imported: Int, duplicatesSkipped: Int,
        categoriesCreated: Int, accountsCreated: Int, failedCount: Int,
        skippedLineReasons: [String]
    ) {
        self.platform = platform
        self.imported = imported
        self.duplicatesSkipped = duplicatesSkipped
        self.categoriesCreated = categoriesCreated
        self.accountsCreated = accountsCreated
        self.failedCount = failedCount
        self.skippedLineReasons = skippedLineReasons
    }
}

public enum ImportOutcomeCopy {
    /// 成功路径的结果文案。顺序固定：导入数 → 重复 → 新建分类 → **新建账户**
    /// → 失败 → 解析跳过行（取两条原因取样）。
    public static func message(_ outcome: ImportOutcome) -> String {
        var parts = ["已从\(outcome.platform)导入 \(outcome.imported) 笔"]
        if outcome.duplicatesSkipped > 0 {
            parts.append("跳过重复 \(outcome.duplicatesSkipped) 笔")
        }
        if outcome.categoriesCreated > 0 {
            parts.append("新建了 \(outcome.categoriesCreated) 个分类（来自文件里的分类列，可在「管理分类」里整理）")
        }
        // 账户此前**没有报**：文件里的账户列会在本机建账户（ImportResult 文档同理），
        // 用户看到账户列表多出几个没见过的名字却不知道来源——和分类同一类静默副作用。
        if outcome.accountsCreated > 0 {
            parts.append("新建了 \(outcome.accountsCreated) 个账户（来自文件里的账户列，请核对其余额）")
        }
        if outcome.failedCount > 0 {
            parts.append("失败 \(outcome.failedCount) 笔")
        }
        if !outcome.skippedLineReasons.isEmpty {
            let sample = outcome.skippedLineReasons.prefix(2).joined(separator: "；")
            parts.append("跳过 \(outcome.skippedLineReasons.count) 行（\(sample)）")
        }
        return parts.joined(separator: "，")
    }

    /// 解析阶段一条都没进（未识别格式 / 全部被跳过）时的文案：
    /// 给出前两条**带行号**的原因取样 + 跳过总数（否则用户只知道"没导入"）。
    public static func parseFailureMessage(skippedLines: [(line: Int, reason: String)]) -> String {
        guard !skippedLines.isEmpty else { return "未识别的账单格式" }
        let sample = skippedLines.prefix(2).map { "第 \($0.line) 行 \($0.reason)" }.joined(separator: "；")
        return "没解析出可导入的记录：\(sample)（共 \(skippedLines.count) 行被跳过）"
    }
}
