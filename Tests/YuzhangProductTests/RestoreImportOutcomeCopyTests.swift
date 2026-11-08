import XCTest
import YuzhangFinance
@testable import YuzhangProduct

/// 备份恢复 / 账单导入的**用户可见结果文案**（AppModel 第二梯队第四批）。
///
/// 为什么下沉：这两段文案原来长在 AppModel 里——多分支、易回归、**且没有任何测试**
/// （App target 没有测试入口）。它们属于项目最在意的「诚实文案」类：
/// 部分恢复不能说成恢复完成（C-06/C-32）、静默副作用（新建分类/账户、
/// 清空商户列）必须报出来。
final class RestoreImportOutcomeCopyTests: XCTestCase {
    private func restoreInput(
        isPartial: Bool = false,
        insertedTotal: Int = 5,
        skippedTotal: Int = 0,
        transactionsInserted: Int = 5,
        transactionsExisting: Int = 0,
        backupTransactionCount: Int = 5,
        inconsistencies: [String] = [],
        staleTracesCleared: Int = 0,
        personalizationRestored: Int = 0
    ) -> RestoreOutcomeCopy.Input {
        RestoreOutcomeCopy.Input(
            isPartial: isPartial,
            insertedTotal: insertedTotal,
            skippedTotal: skippedTotal,
            transactionsInserted: transactionsInserted,
            transactionsExisting: transactionsExisting,
            backupTransactionCount: backupTransactionCount,
            inconsistencies: inconsistencies,
            staleTracesCleared: staleTracesCleared,
            personalizationRestored: personalizationRestored
        )
    }

    // MARK: - 备份恢复

    /// 完整恢复的基础文案（不计数的分支不出现）。
    func testRestoreCompleteBaseMessage() {
        XCTAssertEqual(
            RestoreOutcomeCopy.message(restoreInput()),
            "恢复完成：新增 5 条，已存在跳过 0 条"
        )
    }

    /// 部分成功**不许**说"恢复完成"（C-06/C-32：会让用户以为账目齐全了）。
    func testRestorePartialNeverSaysComplete() {
        let message = RestoreOutcomeCopy.message(
            restoreInput(isPartial: true, inconsistencies: ["事件 e1 指向不存在的交易"])
        )
        XCTAssertTrue(message.hasPrefix("恢复了一部分"), message)
        XCTAssertFalse(message.contains("恢复完成"), "部分恢复不能说完成：\(message)")
        XCTAssertTrue(message.contains("有 1 处不一致已跳过：事件 e1 指向不存在的交易"), message)
    }

    /// 备份里的交易数与报告对不上 → 要给出"备份中原本有多少笔"。
    func testRestoreReportsBackupTransactionCountOnMismatch() {
        let message = RestoreOutcomeCopy.message(
            restoreInput(transactionsInserted: 3, transactionsExisting: 0, backupTransactionCount: 5)
        )
        XCTAssertTrue(message.contains("；备份中共 5 笔交易"), message)
    }

    /// 不一致只报**第一条**给用户看（全列出来会淹没结论）+ 总数。
    func testRestoreInconsistencyShowsCountAndFirst() {
        let message = RestoreOutcomeCopy.message(
            restoreInput(isPartial: true, inconsistencies: ["第一条", "第二条"])
        )
        XCTAssertTrue(message.contains("有 2 处不一致已跳过：第一条"), message)
        XCTAssertFalse(message.contains("第二条"), "只展示第一条：\(message)")
    }

    /// 恢复的语义副作用必须解释（否则用户以为程序丢数据）。
    func testRestoreExplainsSideEffects() {
        let message = RestoreOutcomeCopy.message(
            restoreInput(staleTracesCleared: 3, personalizationRestored: 7)
        )
        XCTAssertTrue(message.contains("已作废 3 条旧问答留痕"), message)
        XCTAssertTrue(message.contains("另恢复了 7 项个人化数据"), message)
        XCTAssertTrue(message.contains("标签/学到的词/小票明细"), message)
    }

