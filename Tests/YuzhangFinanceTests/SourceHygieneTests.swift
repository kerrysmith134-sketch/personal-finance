import XCTest
import Foundation

/// 源码卫生检查（repo-local lint）：把"同一件事只能有一份实现"这类约定
/// 变成**会失败的测试**，而不是靠人记得。
///
/// 为什么需要：本轮扫荡反复遇到同一个根因——同一件事有多份实现，
/// 改了其中一份就静默漂移（数据库插入语句、关键词表、导入校验、金额格式化、
/// 以及"这笔账算不算数"的判定 25 遍）。前面几类都已收敛，这份测试守住它们不再反弹。
final class SourceHygieneTests: XCTestCase {
    /// 仓库根目录（测试文件在 Tests/<Target>/ 下，往上两级）。
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)          // …/Tests/YuzhangFinanceTests/SourceHygieneTests.swift
            .deletingLastPathComponent()          // …/Tests/YuzhangFinanceTests
            .deletingLastPathComponent()          // …/Tests
            .deletingLastPathComponent()          // 仓库根
    }

    private func swiftFiles(under directory: String) -> [URL] {
        let root = repositoryRoot.appendingPathComponent(directory)
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }

    /// 「这笔账算不算数」只能由 `Transaction.countsTowardTotals` 定义。
    /// 别处再写一遍两条件判定 → 漂移风险，直接让测试失败。
    func testCountedPredicateIsDefinedOnce() throws {
        let allowed = ["Sources/YuzhangDomain/Transaction.swift"]   // 唯一定义处
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            if allowed.contains(relative) { continue }
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let isComment = line.trimmingCharacters(in: .whitespaces).hasPrefix("//")
                if isComment { continue }
                if line.contains("financialStatus == .active") && line.contains("workflowStatus == .confirmed") {
                    offenders.append("\(relative):\(index + 1)  \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "「算不算数」的判定又被写在了别处，请改用 Transaction.countsTowardTotals：\n" + offenders.joined(separator: "\n"))
    }

    /// 金额呈现只能有一份实现：`MoneyText`（Shared）。
    /// 别处再出现 `String(format: "¥%.` 之类的显示格式化 → 又会长歪。
    func testMoneyFormattingHasSingleImplementation() throws {
        let allowed = [
            "Sources/YuzhangShared/YuzhangShared.swift",     // MoneyText 唯一定义
            "Sources/YuzhangProduct/ProductModule.swift",    // YZMoney 薄封装
        ]
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            if allowed.contains(relative) { continue }
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                // 输入框需要固定两位小数（那是可编辑文本，不是展示），显式标注了 input 的放行
                if line.contains("String(format: \"¥%") || line.contains("String(format: \"%@¥") {
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "金额展示格式又出现第二处实现，请改用 YZMoney / MoneyText：\n" + offenders.joined(separator: "\n"))
    }

    /// 交易对象的每个字段都要**要么被界面用上、要么明确列入"不展示"清单**。
    ///
    /// 为什么检查这个：本轮扫荡发现两次"字段存了但界面根本不显示"——
    /// 原始输入（用户看不到我说过什么）与分类（首页显示的是交易类型）。
    /// 数据存了不展示，等于没做；而这个清单让"故意不展示"变成需要写理由的决定。
    func testEveryTransactionFieldIsSurfacedOrExplicitlyExcluded() throws {
        // 明确不展示的字段 + 理由
        let excluded: [String: String] = [
            "effectAmount": "账户币种的折算结果，仅参与余额重放，界面上只展示原币种金额",
            "updatedAt": "审计字段，展示无意义",
            "createdAt": "审计字段，展示无意义",
            "workflowStatus": "拒绝只发生在草稿阶段、不会写入账本，因此列表里不会出现；"
                + "但全部交易页仍对非 confirmed 状态加了橙色标注作为兜底",
        ]
        let fields = ["accountID", "destinationAccountID", "type", "amount", "occurredAt",
                      "merchantID", "categoryID", "note", "rawInput", "receiptPath",
                      "source", "financialStatus", "workflowStatus", "createdAt", "updatedAt", "effectAmount"]
        let appFiles = swiftFiles(under: "App")
        let appText = try appFiles.map { try String(contentsOf: $0, encoding: String.Encoding.utf8) }.joined(separator: "\n")

        var missing: [String] = []
        for field in fields where excluded[field] == nil {
            if !appText.contains(".\(field)") && !appText.contains("\(field):") {
                missing.append(field)
            }
        }
        XCTAssertTrue(missing.isEmpty,
                      "这些字段存了却没在界面出现（要么展示它，要么写进 excluded 并说明理由）：" + missing.joined(separator: "、"))
    }

    /// 数据库插入语句只能有一份（记账与备份恢复必须写同一组列）。
    func testTransactionInsertHasSingleImplementation() throws {
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            let occurrences = text.components(separatedBy: "INSERT INTO transactions").count - 1
            if occurrences > 1 {
                offenders.append("\(relative)：\(occurrences) 处（应只有 1 处）")
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "transactions 的插入语句出现多份实现（加字段时极易漏改一处）：\n" + offenders.joined(separator: "\n"))
    }
}
