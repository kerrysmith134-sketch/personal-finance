import XCTest
import Foundation
import YuzhangProduct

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

    /// 审计特别要求：**所有写操作都必须有明确结果**——不能通过 `try?` 把数据读取失败、
    /// 写入失败或回滚失败变成看似正常的状态。
    ///
    /// 形态：`try? await store.recordX(...)`、`(try? await store.fetchGoals()) ?? []`。
    /// 后者更隐蔽：读失败被当成"没有目标/没有预算"显示给用户，看起来一切正常。
    /// 规则：`try?` 不得直接包住**账本/智能层端口**的读写调用（按方法名前缀识别）。
    /// 确实可以吞的（纯优化、丢了不影响正确性）必须进 allowlist 并写明理由。
    func testTryDoesNotSwallowLedgerPortResults() throws {
        // 方法名前缀：写（record/update/…）与读（fetch/load/check/…）。
        let prefixes = ["record", "update", "insert", "delete", "save", "transition", "attach", "sweep",
                        "drain", "abandon", "upsert", "set", "mark", "memorize", "persist", "fetch", "load",
                        "check", "apply", "confirm", "commit", "write",
                        // 动作编排器（授权/执行/撤销/不做）——吞掉等于"用户点了没反应还显示成功"。
                        "dismiss", "authorize", "execute", "undo", "resolve", "expire"]
        // 纯本地、非账本的调用（系统框架/文件/偏好）——它们另有错误语义，不在此规则内。
        let benignReceivers = ["UserDefaults", "FileManager", "AVAudioSession", "Data", "String", "JSONDecoder",
                               "JSONEncoder", "ISO8601", "Task", "Process", "FileHandle", "URL", "NSRegularExpression"]
        let pattern = try NSRegularExpression(pattern: #"try\?\s*(await\s+)?([A-Za-z_][\w]*)?(\.[a-zA-Z_]\w*)?\.([a-zA-Z_]\w*)\("#)
        // 允许清单：文件名 → 行内片段 → 理由。新增条目必须写理由。
        let allowed: [String: [String: String]] = [
            // 写成功后的读回：读不回就返回已知对象（写已成功，结果明确）。
            "RecordPipeline.swift": [
                "if let refreshed = try? await ledger.fetchTransaction(transaction.id)": "写已成功后的读回，读不回返回已知对象",
            ],
            "FinancialAPI.swift": [
                "let refreshed = (try? await pipeline.ledger.fetchTransaction(transaction.id)) ?? transaction": "写已成功后的读回，读不回返回已知对象",
            ],
        ]
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || !line.contains("try?") { continue }
                let range = NSRange(line.startIndex..., in: line)
                guard let match = pattern.firstMatch(in: line, range: range) else { continue }
                func group(_ i: Int) -> String {
                    Range(match.range(at: i), in: line).map { String(line[$0]) } ?? ""
                }
                let receiver = group(2), member = group(3), method = group(4)
                let receiverName = receiver.isEmpty ? String(member.dropFirst()) : receiver
                if benignReceivers.contains(receiverName) { continue }
                guard prefixes.contains(where: { method.hasPrefix($0) }) else { continue }
                let fileAllow = allowed[URL(fileURLWithPath: relative).lastPathComponent] ?? [:]
                let isAllowed = fileAllow.keys.contains { $0.isEmpty ? false : line.contains($0) }
                if isAllowed { continue }
                offenders.append("\(relative):\(index + 1)  \(trimmed)")
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "`try?` 吞掉了账本/智能层端口的读写结果（审计：失败必须有明确结果）。请改为 do/catch 并处理/上报；确属可吞的进 allowlist 并写理由：\n"
                      + offenders.joined(separator: "\n"))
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

    /// **出网白名单与隐私政策正文必须一致**。
    ///
    /// 为什么需要：`testNetworkSurfaceIsPinnedToTheDeclaredCalls` 守住了"代码里不许偷偷多一个出网口"，
    /// 但**文档那一侧没人守**——百度 OCR 加进来以后，`docs/19` 与 `docs/22` 长期还写着"只有两处"，
    /// 而审核恰恰是照材料问的。
    ///
    /// **这条测试的关键设计**：判据取自
    /// `testNetworkSurfaceIsPinnedToTheDeclaredCalls` 的**真实白名单**（那份"源码里出现出网 marker 的文件"），
    /// 而不是我在这里手抄一份文件名清单——手抄的清单在新增出网口时**不会自动更新**，
    /// 于是"加了一个新 Provider 但没告诉任何人"就溜过去了（本轮 PCC 就是这么差点溜过去的：
    /// 它只跟 Apple 通信、不出现 URLSession，所以旧的关键词式检查完全没反应）。
    private var declaredNetworkSourceFiles: [String] {
        // 出网 marker：任何真正发起网络请求的源码都会命中其中之一
        let markers = ["URLSession", "dataTask(", "NWConnection(", "CFStreamCreatePair"]
        var found: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            guard let text = try? String(contentsOf: file, encoding: String.Encoding.utf8) else { continue }
            let hit = text.components(separatedBy: .newlines).contains { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("///") else { return false }
                return markers.contains { line.contains($0) }
            }
            if hit { found.append(relative) }
        }
        return found.sorted()
    }

    func testPrivacyPolicyCoversEveryDeclaredNetworkCall() throws {
        let policy = LegalText.privacyPolicy
        XCTAssertTrue(policy.contains("什么时候会联网"),
                      "隐私政策必须有一节专门讲联网行为（审核最常问的一条）")

        // 每个**真的会发网络请求**的源码文件，都必须在政策里被讲到。
        // 这里用"文件 → 该文件对应的政策关键词"的映射；新增出网文件若没在映射里 → 测试红。
        let coveredByKeyword: [String: String] = [
            // 用户自带 Key 的 OpenAI 兼容通道
            "Sources/YuzhangAI/OpenAICompatibleProvider.swift": "API Key",
            // Apple 免费云端模型（PCC）：不走 URLSession、只跟系统通信，所以必须显式列出
            "Sources/YuzhangAI/PCCModelsProvider.swift": "Private Cloud Compute",
            // 百度云小票识别
            "Sources/YuzhangProduct/ReceiptTextSource.swift": "aip.baidubce.com",
            // 云端 AI 联通测试：与云端 AI 走同一个用户自填地址，故复用同一句披露
            "Sources/YuzhangAI/ConnectionTester.swift": "API Key",
            // 汇率查询
            "App/YuzhangApp/YuzhangApp.swift": "frankfurter.app",
            // 路线 A 转发层（端侧/转发/自带 Key 三层中的"转发"）
            "Sources/YuzhangProduct/CloudAIServiceTier.swift": "relay.yuzhang.app",
        ]
        for file in declaredNetworkSourceFiles {
            guard let keyword = coveredByKeyword[file] else {
                return XCTFail("新增了出网文件 \(file)，但本测试的映射里没有它——"
                               + "请更新隐私政策正文并在这里登记它对应的关键词")
            }
            XCTAssertTrue(policy.contains(keyword),
                          "隐私政策正文缺少「\(keyword)」（对应 \(file)）——出网行为变了但政策没跟上")
        }

        // **系统中介的第三方服务**也要覆盖：PCC 只跟系统通信、不出现 URLSession，
        // 因此上面那轮 marker 扫描**看不见它**——本轮就是这么差点漏掉的。
        // 数据确实离开了设备（交给 Apple 的云端），所以政策必须讲。
        let systemMediated: [(file: String, keyword: String, why: String)] = [
            ("Sources/YuzhangAI/PCCModelsProvider.swift", "Private Cloud Compute",
             "Apple 免费云端模型：数据确实出设备，只是走系统通道而非 URLSession"),
        ]
        for entry in systemMediated {
            let exists = FileManager.default.fileExists(
                atPath: repositoryRoot.appendingPathComponent(entry.file).path
            )
            guard exists else { continue }
            XCTAssertTrue(policy.contains(entry.keyword),
                          "隐私政策正文缺少「\(entry.keyword)」（\(entry.file)）：\(entry.why)")
        }
    }

    /// **Safe-to-Spend 的输入只能装配一次**。
    ///
    /// 为什么单列一条：这是全 App 最不能出错的数字，而它曾经**真的有两份**——
    /// `FinancialAPI.homeState` 自己写了一份"现金 + 本月净流 − 日均推算"，
    /// 静默漏掉可靠预期收入 / 周期义务 / 目标月供 / 安全底线四项输入。
    /// 现在：`SafeToSpendInput` 的构造只允许在 `SafeToSpendInputBuilder.build` 里；
    /// 其余各处（首页卡片、Siri、Ask 工具）都必须先问 builder 拿 input，再各自 `compute`。
    /// 直接 `compute` 是允许的（公式只有一份，调用点可以有多处）；**手搓 input 才是漂移源**。
    func testSafeToSpendInputAssembledOnlyInBuilder() throws {
        let allowed = [
            "Sources/YuzhangFinance/Intelligence/FinancialEngines.swift",   // builder 唯一定义处
        ]
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            if allowed.contains(relative) { continue }
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                if trimmed.contains("SafeToSpendInput(") {
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "Safe-to-Spend 的输入被手搓了第二份，请改用 SafeToSpendInputBuilder.build：\n"
                      + offenders.joined(separator: "\n"))
    }

    /// **字号不许低于 Apple 的 11pt 可读底线，也不许硬编码 9pt 这种"看起来精致、其实读不出"的值。**
    ///
    /// 项目已有语义字号 token（`YZTypography`），但仍出现过 `.font(.system(size: 9))`：
    /// 9pt 低于 11pt 底线，且完全不随「文字大小」缩放——大字号用户会看到一枚读不出的徽标。
    /// 这里钉住"硬编码字号不得 < 11"，语义字号（`.caption2` 等）不受限制。
    func testNoHardcodedFontBelowAppleMinimum() throws {
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                guard let range = line.range(of: #"\.system\(size:\s*([0-9]+(?:\.[0-9]+)?)"#, options: .regularExpression) else { continue }
                let digits = line[range].components(separatedBy: CharacterSet(charactersIn: "0123456789."))
                    .filter { !$0.isEmpty }
                guard let value = digits.first.flatMap(Double.init) else { continue }
                if value < 11 {
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "硬编码字号小于 Apple 的 11pt 底线，请改用语义字号（YZTypography）：\n"
                      + offenders.joined(separator: "\n"))
    }

    /// **确认交互只能有一套**：App 用的是 `pendingDrafts` 队列（逐笔编辑 + 批量确认 + 左滑丢弃）。
    ///
    /// 规格 §4 曾经描述过一张独立的"确认卡片"（右滑确认/左滑删除），后来 App 的草稿队列
    /// 完整覆盖并且做得更多。那张卡片于是成了**174 行从未被实例化的死代码**——
    /// 与真实交互长期并存，谁改规格都容易改错那一份。已删除，并在此钉住不许回来。
    func testConfirmationCardIsNotResurrected() throws {
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                if trimmed.contains("ConfirmationCardView") || trimmed.contains("AmountKeyboard") {
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "确认交互又出现了第二套实现；记账确认走 AppModel.pendingDrafts 队列：\n"
                      + offenders.joined(separator: "\n"))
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
            "Sources/YuzhangAI/ConnectionTester.swift":
                "云端 AI 的**联通测试**（用户主动点「测试连接」才发生；"
                + "只发一句固定探针文本「回复两个字：可用」，**不带任何账目/账户/个人数据**；"
                + "目的是把失败原因分辨清楚——401=Key 错、404=地址错，而不是笼统报“失败”）",
            "App/YuzhangApp/YuzhangApp.swift":
                "汇率查询（仅在记录外币金额时懒加载一次，只发货币对，不发任何账目数据）",
            "Sources/YuzhangProduct/CloudAIServiceTier.swift":
                "路线 A 转发层（默认关闭；必须先过点名供应商的同意门 canUseRelay；"
                + "转发服务上线前不会有任何数据出网）",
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

    /// 语音识别必须**强制端侧**（`requiresOnDeviceRecognition = true`）。
    ///
    /// 为什么用源码检查而不是单测：SpeechInput 是 iOS 专属（`#if os(iOS)`），
    /// macOS 测试进程根本编译不到它，单测无法触达；而隐私承诺（LegalText §四
    /// "语音在设备端转成文字"）一旦被无意删掉这个开关，iOS 会悄悄把音频送上
    /// Apple 服务器——这是承诺与行为分叉的高危点，必须有一道会被踩响的闸。
    func testSpeechRecognitionIsPinnedToOnDevice() throws {
        let url = repositoryRoot.appendingPathComponent("Sources/YuzhangProduct/SpeechInput.swift")
        let text = try String(contentsOf: url, encoding: String.Encoding.utf8)
        XCTAssertTrue(text.contains("requiresOnDeviceRecognition = true"),
                      "语音识别丢了「强制端侧」开关：音频可能被送到 Apple 服务器，违背隐私承诺")
        XCTAssertTrue(text.contains("supportsOnDeviceRecognition"),
                      "必须检查端侧能力并在不支持时**明确降级**（这台设备暂不支持离线语音识别），"
                        + "而不是让识别任务直接失败——静默失败是这个项目明令禁止的")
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
            // 只数**正主**（12 步契约里的 `INSERT INTO transactions (`）。
            // 重建迁移的 `INSERT INTO transactions_new` 是版本化副本（每列逐字保留、由迁移测试
            // 覆盖），不是第二份实现——按子串数会把 011/019 误伤成违例。
            let occurrences = text.components(separatedBy: "INSERT INTO transactions (").count - 1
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
                // 审计链/诊断字符串不是给用户看的金额：`LedgerStore` 的 `"ok fx=… USD→CNY …"`
                // 落在 `audit_events.result`，只用于回溯，永远不会渲染成「金额」。
                // 红线管的是**界面金额串**（会和别处的 ¥88 打架），不拦诊断痕迹。
                let isAuditOrDiagnostic = trimmed.contains("ok fx=")
                    || relative.hasPrefix("Sources/YuzhangData/")
                if isAuditOrDiagnostic { continue }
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

    /// P1-5：派生引擎必须消费**同一份财务快照**。
    ///
    /// 审计点名的病根是"余额/现金/预测/决策各算一套"。现在它们都接受快照参数，
    /// 但**默认参数**意味着漏传不会报错——于是口径会慢慢再分叉。
    /// 这条门禁盯住 App 的调用点：必须把快照值显式传进去。
    func testDerivedEnginesConsumeFinancialSnapshot() throws {
        let appPath = repositoryRoot.appendingPathComponent("App/YuzhangApp/YuzhangApp.swift")
        let app = try String(contentsOf: appPath, encoding: .utf8)
        let lines = app.components(separatedBy: .newlines)
        let requirements: [(call: String, marker: String)] = [
            ("SafeToSpendInputBuilder.build(", "snapshot:"),
            ("DecisionEngine.evaluate(", "availableCashMinor:"),
            ("ScenarioEngine.simulate(", "availableCashMinor:"),
        ]
        var offenders: [String] = []
        for requirement in requirements {
            for (index, line) in lines.enumerated() where line.contains(requirement.call) {
                let end = min(index + 30, lines.count)
                let window = lines[index..<end].joined(separator: "\n")
                if !window.contains(requirement.marker) {
                    offenders.append("\(requirement.call) 在 App.swift:\(index + 1) 没有传 \(requirement.marker)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "派生引擎必须消费财务快照（否则各引擎会重新各算一套当前现金）：\n"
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

// MARK: - 迁移顺序门禁（这条错误犯过两次，所以用机器盯着）

extension SourceHygieneTests {
    /// **迁移步骤的版本号必须单调递增**。
    ///
    /// 为什么用静态检查而不是运行时断言：这个错误的症状很绕——
    /// 把新迁移插到旧迁移之前，运行时**不会**报错，而是把 `user_version`
    /// **`project.yml` 里小组件必须是"默认嵌入"状态**。
    ///
    /// 背景：`scripts/run-device.sh` 有 `YZ_SKIP_WIDGET=1` 开关，会在真机构建前
    /// **就地注释掉** `project.yml` 里的 widget 嵌入与构建目标。但 `project.yml`
    /// 是被 git 跟踪的——如果跑过开关后忘了恢复就一起提交，干净检出就**永久丢失
    /// 小组件**：重新生成工程后 `PlugIns/yuzhangWidget.appex` 不在包里，
    /// 而发布断言 §6.5 会当场失败（这条坑真实发生过一次：合并时带进了"已摘除"的中间态）。
    ///
    /// 这条门禁盯住默认值：提交进来的 `project.yml` 必须含未注释的 widget 目标。
    func testProjectYAMLEmbedsWidgetByDefault() throws {
        let ymlPath = repositoryRoot.appendingPathComponent("App/project.yml")
        let yml = try String(contentsOf: ymlPath, encoding: .utf8)
        // 逐行看，跳过注释行：未注释的 embed 与 scheme 构建目标都必须存在
        let activeLines = yml
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("#") && !$0.isEmpty }
        XCTAssertTrue(activeLines.contains("- target: yuzhangWidget"),
                      "project.yml 的 App target 未嵌入小组件（YZ_SKIP_WIDGET 的中间态被提交了？）"
                      + "——恢复 `- target: yuzhangWidget` / `embed: true` 两行再提交")
        XCTAssertTrue(activeLines.contains("yuzhangWidget: all"),
                      "project.yml 的 scheme 未构建小组件（YZ_SKIP_WIDGET 的中间态被提交了？）"
                      + "——恢复 `yuzhangWidget: all` 一行再提交")
    }

    /// **已发布的法律页必须与 Swift 单一来源一致**（App Store 要求填 https 政策链接）。
    ///
    /// 政策正文在 `LegalText.swift`（App 内可离线读、且与代码行为由测试守着），
    /// 网页由 `scripts/gen-legal-pages.py` 生成。**网页一旦过期就是隐患**：
    /// 审核员看到的和 App 内读到的不是一份，而隐私承诺不一致是被拒的高危项。
    ///
    /// 判据：Swift 正文里的**每一行**都必须出现在生成的网页里（转义后）。
    /// 政策改了、忘了重新生成 → 这条失败。
    func testPublishedLegalPagesMatchSource() throws {
        let source = try String(
            contentsOf: repositoryRoot.appendingPathComponent("Sources/YuzhangProduct/LegalText.swift"),
            encoding: String.Encoding.utf8
        )
        let policy = try XCTUnwrap(extractTripleQuoted(source, named: "privacyPolicy"))
        let terms = try XCTUnwrap(extractTripleQuoted(source, named: "termsOfService"))
        let version = try XCTUnwrap(constant(source, named: "privacyPolicyVersion"))
        let effective = try XCTUnwrap(constant(source, named: "privacyPolicyEffectiveDate"))

        let pages = [
            ("privacy/index.html", policy, [version, effective]),
            ("privacy/terms-of-service.html", terms, []),
        ]
        var missing: [String] = []
        for (path, body, _) in pages {
            let pageURL = repositoryRoot.appendingPathComponent(path)
            guard FileManager.default.fileExists(atPath: pageURL.path) else {
                missing.append("\(path) 不存在——跑 `python3 scripts/gen-legal-pages.py` 生成")
                continue
            }
            let html = try String(contentsOf: pageURL, encoding: String.Encoding.utf8)
            // 网页里有 `<strong>` 等标签会把一行**从中间**切开
            //（「AI 解释与问答（**默认关闭**）」→ 「AI 解释与问答（<strong>默认关闭</strong>）」），
            // 所以比对前把标签剥掉、实体还原——比的是**文本内容**，不是 HTML 结构。
            let plainText = html
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
            for rawLine in body.split(separator: "\n") {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("语账 ·") else { continue }   // 标题行单独渲染
                // 生成器会剥掉列表/编号前缀（`· `、`1) `、`a. `）并把续行并入上一项，
                // 所以比对的是**剥掉前缀后的正文**，而不是整行。
                let content = line
                    .replacingOccurrences(of: "^[·]\\s*", with: "", options: .regularExpression)
                    .replacingOccurrences(of: "^\\d+\\)\\s*", with: "", options: .regularExpression)
                    .replacingOccurrences(of: "^[a-z]\\.\\s*", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
                guard !content.isEmpty else { continue }
                // 网页里 `<strong>` 会把一行从中间切开、实体也会转义，
                // 所以比对的是**剥掉标签后的纯文本**（plainText）。
                // 只需再剥掉源文本的粗体标记。
                let plain = content.replacingOccurrences(of: "**", with: "")
                if !plainText.contains(plain) {
                    missing.append("\(path)：缺「\(content.prefix(40))…」")
                }
            }
        }
        XCTAssertTrue(missing.isEmpty,
                      "已发布法律页与 LegalText.swift 不一致（政策改了但没重新生成网页）：\n"
                      + missing.prefix(10).joined(separator: "\n")
                      + (missing.count > 10 ? "\n…共 \(missing.count) 处" : "")
                      + "\n→ 跑 `python3 scripts/gen-legal-pages.py` 后重新提交")
    }

    /// 从 Swift 源码里取三引号正文（含换行）。
    private func extractTripleQuoted(_ source: String, named name: String) -> String? {
        guard let start = source.range(of: "public static let \(name) = \"\"\"") else { return nil }
        let rest = source[start.upperBound...]
        guard let end = rest.range(of: "\n    \"\"\"") else { return nil }
        return String(rest[..<end.lowerBound]).trimmingCharacters(in: .newlines)
    }

    /// 从 Swift 源码里取字符串常量。
    private func constant(_ source: String, named name: String) -> String? {
        guard let range = source.range(of: "public static let \(name) = \"") else { return nil }
        let rest = source[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    /// **小组件不得打开账本数据库**：它只允许读 App 写出的快照 JSON。
    /// 理由（写进代码注释也写进门禁）：小组件读时限极短，开 SQLite + 重放会超时；
    /// 更重要的是账本本体不该离开 App 沙盒——这条一旦被绕过，隐私承诺就破了。
    func testWidgetNeverOpensLedgerDatabase() throws {
        let widgetDir = repositoryRoot.appendingPathComponent("App/YuzhangWidget")
        var offenders: [String] = []
        for file in swiftFiles(under: "App/YuzhangWidget") {
            let content = try String(contentsOf: file, encoding: .utf8)
            let relative = file.path.replacingOccurrences(of: widgetDir.path + "/", with: "")
            // 只扫**代码行**：注释里解释"为什么不能开 SQLite"是正当的，不该被门禁误伤。
            for (index, line) in content.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || trimmed.hasPrefix("*") || trimmed.hasPrefix("/*") { continue }
                for banned in ["YuzhangData", "SQLite", "LedgerStore"] where line.contains(banned) {
                    offenders.append("\(relative):\(index + 1)：出现了 \(banned)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "小组件只能读快照（App Group JSON），不能接触账本库：\(offenders)")
    }

    /// 首页/决策这两个引擎**接受 degraded 输入是设计**（它们负责把降级标成"约/暂定"），
    /// 但必须**显式收到完整性**：`SafeToSpendInputBuilder` 要 `snapshot:`，
    /// `DecisionEngine` 要 `dataCompleteness:`（或走 `view:` 入口 = 数据已干净）。
    /// 否则降级信息在调用点就被丢掉，引擎只能"假装一切都是确定的"。
    func testPublishingEnginesReceiveCompleteness() throws {
        // (调用名, 必需的完整性参数之一)
        let requirements: [(String, [String])] = [
            ("SafeToSpendInputBuilder.build(", ["snapshot:"]),
            ("DecisionEngine.evaluate(", ["dataCompleteness:", "view:"]),
        ]
        var offenders: [String] = []
        for directory in ["Sources", "App"] {
            for file in swiftFiles(under: directory) {
                let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
                let content = try String(contentsOf: file, encoding: .utf8)
                for (needle, accepted) in requirements {
                    var searchRange = content.startIndex..<content.endIndex
                    while let found = content.range(of: needle, range: searchRange) {
                        let tail = content[found.upperBound...].prefix(500)
                        if !accepted.contains(where: { tail.contains($0) }) {
                            let line = content[content.startIndex..<found.lowerBound].filter { $0 == "\n" }.count + 1
                            offenders.append("\(relative):\(line)  \(needle)缺少 \(accepted)")
                        }
                        searchRange = found.upperBound..<content.endIndex
                    }
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "完整性信息在调用点丢失（B-13/B-43）：\(offenders)。"
                      + "要么传 snapshot:/dataCompleteness:，要么改用 view: 入口。")
    }

    /// **清空全部数据必须覆盖每一张用户数据表**（隐私承诺不能有漏项）。
    ///
    /// 这条门禁是因为一个真实漏项才写的：新增 `agent_runs/agent_tool_results`、
    /// `import_batches`、`learning_outbox`、`beneficiary_tags` 之后，
    /// `wipeAllData` 的清单没跟上——"已清空全部本地数据"就会留一份工具输出里的金额。
    func testWipeCoversEveryUserDataTable() throws {
        let migrations = try String(
            contentsOf: repositoryRoot.appendingPathComponent("Sources/YuzhangData/Migrations.swift"),
            encoding: .utf8
        )
        // schema 里的表（含迁移期的 *_new 临时表——它们只在迁移瞬间存在，不算用户数据）
        var schemaTables = Set<String>()
        let pattern = try NSRegularExpression(pattern: #"CREATE TABLE (?:IF NOT EXISTS )?([a-z_]+)"#)
        for match in pattern.matches(in: migrations, range: NSRange(migrations.startIndex..., in: migrations)) {
            if let range = Range(match.range(at: 1), in: migrations) {
                let name = String(migrations[range])
                if !name.hasSuffix("_new") { schemaTables.insert(name) }
            }
        }
        let ports = try String(
            contentsOf: repositoryRoot.appendingPathComponent("Sources/YuzhangData/LedgerStore+Ports.swift"),
            encoding: .utf8
        )
        guard let wipeBlock = ports.range(of: "public func wipeAllData") else {
            return XCTFail("找不到 wipeAllData")
        }
        let wiped = Set(
            try NSRegularExpression(pattern: #""([a-z_]+)""#)
                .matches(in: ports, range: NSRange(wipeBlock.lowerBound..., in: ports))
                .compactMap { match -> String? in
                    guard let range = Range(match.range(at: 1), in: ports) else { return nil }
                    return String(ports[range])
                }
                .filter { $0.contains("_") || $0.count > 3 }   // 过滤掉非表名字面量
        )
        // 允许保留的：账本元数据（版本/世代）、sqlite 内部表
        let allowedToKeep: Set<String> = ["ledger_metadata"]
        let missing = schemaTables.subtracting(wiped).subtracting(allowedToKeep)
        XCTAssertTrue(missing.isEmpty,
                      "清空数据会漏掉这些表：\(missing.sorted())。"
                      + "新增用户数据表时必须同步 wipeAllData（隐私承诺不能有漏项）。")
    }

    /// 情景推演与现金流轨迹是**发布数字**的引擎：必须从 `VerifiedLedgerView` 算（C-45 类型约束）。
    /// 裸 `transactions/accounts` 入口留给纯计算与测试——生产路径用了就会让残缺数据变成预测。
    func testPublishEnginesUseVerifiedView() throws {
        let banned = ["ScenarioEngine.simulate(", "CashFlowTimelineEngine.project(", "WeeklyReviewEngine.weekly("]
        var offenders: [String] = []
        for directory in ["Sources", "App"] {
            for file in swiftFiles(under: directory) {
                let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
                let content = try String(contentsOf: file, encoding: .utf8)
                for needle in banned {
                    var searchRange = content.startIndex..<content.endIndex
                    while let found = content.range(of: needle, range: searchRange) {
                        // 调用点后 400 字符内必须出现 `view:`（覆盖多行参数）
                        let tail = content[found.upperBound...].prefix(400)
                        if !tail.contains("view:") {
                            let line = content[content.startIndex..<found.lowerBound].filter { $0 == "\n" }.count + 1
                            offenders.append("\(relative):\(line)  \(needle)没有用 view:")
                        }
                        searchRange = found.upperBound..<content.endIndex
                    }
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "发布引擎必须走 VerifiedLedgerView 入口（C-45）：\(offenders)")
    }

    /// C-45 的分层约定：**发布数字**的路径只允许调 `replayVerified`，
    /// 直接调纯 `replay` 必须显式登记并写明理由（否则就是"拿裸 events 当事实发布"）。
    ///
    /// 允许清单每一项都要回答："这里为什么不需要已验证？"
    func testPublishPathsDoNotCallPureReplay() throws {
        let allowed: [String: String] = [
            // 快照构建器就是"完整性判定者"本身：它需要**构造 degraded 快照**才能如实标 completeness。
            "Sources/YuzhangFinance/FinancialSnapshot.swift": "快照构建器负责判完整性，需支持 degraded",
        ]
        var offenders: [String] = []
        for directory in ["Sources", "App"] {
            for file in swiftFiles(under: directory) {
                let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
                if allowed[relative] != nil { continue }
                let content = try String(contentsOf: file, encoding: .utf8)
                for (index, line) in content.components(separatedBy: .newlines).enumerated()
                where line.contains("FinancialStateEngine.replay(") && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    offenders.append("\(relative):\(index + 1)  \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "发布路径必须用 replayVerified（C-45）。直接在 \(offenders) 调纯 replay 会让残缺余额被当事实发布；"
                      + "若确需纯 replay（诊断/构造 degraded 快照），请加入本测试的允许清单并写明理由。")
    }

    /// 先写成新版本、又被后续旧步骤改小；于是**下次打开数据库时旧迁移全部重跑**，
    /// 表现为 `duplicate column name` / `table already exists`——
    /// 排查时看到的是"迁移不幂等"，而真正的原因是"顺序错了"。
    /// （本月的报销（013）与学习事件（016）两次都栽在这里。）
    func testMigrationStepsAreInAscendingVersionOrder() throws {
        let source = try String(
            contentsOfFile: repositoryRoot.appendingPathComponent("Sources/YuzhangData/Migrations.swift").path,
            encoding: .utf8
        )
        // 只取 applyStep / applyAddColumn / applyTableRebuild 的调用，按源码出现顺序取版本号
        let pattern = "(?:applyStep|applyAddColumn|applyTableRebuild)\\(db,[^)]*toVersion:\\s*(\\d+)"
        let regex = try NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
        let range = NSRange(source.startIndex..<source.endIndex, in: source)
        let versions = regex.matches(in: source, range: range).compactMap { match -> Int? in
            guard let captured = Range(match.range(at: 1), in: source) else { return nil }
            return Int(source[captured])
        }
        XCTAssertFalse(versions.isEmpty, "没解析到迁移步骤——正则或文件结构变了，请修测试")
        for (previous, next) in zip(versions, versions.dropFirst()) {
            XCTAssertLessThan(
                previous, next,
                "迁移顺序必须递增：\(previous) 出现在 \(next) 之前。"
                    + "把新迁移插到旧迁移之前会让 user_version 回退，下次开库重跑旧迁移。"
            )
        }
    }
}

// MARK: - 铁律文档与代码不许漂移

extension SourceHygieneTests {
    /// 规范文档必须存在，且它引用的**每个检查名都要真实存在**。
    ///
    /// 为什么要这条：文档最容易变成"写过就算做过"。
    /// 而这份文档（`docs/27-development-invariants.md`）的价值恰恰在于
    /// **每条铁律都指向一个真的会失败的门禁**——一旦某个检查被改名或删掉，
    /// 文档就会开始撒谎，而这比没有文档更糟。
    func testDevelopmentInvariantsDocReferencesRealChecks() throws {
        let root = repositoryRoot
        let doc = root.appendingPathComponent("docs/27-development-invariants.md")
        let docText = try String(contentsOf: doc, encoding: .utf8)

        // 四条铁律都要在
        for phrase in ["写入路径清单", "信退出码", "个人化数据", "迁移"] {
            XCTAssertTrue(docText.contains(phrase), "铁律文档缺少「\(phrase)」这一条")
        }

        // 文档里以 `testXxx` 形式提到的检查，必须真的能在测试目录里找到
        let regex = try NSRegularExpression(pattern: "`(test[A-Za-z0-9_]+)`")
        let range = NSRange(docText.startIndex..<docText.endIndex, in: docText)
        let names = regex.matches(in: docText, range: range).compactMap { match -> String? in
            Range(match.range(at: 1), in: docText).map { String(docText[$0]) }
        }
        XCTAssertFalse(names.isEmpty, "文档里应当以 `testXxx` 形式引用具体检查")

        let testsRoot = root.appendingPathComponent("Tests")
        let enumerator = FileManager.default.enumerator(at: testsRoot, includingPropertiesForKeys: nil)
        var allTestSource = ""
        while let file = enumerator?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            allTestSource += (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        }
        for name in Set(names) {
            XCTAssertTrue(allTestSource.contains("func \(name)("),
                          "铁律文档引用了 `\(name)`，但它已经不存在了——"
                            + "要么恢复它，要么更新文档（文档撒谎比没文档更糟）")
        }

        // 门禁脚本也要在（铁律 2 的载体）
        let gate = root.appendingPathComponent("scripts/gate.sh")
        XCTAssertTrue(FileManager.default.fileExists(atPath: gate.path),
                      "铁律 2 的载体 `scripts/gate.sh` 不存在")
    }
}

// MARK: - 「点了没反应」：用户动作必须最终产生可感知效果

extension SourceHygieneTests {
    /// Swift 方法体提取（大括号配对）。测试内部用，容忍不完美：
    /// 解析不出来就**跳过**该候选，而不是误报。
    private func methodBodies(in source: String) -> [String: String] {
        var result: [String: String] = [:]
        let pattern = "\n    (?:@MainActor\n    )?(?:@discardableResult\n    )?(?:private |public )?(?:static )?func ([A-Za-z_][A-Za-z0-9_]*)\\("
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return result }
        let ns = source as NSString
        for match in regex.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: match.range(at: 1))
            let searchStart = match.range.location + match.range.length
            guard let braceRange = source.range(of: "{", range: Range(NSRange(location: searchStart,
                                                                             length: ns.length - searchStart), in: source)!)
            else { continue }
            var depth = 0
            var index = braceRange.lowerBound
            while index < source.endIndex {
                let character = source[index]
                if character == "{" { depth += 1 }
                else if character == "}" {
                    depth -= 1
                    if depth == 0 { break }
                }
                index = source.index(after: index)
            }
            guard depth == 0 else { continue }
            result[name] = String(source[braceRange.lowerBound...index])
        }
        return result
    }

    /// **用户动作必须最终产生可感知效果**。
    ///
    /// 用户实测反馈过两次"点了没反应"（`interventionIDs` 缺失导致静默 return、
    /// 「待报销」表态后又被重新插回队列）。这类是**过程问题**：
    /// 让用户一个个去发现是不可接受的。
    ///
    /// 做法：以"效果原子"为起点（写库 / 提示 / 改状态 / 写偏好 / 发通知），
    /// 沿调用关系做**传递闭包**，得到所有"会有效果"的方法；
    /// 然后检查每一个按钮/开关动作里引用的方法，是否落在集合里。
    ///
    /// 解析不出来的一律**跳过**（宁可漏报，不误报）——
    /// 一个会误报的门禁只会教人忽略它。
    func testEveryButtonActionReachesAVisibleEffect() throws {
        var source = ""
        for file in swiftFiles(under: "App/YuzhangApp") {
            source += (try? String(contentsOf: file, encoding: String.Encoding.utf8)) ?? ""
        }
        let bodies = methodBodies(in: source)
        XCTAssertFalse(bodies.isEmpty, "没解析到任何方法——解析逻辑失效了，请修测试")

        // 效果原子：出现这些就等于"用户能看到 / 数据被改"
        let atoms = ["notice(", "session.", "refresh()", "dismiss()", "store?.", "store.",
                     "UserDefaults", "subscriptions", "checkpoint()", "writeWidgetSnapshot()",
                     "path.append", "showExportShare", "showBillImporter", "showBackupImporter",
                     "showBufferEditor", "showWipeConfirm", "exportFileURL", "onboardingDone",
                     "needsPrivacyNotice", "autonomyRevision", "proProducts", "entitlement",
                     "notificationPermissionDenied", "recentAIRuns", "cachedEvents",
                     "eventsLoaded", "recurringPlans", "evidenceTitle", "evidenceTransactions",
                     "detailTransaction", "editingDraftID", "cloudAPIKey", "appliedInsightIDs",
                     "connectionTest", "reimbursementOutstanding", "learningDataQuality",
                     "recentLearningEvents", "pendingDrafts", "workQueue", "receiptRawText",
                     "renameAccountTarget", "newAccountName", "bufferInput", "recurrenceOptOut",
                     "expandedSplitDraftIDs", "isPaused", "goalPlans"]
        func hasAtom(_ body: String) -> Bool { atoms.contains { body.contains($0) } }

        // 传递闭包：地不动点
        var visible = Set(bodies.filter { hasAtom($0.value) }.keys)
        var changed = true
        while changed {
            changed = false
            for (name, body) in bodies where !visible.contains(name) {
                if visible.contains(where: { body.contains($0 + "(") }) {
                    visible.insert(name); changed = true
                }
            }
        }

        // 收集所有 Button / Toggle 的**动作块**（用括号配对，不用贪婪正则——
        // 正则版本实测漏掉了故意插入的死胡同按钮，所以不能用）。
        var actionBlocks: [String] = []
        for keyword in ["Button", "Toggle", "onTapGesture"] {
            var searchStart = source.startIndex
            while let keywordRange = source.range(of: keyword, range: searchStart..<source.endIndex) {
                searchStart = keywordRange.upperBound
                // 找到该控件后面的**第一个 `{`**（动作块起点）
                guard let brace = source.range(of: "{", range: searchStart..<source.endIndex) else { break }
                // 只在"近距离"内认为它是这个动作块（避免把后续无关的 `{` 当成动作块）
                let gap = source.distance(from: searchStart, to: brace.lowerBound)
                guard gap < 400 else { continue }
                var depth = 0
                var index = brace.lowerBound
                while index < source.endIndex {
                    if source[index] == "{" { depth += 1 }
                    else if source[index] == "}" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    index = source.index(after: index)
                }
                guard depth == 0 else { continue }
                let block = String(source[brace.lowerBound...index])
                // 只保留"看起来是动作"的块：里面有调用或状态写入
                if block.contains("(") || block.contains("=") { actionBlocks.append(block) }
            }
        }
        XCTAssertGreaterThan(actionBlocks.count, 10,
                             "只解析到 \(actionBlocks.count) 个动作块——解析逻辑可能失效了")

        var suspicious: [String] = []
        for block in actionBlocks {
            let referenced = bodies.keys.filter { block.contains($0 + "(") }
            if referenced.contains(where: { visible.contains($0) }) { continue }
            // 直接改 @State / Binding 也算有效果（Toggle 的 set 闭包就是这种）
            if block.contains("$") || block.contains("= ") || block.contains("toggle()") { continue }
            // 只有"调了方法但没有一个能到效果"才是可疑
            guard !referenced.isEmpty else { continue }
            suspicious.append(block.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160).description)
        }
        XCTAssertTrue(suspicious.isEmpty,
                      "有 \(suspicious.count) 个用户动作**到不了任何可感知效果**"
                        + "（点了会没反应）：\n" + suspicious.joined(separator: "\n---\n"))
    }
}

// MARK: - 用户动作不许在"未就绪"上静默返回

extension SourceHygieneTests {
    /// **按钮可达的方法里，任何 `guard … else { return }` 都必须"会说话"。**
    ///
    /// 用户实测抱怨过两次"点了没反应"。成因都是**空 return**：
    /// 用户点了按钮、什么都没发生，也无法区分"没准备好" / "对象不在了" / "功能坏了"。
    ///
    /// 允许的两种写法：
    ///   1. 用会说话的取用器 —— `readyStore()` / `readyAPI()` / `readySubscriptions()`
    ///      / `readyPipeline()` / `pendingDraftIndex()` / `validatedName()`；
    ///   2. 落在下面的**豁免名单**里（生命周期调用、或紧跟在一句提示之后）。
    ///
    /// 为什么要推广到"所有空 return"而不是只盯 store/api：
    /// 我修完 store/api 那一类之后，剩下的空 return（"草稿不在了""名称没变"
    /// "订阅服务不可用"）**全都是同一类问题**——只盯两种模式等于留了一大片。
    func testButtonActionsNeverSilentlyReturnOnReadiness() throws {
        var source = ""
        for file in swiftFiles(under: "App/YuzhangApp") {
            source += (try? String(contentsOf: file, encoding: String.Encoding.utf8)) ?? ""
        }
        XCTAssertFalse(source.isEmpty, "没读到 App 源码——路径逻辑可能失效了")

        // 会说话的取用器：出现这些就等于"用户会看到一句话"
        let speaking = [
            "readyStore()", "readyAPI()", "readySubscriptions()", "readyPipeline()",
            "pendingDraftIndex(", "validatedName(",
        ]
        // 豁免：生命周期调用（给它们弹提示只是噪声），以及取用器自身
        let exempt: Set<String> = [
            "refresh", "bootstrap", "persistOnBackground", "loadAIRuns", "reloadRecurringPlans",
            "refreshAfterChange", "makeDraft", "record", "apply",
            "readyStore", "readyAPI", "readySubscriptions", "readyPipeline",
            "pendingDraftIndex", "validatedName", "loadEventsIfNeeded",
            // completeOnboarding 的空输入 = 用户选择**跳过期初余额**（合法路径，界面无失败可言）；
            // 真失败路径（存储未就绪/无账户/类型不符）都已 notice。
            "completeOnboarding",
            // 确认入口的**防双击**：重复点被刻意静默丢弃，因为**第一次点击正在执行**——
            // 用户动作是有反应的（不是"点了没反应"）。若这里弹"还在处理中"，
            // 双击会看到一句噪声提示；而旁路动作（建重复计划/拆分落库）没有幂等键，
            // 双击会真的执行两次（ConfirmDoubleTapTests 实测：摘掉防护会建出 2 个计划）。
            "confirmPendingDraft", "confirmAll", "confirmDraft",
        ]

        // **只在 Button / Toggle 的动作块里直接调用的方法**才算"用户动作"。
        //
        // 一开始我用"源码里出现过 model.X("当判据，结果把内部 helper 与
        // 生命周期调用（writeWidgetSnapshot / materializeRecurringPlans…）也算进来了——
        // 那些地方的静默返回是**正确的**（不是用户点出来的）。
        // 判据太宽就等于制造误报，而误报的门禁只会教人忽略它。
        var actionBlocks: [String] = []
        for keyword in ["Button", "Toggle", "onTapGesture"] {
            var searchStart = source.startIndex
            while let keywordRange = source.range(of: keyword, range: searchStart..<source.endIndex) {
                searchStart = keywordRange.upperBound
                guard let brace = source.range(of: "{", range: searchStart..<source.endIndex) else { break }
                guard source.distance(from: searchStart, to: brace.lowerBound) < 400 else { continue }
                var depth = 0
                var cursor = brace.lowerBound
                while cursor < source.endIndex {
                    if source[cursor] == "{" { depth += 1 }
                    else if source[cursor] == "}" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    cursor = source.index(after: cursor)
                }
                guard depth == 0 else { continue }
                actionBlocks.append(String(source[brace.lowerBound...cursor]))
            }
        }
        XCTAssertGreaterThan(actionBlocks.count, 10, "只解析到 \(actionBlocks.count) 个动作块")
        var userActionNames = Set<String>()
        for block in actionBlocks {
            var searchRange = block.startIndex..<block.endIndex
            while let found = block.range(of: "model.", range: searchRange) {
                let rest = block[found.upperBound...]
                let name = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
                if !name.isEmpty { userActionNames.insert(String(name)) }
                searchRange = found.upperBound..<block.endIndex
            }
        }
        XCTAssertGreaterThan(userActionNames.count, 5, "没解析出用户动作名")

        let lines = source.components(separatedBy: "\n")
        var offenders: [String] = []
        var scanned = 0
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let isDeclaration = line.hasPrefix("    func ")
                || line.hasPrefix("    private func ")
                || line.hasPrefix("    static func ")
                || line.hasPrefix("    private static func ")
            guard isDeclaration else { index += 1; continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let parenIndex = trimmed.firstIndex(of: "("),
                  let funcRange = trimmed.range(of: "func ") else { index += 1; continue }
            let name = String(trimmed[funcRange.upperBound..<parenIndex])

            var cursor = index
            while cursor < lines.count && !lines[cursor].contains("{") { cursor += 1 }
            var depth = 0
            var end = cursor
            while end < lines.count {
                depth += lines[end].filter { $0 == "{" }.count
                depth -= lines[end].filter { $0 == "}" }.count
                if end > cursor && depth <= 0 { break }
                end += 1
            }
            if userActionNames.contains(name), !exempt.contains(name) {
                scanned += 1
                for lineIndex in index...min(end, lines.count - 1) {
                    let text = lines[lineIndex]
                    // 只认"整行就是 guard … else { return }"这种空 return
                    guard text.contains("else { return }") else { continue }
                    if text.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
                    if speaking.contains(where: { text.contains($0) }) { continue }
                    offenders.append("\(name): \(text.trimmingCharacters(in: .whitespaces))")
                }
            }
            index = max(end, index) + 1
        }

        XCTAssertGreaterThan(scanned, 20, "只扫到 \(scanned) 个方法——解析逻辑可能失效了")
        XCTAssertTrue(offenders.isEmpty,
                      "这些方法在用户动作上**静默返回**（点了没反应）——"
                        + "请改用会说话的取用器，或把它加进豁免名单并写明理由：\n"
                        + offenders.joined(separator: "\n"))
    }
}

// MARK: - 元 → 分只许走 YuanConversion（防 Int64 trap 复发）

extension SourceHygieneTests {
    /// **禁止裸写 `Int64((x * 100).rounded())` 这类转换。**
    ///
    /// 为什么需要一条静态检查而不只是修掉现有几处：
    ///
    /// `Int64(someDouble)` 在数值超出可表示范围时**直接 trap（进程崩溃）**，
    /// 而这个坑在本项目里**反复出现 4 次以上**——每处都各自写了一遍保护，
    /// 于是必然有漏的：`ReceiptInterpreter.freeTextCitesUnstatedNumber`
    /// 与 `ReceiptOCR` 的两处就是漏网的，而它们处理的正是
    /// **模型自由文本**（提示注入可令其输出 25 位数字）与 **OCR 原始输出**
    /// （长编号被读成带小数的数）——最不该崩的两条输入。
    ///
    /// 所以口径必须只有一份（`YuanConversion`），并禁止再写裸转换。
    func testNoRawInt64ConversionFromDouble() throws {
        // 允许的位置：`YuanConversion` 自己（它就是那一份实现）
        let allowedFiles: Set<String> = ["Sources/YuzhangShared/YuanConversion.swift"]
        var offenders: [String] = []
        var scanned = 0

        for target in ["Sources", "App"] {
            for file in swiftFiles(under: target) {
                let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
                if allowedFiles.contains(relative) { continue }
                guard let text = try? String(contentsOf: file, encoding: String.Encoding.utf8) else { continue }
                scanned += 1
                for (offset, line) in text.components(separatedBy: "\n").enumerated() {
                    // 裸转换：Int64( ... * 100 ... ) 或 Int64(( ... ).rounded())
                    let stripped = line.trimmingCharacters(in: .whitespaces)
                    if stripped.hasPrefix("//") { continue }
                    let looksLikeConversion = line.contains("Int64(")
                        && (line.contains("* 100") || line.contains("* 100.0"))
                    // `SafeNumber` 那条路径用的是 String(Int(...))，不在禁止范围内
                    if looksLikeConversion {
                        offenders.append("\(relative):\(offset + 1): \(stripped)")
                    }
                }
            }
        }

        XCTAssertGreaterThan(scanned, 20, "只扫到 \(scanned) 个源文件——路径逻辑可能失效了")
        XCTAssertTrue(offenders.isEmpty,
                      "这些地方**裸做**了 Double → Int64 的元分转换，超出范围时会让进程崩溃。"
                        + "请改用 `YuanConversion.minorUnits(fromYuan:)`：\n"
                        + offenders.joined(separator: "\n"))
    }
}

// MARK: - 建库不许在主线程同步做

extension SourceHygieneTests {
    /// **App / 扩展层不许用同步 `LedgerStore(path:)`**，必须走 `LedgerStore.open(path:)`。
    ///
    /// ## 为什么
    ///
    /// 同步 `init(path:)` 在**调用方线程**上完成 `sqlite3_open_v2` + PRAGMA +
    /// `Migrations.apply`（实测首装 2.5s 量级）。App 主路径与 Siri 入口都从
    /// `@MainActor` 触发，用同步 init 就会**卡住主线程**——
    /// 而 Siri 那条的表现是"快捷指令没反应"，与"账本打不开"无法区分。
    ///
    /// `LedgerStore.open(path:)` 是 `nonisolated async`（actor 的 static 成员），
    /// 不继承调用方 actor → 建库与迁移在后台线程执行。
    ///
    /// ## 这条守卫的由来（值得记下）
    ///
    /// 我曾**误判** `open` 的注释"撒谎、其实仍阻塞主线程"（docs/18 D61），
    /// 并据此改错了注释。后来用同形状探针实测：
    /// `actor` 的 `static async` 从 `@MainActor` 调用 → 不在主线程（`ranOnMainThread=false`）。
    /// **真正的漏洞在 Siri 那条路径用的同步 init**，与本条检查一致。
    ///
    /// 允许的位置：`Sources/`（库内部与测试夹具会用同步 init，那是刻意且不在主线程上）。
    func testAppLayerNeverUsesSynchronousLedgerStoreInit() throws {
        var offenders: [String] = []
        for file in swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            guard let text = try? String(contentsOf: file, encoding: String.Encoding.utf8) else { continue }
            for (offset, line) in text.components(separatedBy: "\n").enumerated() {
                let stripped = line.trimmingCharacters(in: .whitespaces)
                if stripped.hasPrefix("//") { continue }
                if line.contains("LedgerStore(path:") {
                    offenders.append("\(relative):\(offset + 1): \(stripped)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "App 层用了**同步**建库（会卡住调用方线程，Siri 入口表现为\"没反应\"）。"
                        + "请改用 `try await LedgerStore.open(path:)`：\n"
                        + offenders.joined(separator: "\n"))
    }
}

// MARK: - App Store 上架守卫

extension SourceHygieneTests {
    /// **调试后门不许编进商店版**：`#if DEBUG` 必须包住它们。
    ///
    /// `yuzhang.debugPro` 能白拿 Pro、`debugBaiduCredentials` 能按任意路径读文件。
    /// 这两类东西在 Debug 里是我们的调试抓手，在商店版里则是**风控与隐私隐患**。
    /// 编译条件（`#if DEBUG`）比"运行时读 UserDefaults"可靠得多——
    /// 后者只要有人写进偏好设置就能打开。
    func testDebugBackdoorsAreCompiledOutOfRelease() throws {
        let appRoot = repositoryRoot.appendingPathComponent("App/YuzhangApp/YuzhangApp.swift")
        let source = try String(contentsOf: appRoot, encoding: String.Encoding.utf8)

        // 后门键：出现它（**在代码行里，不是注释里**）就必须在 #if DEBUG 区域内。
        //
        // 只匹配代码行很重要：这些键名在文档注释里也会出现，
        // 而"注释里提了一句"当然不该被判成后门。
        let lines = source.components(separatedBy: "\n")
        var debugDepth = 0
        for (offset, line) in lines.enumerated() {
            let stripped = line.trimmingCharacters(in: .whitespaces)
            if stripped.hasPrefix("#if DEBUG") { debugDepth += 1 }
            else if stripped.hasPrefix("#elseif") || stripped.hasPrefix("#else") { debugDepth = max(0, debugDepth - 1) }
            else if stripped.hasPrefix("#endif") { debugDepth = max(0, debugDepth - 1) }
            guard !stripped.hasPrefix("//"), !stripped.hasPrefix("///") else { continue }
            for key in ["yuzhang.debugPro", "yuzhang.debugBaiduCredentialsPath", "yuzhang.debugHideTips"] {
                guard stripped.contains(key) else { continue }
                XCTAssertGreaterThan(debugDepth, 0,
                                     "第 \(offset + 1) 行的 `\(key)` 没有包在 `#if DEBUG` 里——"
                                        + "商店版会带上这个后门。请用编译条件隔离，而不是运行时判断。")
            }
        }
    }

    /// **隐私清单必须申报真实用到的 Required-Reason API**。
    ///
    /// 漏申报是最常见的硬性拒收原因（ITMS-91053）。
    /// 这条检查把"用了什么 API"与"清单里写了什么"绑在一起：
    /// 以后谁引入文件时间戳/磁盘空间/开机时间 API，这里会先失败。
    func testPrivacyManifestDeclaresEveryUsedRequiredReasonAPI() throws {
        let manifestURL = repositoryRoot.appendingPathComponent("App/YuzhangApp/PrivacyInfo.xcprivacy")
        let manifest = try String(contentsOf: manifestURL, encoding: String.Encoding.utf8)

        var sources = ""
        for target in ["Sources", "App"] {
            for file in swiftFiles(under: target) {
                sources += (try? String(contentsOf: file, encoding: String.Encoding.utf8)) ?? ""
            }
        }
        XCTAssertFalse(sources.isEmpty)

        // Required-Reason API 大类 → 触发它的写法 → 清单里必须出现的类别名
        let rules: [(category: String, needles: [String])] = [
            ("NSPrivacyAccessedAPICategoryUserDefaults", ["UserDefaults.standard"]),
            ("NSPrivacyAccessedAPICategoryFileTimestamp",
             ["creationDate", "contentModificationDate", "attributesOfItem"]),
            // 磁盘空间：`attributesOfFileSystem` 是最容易漏的一个——
            // 本轮的"守卫自测"就是靠它发现这条检查原来抓不到（匹配词不全 = 假守卫）。
            ("NSPrivacyAccessedAPICategoryDiskSpace",
             ["volumeAvailableCapacity", "volumeTotalCapacity", "systemFreeSize",
              "systemSize", "statfs", "statvfs", "fstatfs", "fstatvfs",
              "attributesOfFileSystem"]),
            ("NSPrivacyAccessedAPICategorySystemBootTime",
             ["systemUptime", "mach_absolute_time"]),
        ]

        var missing: [String] = []
        for rule in rules {
            let used = rule.needles.contains { sources.contains($0) }
            guard used else { continue }
            // 文件时间戳：本项目只读 `.size`（不属于时间戳），单独放行并注明
            if rule.category == "NSPrivacyAccessedAPICategoryFileTimestamp",
               !sources.contains("creationDate"),
               !sources.contains("contentModificationDate") {
                continue
            }
            if !manifest.contains(rule.category) { missing.append(rule.category) }
        }
        XCTAssertTrue(missing.isEmpty,
                      "这些 Required-Reason API 在代码里用到了，但 `PrivacyInfo.xcprivacy` 没申报："
                        + "\(missing.joined(separator: ", "))（会被 App Store 以 ITMS-91053 拒收）")
    }

    /// **商店版不许有 `try!`**：正则字面量虽然几乎不会失败，
    /// 但"改错一个字符就启动即崩"是不该带上架的风险。
    func testNoTryBangInShippingPaths() throws {
        var offenders: [String] = []
        for target in ["Sources", "App"] {
            for file in swiftFiles(under: target) {
                let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
                guard let text = try? String(contentsOf: file, encoding: String.Encoding.utf8) else { continue }
                for (offset, line) in text.components(separatedBy: "\n").enumerated() {
                    let stripped = line.trimmingCharacters(in: .whitespaces)
                    if stripped.hasPrefix("//") || stripped.hasPrefix("///") { continue }
                    if stripped.contains("try!") {
                        offenders.append("\(relative):\(offset + 1): \(stripped)")
                    }
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "`try!` 会在失败时**直接崩溃**。请给一个安全回退：\n"
                        + offenders.joined(separator: "\n"))
    }
}

// MARK: - 上架门禁（2026-10-19 评审：docs/reviews/REVIEW-2026-10-16-appstore-readiness.md）
//
// 这一组对应"审核会逐字对照的三类承诺"：调试旁路、隐私文案、Pro 门控。
// 共同失败模式是**改了代码、忘了口径**（或反过来），所以要钉在这里。

extension SourceHygieneTests {
    /// QA/调试开关只许走 `DebugFlags` 单点，且 Release 里必须物理不存在。
    ///
    /// 此前 20+ 个 `yuzhang.debug*` 键被散读 `UserDefaults.standard` 且**无条件编译进
    /// Release**：`debugPro` 能直接返回 Pro 权益（绕过 StoreKit 的收入漏洞），
    /// 另有钩子从任意路径读密钥/写 OCR 原文——正是 2.3.1（隐藏功能）要抓的形态。
    func testDebugFlagsAreReadNowhereElse() throws {
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            if relative.hasSuffix("YuzhangShared/DebugFlags.swift") { continue }
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || trimmed.hasPrefix("///") { continue }
                let pattern = #"UserDefaults\.standard\.(bool|string|object|removeObject|integer)\(forKey: "yuzhang\.debug"#
                if line.range(of: pattern, options: .regularExpression) != nil {
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "调试开关必须经 `DebugFlags` 读取（Release 里恒空/恒 false），不许散读 UserDefaults：\n"
                        + offenders.joined(separator: "\n"))

        let shared = try String(contentsOf: repositoryRoot
            .appendingPathComponent("Sources/YuzhangShared/DebugFlags.swift"),
            encoding: String.Encoding.utf8)
        XCTAssertTrue(shared.contains("#if DEBUG"),
                      "DebugFlags 必须用 #if DEBUG 包住读取逻辑，否则 Release 里开关依然生效")
    }

    /// "默认离线"的口径必须处处一致：审核会拿付费墙/首启页对照隐私政策与实际行为。
    func testOfflineClaimsAreHonest() throws {
        let entitlements = try String(contentsOf: repositoryRoot
            .appendingPathComponent("Sources/YuzhangProduct/Entitlements.swift"),
            encoding: String.Encoding.utf8)
        guard let arrayStart = entitlements.range(of: "public static let freeHighlights = ["),
              let arrayEnd = entitlements.range(of: "]", range: arrayStart.upperBound..<entitlements.endIndex) else {
            return XCTFail("找不到 freeHighlights 数组（本门禁需随实现同步更新）")
        }
        let highlights = String(entitlements[arrayStart.lowerBound..<arrayEnd.upperBound])
        XCTAssertFalse(highlights.contains("不联网、不上传"),
                       "付费墙不能宣称『不联网、不上传』——本 App 有四个可选出网点，"
                         + "如实说『默认离线、联网可选』")
        XCTAssertTrue(highlights.contains("默认离线"), "免费清单必须如实说『默认离线』")

        let onboarding = try String(contentsOf: repositoryRoot
            .appendingPathComponent("App/YuzhangApp/OnboardingView.swift"),
            encoding: String.Encoding.utf8)
        XCTAssertFalse(onboarding.contains("只有两种情况会联网"),
                       "首启告知页漏报出网点（曾漏掉云端小票识别与 PCC）——改成逐项枚举")

        let app = try String(contentsOf: repositoryRoot
            .appendingPathComponent("App/YuzhangApp/YuzhangApp.swift"),
            encoding: String.Encoding.utf8)
        guard let summaryRange = app.range(of: "var networkUsageSummary"),
              let bodyRange = app.range(of: "\n    }", range: summaryRange.upperBound..<app.endIndex) else {
            return XCTFail("找不到 networkUsageSummary 实现")
        }
        let summary = String(app[summaryRange.lowerBound..<bodyRange.upperBound])
        XCTAssertTrue(summary.contains("cloudOCREnabled"),
                      "networkUsageSummary 必须检查云端小票识别开关（曾因此谎报『当前不联网』）")
    }

    /// PCC（Apple 免费云端模型）必须挂在用户的开关与 Pro 门控**两道**之下。
    func testPCCGatewayRequiresUserSwitchAndProGate() throws {
        let app = try String(contentsOf: repositoryRoot
            .appendingPathComponent("App/YuzhangApp/YuzhangApp.swift"),
            encoding: String.Encoding.utf8)
        guard let fnRange = app.range(of: "private func buildPCCGateway()"),
              let bodyRange = app.range(of: "\n    }", range: fnRange.upperBound..<app.endIndex) else {
            return XCTFail("找不到 buildPCCGateway 实现")
        }
        let body = String(app[fnRange.lowerBound..<bodyRange.upperBound])
        XCTAssertTrue(body.contains("allows(.cloudAI)"),
                      "PCC 必须校验 Pro 门控（付费墙承诺『AI 问答与解释』是 Pro 的真实校验点）")
        XCTAssertTrue(body.contains("cloudAIEnabled"),
                      "PCC 必须挂在用户的『云端 AI』开关下——出网默认关闭，PCC 也不例外")
    }

    /// 元→分换算**不许有 trap 路径**（含 App 层：键盘输入与 LLM 输出两条路径）。
    func testYuanConversionNeverTraps() throws {
        var offenders: [String] = []
        for file in swiftFiles(under: "Sources") + swiftFiles(under: "App") {
            let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
            if relative.hasSuffix("YuzhangShared/YuanConversion.swift") { continue }
            let text = try String(contentsOf: file, encoding: String.Encoding.utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || trimmed.hasPrefix("///") { continue }
                if line.range(of: #"\w*[yY]uan\s*\*\s*100"#, options: .regularExpression) != nil {
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "元→分必须走 YuanConversion.minorUnits（不 trap）；直接乘 100 会在输入超长时崩溃：\n"
                        + offenders.joined(separator: "\n"))
    }

    /// 本地 StoreKit 配置里的商品 ID 必须与代码**完全一致**。
    ///
    /// 为什么需要：`Products.storekit` 是"在模拟器里验购买链路"的唯一入口，
    /// 一旦它和 `StoreKitSubscriptionStore` 的 ID 漂移，购买测试就会在**错误的商品**上通过，
    /// 而真正的 ID 到 TestFlight/生产才发现拉不到商品。
    func testStoreKitConfigurationMatchesProductIDs() throws {
        let store = try String(contentsOf: repositoryRoot
            .appendingPathComponent("App/YuzhangApp/StoreKitSubscriptionStore.swift"),
            encoding: String.Encoding.utf8)
        let config = try String(contentsOf: repositoryRoot
            .appendingPathComponent("App/YuzhangApp/Products.storekit"),
            encoding: String.Encoding.utf8)

        func ids(in text: String, pattern: String) -> Set<String> {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
            let ns = text as NSString
            return Set(regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
                ns.substring(with: $0.range(at: 1))
            })
        }
        let codeIDs = ids(in: store, pattern: #""(com\.yuzhang\.pro\.[a-z]+)""#)
        let configIDs = ids(in: config, pattern: #""productID"\s*:\s*"(com\.yuzhang\.pro\.[a-z]+)""#)

        XCTAssertFalse(codeIDs.isEmpty, "没从代码里解析到商品 ID（实现变了？）")
        XCTAssertEqual(codeIDs, configIDs,
                       "Products.storekit 与代码的商品 ID 不一致：代码 \(codeIDs.sorted()) / 配置 \(configIDs.sorted())")
    }

    /// 审计验收标准「连续 20 次完整门禁无非确定性失败」：测试里不许用系统随机数。
    ///
    /// 真实案例：`PersonalModelConfidenceTests` 用 `Int64.random(in:)` 造噪声，
    /// 同一份代码时而绿时而红——门禁的"红"失去信息量，人就开始怀疑门禁而不是代码。
    /// 要造抖动请用确定性伪随机（同输入同输出），否则测试不是测试。
    func testTestsDoNotUseSystemRandomness() throws {
        let pattern = try NSRegularExpression(
            pattern: #"\b(Int|Int8|Int16|Int32|Int64|UInt|UInt32|UInt64|Double|Float|Bool|CGFloat)\.random\s*\(|\.shuffled\s*\("#
        )
        var offenders: [String] = []
        for file in swiftFiles(under: "Tests") {
            // 守卫自己：它的正则字面量里就写着被禁的调用形态（不是真的在调用）。
            if file.lastPathComponent == "SourceHygieneTests.swift" { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            let ns = text as NSString
            for match in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let line = text.prefix(upTo: text.index(text.startIndex, offsetBy: match.range.location))
                    .filter { $0 == "\n" }.count + 1
                offenders.append("\(file.lastPathComponent):\(line)")
            }
        }
        // 本测试自身的正则里不含被匹配的调用形态；其余文件一律不许。
        XCTAssertEqual(offenders, [], "测试里用了系统随机数（结果会时绿时红）：\(offenders)")
    }

    /// UX 重构（docs/47 §8.4）：图标迁移的**棘轮**——不许新增硬编码 SF Symbol 字面量。
    ///
    /// 现状：App + Product 里还有 189 处 `Image(systemName:)` / `Label(systemImage:)` 字面量
    /// （旧页面），全量迁移尚未完成；新设计系统（DesignSystem / Iconography / 新组件）走
    /// `YZIconName` 语义目录。这条测试钉住"存量不再增加"：新增 UI 请用 `YZIcon`。
    func testHardcodedSFSymbolLiteralsDoNotIncrease() throws {
        let pattern = try NSRegularExpression(pattern: #"systemImage:\s*"|Image\(systemName:\s*""#)
        var count = 0
        for directory in ["App/YuzhangApp", "Sources/YuzhangProduct"] {
            for file in swiftFiles(under: directory) {
                let text = try String(contentsOf: file, encoding: .utf8)
                let ns = text as NSString
                count += pattern.numberOfMatches(in: text, range: NSRange(location: 0, length: ns.length))
            }
        }
        let baseline = 189
        XCTAssertLessThanOrEqual(count, baseline,
            "硬编码 SF Symbol 字面量从 \(baseline) 增到 \(count)——新 UI 请走 YZIconName / YZIcon")
        XCTAssertGreaterThanOrEqual(count, 150, "计数口径可能坏了（迁移后应调低 baseline，而不是判 0）")
    }

    /// UX 重构（docs/47 §7.5 / §8.2）：界面文案里**不用 emoji 图标**（状态由语义图标 + 文字表达）。
    func testUILabelsContainNoEmojiIcons() throws {
        let emoji = try NSRegularExpression(pattern: "[\u{1F300}-\u{1FAFF}]")
        let uiCall = try NSRegularExpression(pattern: #"(Text|Label|Button)\(\s*"[^"]*""#)
        var offenders: [String] = []
        for directory in ["App/YuzhangApp", "Sources/YuzhangProduct"] {
            for file in swiftFiles(under: directory) {
                let text = try String(contentsOf: file, encoding: .utf8)
                let ns = text as NSString
                for match in uiCall.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    let literal = ns.substring(with: match.range)
                    if emoji.firstMatch(in: literal, range: NSRange(location: 0, length: (literal as NSString).length)) != nil {
                        offenders.append("\(file.lastPathComponent): \(literal.prefix(40))")
                    }
                }
            }
        }
        XCTAssertEqual(offenders, [], "界面文案里出现 emoji 图标：\(offenders)")
    }

    /// UX 重构（docs/47 §7.3）：**Dynamic Type 棘轮**——固定点数字号不许再增加。
    ///
    /// 全项目已改为语义字号（`YZTypography.primary / meta / micro / amount`，随系统文字大小缩放）；
    /// 仍允许的固定点数只有：`YZTypography.icon()` 的倍率换算、`YZIcon` 的装饰图标、
    /// 分类色块等纯装饰位（共 8 处）。承载财务事实的文字禁止再用固定点数。
    func testFixedPointFontSizesDoNotIncrease() throws {
        let pattern = try NSRegularExpression(pattern: #"\.font\(\.system\(size:|\.system\(size:"#)
        var count = 0
        for directory in ["App/YuzhangApp", "Sources/YuzhangProduct"] {
            for file in swiftFiles(under: directory) {
                let text = try String(contentsOf: file, encoding: .utf8)
                let ns = text as NSString
                count += pattern.numberOfMatches(in: text, range: NSRange(location: 0, length: ns.length))
            }
        }
        let baseline = 8
        XCTAssertLessThanOrEqual(count, baseline,
            "固定点数字号从 \(baseline) 增到 \(count)——文字请用 YZTypography 语义字号（随 Dynamic Type 缩放）")
    }
}