    /// 全分支组合：顺序稳定（先计数、再来不一致、最后副作用）。
    func testRestoreFullMessageOrder() {
        let message = RestoreOutcomeCopy.message(
            restoreInput(
                isPartial: true,
                insertedTotal: 3, skippedTotal: 2,
                transactionsInserted: 3, transactionsExisting: 2, backupTransactionCount: 6,
                inconsistencies: ["分类悬空"], staleTracesCleared: 1, personalizationRestored: 2
            )
        )
        XCTAssertEqual(
            message,
            "恢复了一部分：新增 3 条，已存在跳过 2 条"
                + "；备份中共 6 笔交易"
                + "。有 1 处不一致已跳过：分类悬空"
                + "；恢复语义是回到备份那一刻，已作废 1 条旧问答留痕"
                + "；另恢复了 2 项个人化数据（标签/学到的词/小票明细）"
        )
    }

    // MARK: - 账单导入

    private func outcome(
        platform: String = "支付宝", imported: Int = 12, duplicatesSkipped: Int = 0,
        categoriesCreated: Int = 0, accountsCreated: Int = 0,
        failedCount: Int = 0, skippedLineReasons: [String] = []
    ) -> ImportOutcome {
        ImportOutcome(
            platform: platform, imported: imported, duplicatesSkipped: duplicatesSkipped,
            categoriesCreated: categoriesCreated, accountsCreated: accountsCreated,
            failedCount: failedCount, skippedLineReasons: skippedLineReasons
        )
    }

    func testImportBaseMessage() {
        XCTAssertEqual(ImportOutcomeCopy.message(outcome()), "已从支付宝导入 12 笔")
    }

    /// 静默副作用必须报：跳过重复 / 新建分类 / **新建账户**（此前账户没报）。
    func testImportReportsSilentSideEffects() {
        let message = ImportOutcomeCopy.message(
            outcome(duplicatesSkipped: 3, categoriesCreated: 2, accountsCreated: 1, failedCount: 4)
        )
        XCTAssertTrue(message.contains("跳过重复 3 笔"), message)
        XCTAssertTrue(message.contains("新建了 2 个分类"), message)
        XCTAssertTrue(message.contains("新建了 1 个账户"),
                      "文件里的账户列会在本机建账户，用户有权知道（ImportResult 文档）：\(message)")
        XCTAssertTrue(message.contains("失败 4 笔"), message)
    }

    /// 解析阶段跳过的行必须连原因报（静默丢行 = 少了几笔钱用户还不知道），
    /// 原因最多取样两条（再多就淹没了）。
    func testImportReportsSkippedLinesWithSample() {
        let message = ImportOutcomeCopy.message(
            outcome(skippedLineReasons: ["交易关闭", "不计收支", "字段异常", "第四条"])
        )
        XCTAssertTrue(message.contains("跳过 4 行（交易关闭；不计收支）"), message)
        XCTAssertFalse(message.contains("字段异常"), "只取样两条：\(message)")
    }

    /// 解析失败文案：没有错误明细（未识别格式）与有明细两种情况分别说清。
    func testImportParseFailureMessages() {
        XCTAssertEqual(
            ImportOutcomeCopy.parseFailureMessage(skippedLines: []),
            "未识别的账单格式"
        )
        let withErrors = ImportOutcomeCopy.parseFailureMessage(
            skippedLines: [(line: 3, reason: "金额无法解析"), (line: 9, reason: "日期缺失"), (line: 12, reason: "第三条")]
        )
        XCTAssertTrue(withErrors.contains("第 3 行 金额无法解析"), withErrors)
        XCTAssertTrue(withErrors.contains("第 9 行 日期缺失"), withErrors)
        XCTAssertTrue(withErrors.contains("共 3 行被跳过"), withErrors)
        XCTAssertFalse(withErrors.contains("第三条"), "只取样两条：\(withErrors)")
    }

    /// 全分支组合：顺序稳定（导入数 → 重复 → 分类 → 账户 → 失败 → 跳过行）。
    func testImportFullMessageOrder() {
        let message = ImportOutcomeCopy.message(
            outcome(
                imported: 10, duplicatesSkipped: 2, categoriesCreated: 1,
                accountsCreated: 2, failedCount: 1, skippedLineReasons: ["交易关闭"]
            )
        )
        XCTAssertEqual(
            message,
            "已从支付宝导入 10 笔"
                + "，跳过重复 2 笔"
                + "，新建了 1 个分类（来自文件里的分类列，可在「管理分类」里整理）"
                + "，新建了 2 个账户（来自文件里的账户列，请核对其余额）"
                + "，失败 1 笔"
                + "，跳过 1 行（交易关闭）"
        )
    }
}
