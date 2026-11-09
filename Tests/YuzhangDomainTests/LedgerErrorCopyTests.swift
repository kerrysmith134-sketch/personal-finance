import XCTest
@testable import YuzhangDomain

/// 轮 4：`LedgerError` 的**人话**（保存/删除/更正失败时用户看到的那句话）。
///
/// 根因：它此前没有 LocalizedError，App 的 `"…失败：\(error)"` /
/// `error.localizedDescription` 会漏出 Foundation 桥接串（带模块名/类型名）。
/// 本文件把 15 个 case 逐条钉住：中文、不漏枚举名、且指向下一步。
final class LedgerErrorCopyTests: XCTestCase {
    private func allCases() -> [LedgerError] {
        [
            .accountNotFound(AccountID()),
            .unknownTransaction(UUID()),
            .correctionNotAllowed(status: "reversed"),
            .categoryNameTaken("咖啡"),
            .accountArchived(AccountID()),
            .invalidAmount,
            .currencyMismatchWithAccount(expected: .cny, actual: .jpy),
            .transferRequiresDestination,
            .transferSourceEqualsDestination,
            .idempotencyConflict(existingTransactionID: TransactionID()),
            .adjustmentNeedsDirectionWithoutDestination,
            .splitTotalMismatch(expected: 10_000, actual: 9_900),
            .invariantViolation("事件指向不存在的交易"),
            .amountOverflow,
            .concurrentModification(expectedVersion: 3, actualVersion: 4),
            .fxRateRequired(currency: .jpy),
        ]
    }

    /// 每条都必须会说人话：非空、含中文、不漏英文枚举名/模块名。
    func testEveryCaseHasChineseCopy() {
        let forbidden = ["LedgerError", "YuzhangDomain", "accountNotFound", "unknownTransaction",
                         "correctionNotAllowed", "categoryNameTaken", "accountArchived",
                         "invalidAmount", "currencyMismatch", "transferRequires",
                         "idempotencyConflict", "adjustmentNeeds", "splitTotalMismatch",
                         "invariantViolation", "amountOverflow", "concurrentModification",
                         "fxRateRequired", "couldn't be completed", "未能完成操作"]
        for error in allCases() {
            let text = error.localizedDescription
            XCTAssertFalse(text.isEmpty, "\(error) 没有文案")
            XCTAssertTrue(text.contains(where: { $0.isCJK }), "应是中文：\(text)")
            for token in forbidden {
                XCTAssertFalse(text.contains(token), "「\(text)」漏了机器标识 \(token)")
            }
        }
    }

    /// 状态机终态名要翻成人话（`reversed`/`deleted` 不能直接给用户看）。
    func testTerminalStatusNamesAreTranslated() {
        let reversed = LedgerError.correctionNotAllowed(status: "reversed").localizedDescription
        XCTAssertTrue(reversed.contains("已冲销"), reversed)
        let deleted = LedgerError.correctionNotAllowed(status: "deleted").localizedDescription
        XCTAssertTrue(deleted.contains("已删除"), deleted)
        // 未知状态：至少不崩、不留英文占位（原样回显 rawValue 可接受，但必须是兜底分支）
        let active = LedgerError.correctionNotAllowed(status: "active").localizedDescription
        XCTAssertTrue(active.contains("有效"), active)
    }

    /// 能指导下一步的话术：拆分差额要说清差多少分（用户才知道是少记还是多记）。
    func testSplitMismatchTellsTheDifference() {
        let text = LedgerError.splitTotalMismatch(expected: 10_000, actual: 9_900)
            .localizedDescription
        XCTAssertTrue(text.contains("100"), text)
    }

    /// 币种不一致：必须说清**是哪一边不对**并给出下一步（换账户 / 按账户币种记）。
    /// 这里不钉"有没有出现币种代码"——错误文案里点名币种是信息量（与金额串的卫生规则
    /// 无关：那条红线管的是「CNY 88」和「¥88」打架，这里没有金额）。
    func testCurrencyMismatchCopyIsActionable() {
        let text = LedgerError.currencyMismatchWithAccount(expected: .cny, actual: .jpy)
            .localizedDescription
        XCTAssertTrue(text.contains("币种"), text)
        XCTAssertTrue(text.contains("不一致") || text.contains("换"), "要指出问题在哪：\(text)")
    }

    /// 新 case（外币缺快照）：说清"为什么不能编辑 + 怎么办"。
    func testFXRateRequiredIsActionable() {
        let text = LedgerError.fxRateRequired(currency: .jpy).localizedDescription
        XCTAssertTrue(text.contains("冲销"), "要给出下一步：\(text)")
        XCTAssertTrue(text.contains("汇率"), text)
        XCTAssertFalse(text.contains("JPY"), "币种代码不拼进文案：\(text)")
    }
}

private extension Character {
    var isCJK: Bool { isASCII == false && isLetter }
}
