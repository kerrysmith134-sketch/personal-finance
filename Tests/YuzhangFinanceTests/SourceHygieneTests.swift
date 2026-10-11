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
                // 精确到**格式串本身**：只有格式串里同时含货币符号与占位符才算重复实现。
                // 早先按"整行是否含 ¥"判断会误报——同一行里的百分比格式化会被带上。
                let moneyFormat = line.range(of: #"String\(format:\s*"[^"]*[¥￥][^"]*%"#, options: .regularExpression) != nil
                    || line.range(of: #"String\(format:\s*"[^"]*%[^"]*[¥￥]"#, options: .regularExpression) != nil
                // 另一种形态：插值里直接做「分 → 元」的除法（没有千分位，也不会带 ¥ 的格式规则）
                // 「同一行既有货币符号又有 /100」= 手写分→元换算（几乎不可能误报）
                let handRolledYuan = (line.contains("¥") || line.contains("￥"))
                    && (line.contains("/ 100") || line.contains("/100"))
                if moneyFormat || handRolledYuan {
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "金额展示格式又出现第二处实现，请改用 YZMoney / MoneyText：\n" + offenders.joined(separator: "\n"))
    }

    /// **联网面必须被钉住**：产品承诺「数据只存本机 · 不上传」，这句话必须能被代码证明。
    ///
    /// 做法：源码里出现任何新的出网调用点（URLSession / dataTask / NWConnection…），
    /// 而不在白名单里 → 测试失败。防止"顺手加个统计 SDK / 崩溃上报"把承诺悄悄破掉。
    func testNetworkSurfaceIsPinnedToTheDeclaredCalls() throws {
        // 白名单：文件 + 该文件允许的出网理由
        let allowlist: [String: String] = [
            "Sources/YuzhangAI/OpenAICompatibleProvider.swift":
                "云端 AI（用户显式开启并自填 Key 才会调用；默认关闭）",
            "Sources/YuzhangProduct/ReceiptTextSource.swift":
                "云端小票识别·百度 OCR（默认关闭；开启后只上传那一张小票图片，"
                + "不发账目/账户/身份信息；隐私说明第三节已列明）",
            "App/YuzhangApp/YuzhangApp.swift":
                "汇率查询（仅在记录外币金额时懒加载一次，只发货币对，不发任何账目数据）",
        ]
        let markers = ["URLSession", "dataTask(", "NWConnection(", "CFStreamCreatePair"]
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            guard allowlist[relative] == nil else { continue }
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || trimmed.hasPrefix("///") { continue }
                if markers.contains(where: { line.contains($0) }) {
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "出现了未申报的出网调用点。产品承诺「数据只存本机·不上传」，"
                      + "新增联网行为必须同时更新隐私说明并加入白名单：\n" + offenders.joined(separator: "\n"))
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

    /// 金额嵌进文案时不能再手写 ¥：**自带货币符号的 helper** 调用点再写 ¥ 就会出现「¥¥」。
    ///
    /// 缺陷来源：屏幕上真的出现过「本月已支出 ¥¥169.10」（28 处 `"¥\(minor(...))"`）；
    /// 改完之后「本周回顾」里还有一份——它的 helper 叫 `fmt`（别名藏住了它），
    /// 所以这里**不写死名字**：先扫出所有"体内调 MoneyText/YZMoney 且返回 String"的 helper，
    /// 再禁止 `¥` 紧接这些 helper 的调用。新增别名会自动进入检查范围。
    func testNoDoubleCurrencySymbolInInterpolations() throws {
        let files = swiftFiles(under: "Sources") + swiftFiles(under: "App")
        let sources = try files.map { file -> (relative: String, lines: [String]) in
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            return (relative, try String(contentsOf: file, encoding: String.Encoding.utf8)
                .components(separatedBy: .newlines))
        }

        // 1) 找出"自带货币符号"的 helper 名（定义体里调 MoneyText/YZMoney 的格式化）
        var symbolBearing: Set<String> = ["money", "MoneyText.format", "YZMoney.format"]
        for source in sources {
            for (index, line) in source.lines.enumerated() {
                guard let name = Self.functionName(in: line) else { continue }
                let window = source.lines[index...min(index + 5, source.lines.count - 1)].joined(separator: " ")
                if window.contains("MoneyText.format(minor:") || window.contains("YZMoney.format(minor:") {
                    symbolBearing.insert(name)
                }
            }
        }

        // 2) 禁止 `¥` 紧接这些 helper（`¥\(money(` / `¥\(fmt(` 之类）
        var offenders: [String] = []
        for source in sources {
            for (index, line) in source.lines.enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                for name in symbolBearing where line.contains("¥\\(" + name + "(") {
                    offenders.append("\(source.relative):\(index + 1)  [\(name)] \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "又给自带货币符号的金额加了一次 ¥（会出现 ¥¥）：\n" + offenders.joined(separator: "\n")
                      + "\n（若这是新加的 helper 别名，请直接改用 money() / MoneyText，不要新增别名）")
    }

    /// 从形如 `static func fmt(_ v: Int64) -> String {` 的行里取出函数名。
    private static func functionName(in line: String) -> String? {
        guard let range = line.range(of: #"func\s+([A-Za-z_][A-Za-z0-9_]*)\s*\("#, options: .regularExpression) else { return nil }
        let matched = String(line[range])
        return matched
            .replacingOccurrences(of: "func", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ("))
    }

    /// 带符号的金额 helper 只能有一份（`money(_:)`，在 Intelligence/AnswerMoney.swift）。
    func testMoneyHelperIsDefinedOnce() throws {
        var definitions: [String] = []
        for file in swiftFiles(under: "Sources/YuzhangFinance") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                // 只认返回 String 的（排除 BillImportAdapters 里 String→Int64? 的解析器）。
                let declares = trimmed.hasPrefix("func money(")
                    || trimmed.hasPrefix("static func money(")
                    || trimmed.hasPrefix("private func money(")
                if declares, trimmed.contains("-> String") {
                    definitions.append("\(relative):\(index + 1)")
                }
            }
        }
        XCTAssertEqual(definitions.count, 1,
                       "带 ¥ 的金额 helper 应该只有一份（AnswerMoney.swift）：\(definitions)")
    }

    /// 币种代码不能自己拼进金额串：会写出「CNY 88.00」而界面别处写「¥88」。
    /// 币种呈现只有 `MoneyText.format(minor:currencyCode:)` 一处（含 Domain 的 debug description）。
    func testCurrencyCodeIsNotInterpolatedIntoMoneyStrings() throws {
        let allowed: Set<String> = [
            "Sources/YuzhangShared/YuzhangShared.swift",   // MoneyText 唯一定义
            "Sources/YuzhangDomain/Money.swift",          // CustomStringConvertible（调试用）
        ]
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            if allowed.contains(relative) { continue }
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                if line.contains("\\(currency.rawValue)") || line.contains("\\(currency)") {
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "币种代码被自己拼进了金额串，请改用 MoneyText.format(minor:currencyCode:)：\n" + offenders.joined(separator: "\n"))
    }

    /// 「近似金额」只能给预测/推算用，**不能给账本事实用**。
    ///
    /// 缺陷来源：「财务状态」卡上同时出现「净值 -¥169.10」（精确）和「负债 约 ¥200」
    /// （近似到百位，实际 ¥169.10）——同一件事两种精度，用户没法把两个数对上。
    /// 另一处是画像里的商户金额：真实汇总却四舍五入到百位，旁边的"2 笔"反而是精确的。
    /// 这里按**语义**（表达式里出现账本事实类型的字段名）判定，不锁行号，改动代码不会误报。
    func testApproximateFormattingIsNotUsedForLedgerFacts() throws {
        // 这些字段名代表"已经发生的事实"（余额/净值/负债/交易与商户金额）。
        let ledgerFactSymbols = [
            "totalLiabilitiesMinor", "totalAssetsMinor", "netWorthMinor",
            "balanceMinor", "initialBalanceMinor", "merchant.amountMinor",
        ]
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                guard line.contains("approximate: true") else { continue }
                for symbol in ledgerFactSymbols where line.contains(symbol) {
                    offenders.append("\(relative):\(index + 1)  [\(symbol)] \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "账本事实被渲染成了近似值（旁边往往还有精确值，两个数对不上）：\n" + offenders.joined(separator: "\n"))
    }

    /// 「交易的符号 + 金额」只能由 `TransactionListBuilder.amountText` 决定。
    ///
    /// 缺陷来源：账本页自己拼 `sign(tx.type) + YZMoney.format(...)`，
    /// 于是同一笔账在「明细」里是「¥45」、点进「全部交易」又变成「−¥45」。
    /// 判定方式：一行里同时出现符号函数与金额格式化 = 又一份实现（不看行号）。
    func testTransactionAmountTextHasSingleImplementation() throws {
        let allowed = ["Sources/YuzhangProduct/TransactionListBuilder.swift"]
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            if allowed.contains(relative) { continue }
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                let hasSignHelper = line.contains("sign(")
                let hasMoneyText = line.contains("Money.format(") || line.contains("MoneyText.format(")
                if hasSignHelper && hasMoneyText {
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "又自己拼了「符号 + 金额」，请改用 TransactionListBuilder.amountText：\n" + offenders.joined(separator: "\n"))
    }

    /// 兜底分类名「其他」只能有一处定义（`CategoryFallback.name`）。
    ///
    /// 缺陷来源：报表里把"没有分类"的支出记作「其他」（三处硬编码），
    /// 而交易行回落到类型名「支出」——同一笔账两处对不上。
    /// 这个常量是产品概念（写入时兜底 + 删分类后归入 + 不可删除），不能各处各写一份。
    func testCategoryFallbackNameIsDefinedOnce() throws {
        let allowed = ["Sources/YuzhangFinance/NL/Knowledge.swift"]   // CategoryFallback 唯一定义
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            if allowed.contains(relative) { continue }
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                // 只看"兜底"语境的写法：?? "其他" / == "其他" / = "其他" 等赋值/比较左侧不是分类表数据。
                if line.contains("?? \"其他\"") {
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "又硬编码了兜底分类名，请用 CategoryFallback.name：\n" + offenders.joined(separator: "\n"))
    }

    /// 文字不许用**固定字号**：`Text(...).font(.system(size: 11))` 不随系统"文字大小"缩放，
    /// 于是辅助功能大字号下只剩这些标注不变小（既不一致也不可达）。
    /// 图表刻度这类极次要标注用 `YZTypography.micro`（= .caption2，会缩放）。
    /// 图标（Image）用固定字号是另一回事，不在此列。
    func testTextDoesNotUseFixedFontSizes() throws {
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            for (index, line) in try String(contentsOf: file, encoding: .utf8)
                .components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                guard line.contains("Text(") else { continue }
                if line.range(of: #"Text\([^\n]*\.font\(\.system\(size:"#, options: .regularExpression) != nil {
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "文字用了固定字号（不随系统文字大小缩放），请改用 YZTypography 的语义字号：\n"
                      + offenders.joined(separator: "\n"))
    }

    /// **用户发起的写入不许用 `try?` 吞失败**（本项目红线："我明明改了啊"就是这么来的）。
    /// 读方法（fetch*）用 `try?` 回落空值是另一回事；这里只盯写方法。
    /// 允许清单列的是"内部记账"类写入：失败只影响分析质量，不影响用户看到的事实，
    /// 每条都写清理由（想加新的一条，就得先回答"失败了用户会怎样"）。
    func testUserInitiatedWritesDoNotSwallowErrors() throws {
        let writePrefixes = ["record", "set", "save", "delete", "update", "rename", "create",
                             "revoke", "wipe", "restore", "import", "confirm", "seed"]
        // 内部记账（失败不改变用户看到的事实；用户无从察觉也不影响正确性）
        let allowedSymbols: Set<String> = [
            "abandonStaleAIRuns",        // 启动时清理被杀进程留下的 running 孤儿
            "recordPriorityDecision",    // 注意力仲裁的内部日志
            "recordIntervention",        // 干预队的内部日志
            "savePersonalModelSnapshot", // 画像快照（派生数据，下次刷新会重算）
            "saveMemoryItem",            // 学习记忆（失败即"这次没学到"，不影响已记的账）
            "logLearningVerdict",        // 学习判决留档
            "createDirectory",           // 文件系统准备
            "restoreBackup",             // 备份恢复：调用方有自己的错误分支（见 restoreBackupFile）
        ]
        var offenders: [String] = []
        for file in swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            for (index, line) in try String(contentsOf: file, encoding: .utf8)
                .components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                guard trimmed.contains("try?") else { continue }
                for prefix in writePrefixes where trimmed.contains("store.\(prefix)") || trimmed.contains("api.\(prefix)") {
                    let symbol = trimmed.split(separator: "(").first.map(String.init) ?? trimmed
                    let name = symbol.split(separator: ".").last.map(String.init) ?? symbol
                    if allowedSymbols.contains(name) { continue }
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "用户发起的写入被 try? 吞掉了（失败时要如实告知，不许静默）：\n"
                      + offenders.joined(separator: "\n"))
    }
}
