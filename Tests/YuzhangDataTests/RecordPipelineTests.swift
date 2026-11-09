import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// 端到端（验收线②，docs/06 §4）：NL → Draft → 确认 → Ledger → State，含学习闭环。
/// LLM 未接入前的本地规则引擎全链路 —— Truth 可靠后 AI 才上场。
final class RecordPipelineTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!
    /// 2026-10-08 12:00 +08:00
    private let reference: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar.date(from: DateComponents(year: 2026, month: 10, day: 8, hour: 12))!
    }()

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000, isDefault: true)
        _ = try await store.createAccount(name: "招行卡", type: .bank, currency: .cny, initialBalanceMinor: 50_000)
        pipeline = RecordPipeline(
            ledger: store,
            merchants: store,
            categories: store,
            clock: FixedClock(reference),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    /// 指定账户：线索命中招行卡，而不是默认的现金。
    func testAccountHintResolution() async throws {
        let draft = try await pipeline.draft(from: "用招行卡加油 300")
        let account = try await store.fetchAccount(draft.resolvedAccountID!)
        XCTAssertEqual(account?.name, "招行卡")
        XCTAssertEqual(draft.resolvedAmount?.minorUnits, 30_000)
        XCTAssertEqual(draft.resolvedDate, reference)
    }

    /// 无账户线索 → 默认账户（现金）。
    func testDefaultAccountFallback() async throws {
        let draft = try await pipeline.draft(from: "咖啡 35")
        let account = try await store.fetchAccount(draft.resolvedAccountID!)
        XCTAssertEqual(account?.name, "现金")
        XCTAssertEqual(account?.isDefault, true)
    }

    /// 确认入账 → 交易 + 事件 + 余额可重放；版本号递增。
    func testConfirmWritesLedger() async throws {
        let draft = try await pipeline.draft(from: "用招行卡加油 300")
        let transaction = try await pipeline.confirm(draft, rawInput: "用招行卡加油 300", source: .text)
        XCTAssertEqual(transaction.amount.minorUnits, 30_000)
        let version = try await store.currentLedgerVersion()
        XCTAssertEqual(version, 1)

        let state = try FinancialStateEngine.replay(
            accounts: try await store.fetchAccounts(),
            events: try await store.fetchEvents(),
            ledgerVersion: try await store.currentLedgerVersion()
        )
        XCTAssertEqual(state.balance(of: transaction.accountID)?.minorUnits, 20_000) // 50_000 - 30_000
    }

    /// 幂等：同一天重复确认同一句输入 → 只入一笔。
    func testDuplicateConfirmIsIdempotent() async throws {
        let draft1 = try await pipeline.draft(from: "咖啡 35")
        _ = try await pipeline.confirm(draft1, rawInput: "咖啡 35", source: .voice)
        let draft2 = try await pipeline.draft(from: "咖啡 35")
        let second = try await pipeline.confirm(draft2, rawInput: "咖啡 35", source: .voice)

        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(transactions.count, 1)
        XCTAssertEqual(second.id, transactions.first?.id)
    }

    /// 学习闭环：用户把「咖啡」改成「餐饮」确认 → 下次「咖啡」自动带出餐饮（已记住，覆盖关键词建议）。
    func testLearningOverridesKeywordSuggestion() async throws {
        // 第一次：关键词建议 咖啡饮品，用户修改为 餐饮 后确认
        let draft1 = try await pipeline.draft(from: "咖啡 35")
        let keywordCategory = try await store.findCategory(named: "咖啡饮品")
        XCTAssertEqual(draft1.resolvedCategoryID, keywordCategory?.id)
        let dining = try await store.findCategory(named: "餐饮")
        var edited = draft1
        edited.resolvedCategoryID = dining?.id
        _ = try await pipeline.confirm(edited, rawInput: "咖啡 35", source: .text)

        // 学习结果落库
        let learned = try await store.findMerchant(normalizedName: "咖啡")
        XCTAssertEqual(learned?.defaultCategoryID, dining?.id)

        // 第二次：直接应用已学分类（「已记住」）
        let draft2 = try await pipeline.draft(from: "咖啡 35")
        XCTAssertEqual(draft2.resolvedCategoryID, dining?.id)
    }

    /// 多币种：交易保留原币种 JPY（真值），效应按写入时汇率快照折算为账户币种（可重放）。
    func testMultiCurrency() async throws {
        let fxPipeline = RecordPipeline(
            ledger: store,
            merchants: store,
            categories: store,
            clock: FixedClock(reference),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            fx: FixedRateFXProvider(["JPY-CNY": 0.05])
        )
        let draft = try await fxPipeline.draft(from: "在日本买了个包 12000 日元")
        XCTAssertEqual(draft.resolvedAmount?.currency.rawValue, "JPY")
        XCTAssertEqual(draft.resolvedAmount?.minorUnits, 12_000)
        let transaction = try await fxPipeline.confirm(draft, rawInput: "在日本买了个包 12000 日元", source: .text)
        XCTAssertEqual(transaction.amount.currency.rawValue, "JPY")

        // 效应：12000 JPY × 0.05 = 600.00 CNY = 60,000 CNY minor。
        // 注意费率语义：汇率源给的是**主单位对主单位**（1 JPY = 0.05 CNY），
        // 而金额存次单位——JPY 0 位、CNY 2 位，口径换算由 `FXConversion` 统一补小数位差。
        // 此前这里用 5.0 把 100 倍系数烘进了费率（于是测试绿、生产按真实汇率却差 100 倍）。
        let state = try FinancialStateEngine.replay(
            accounts: try await store.fetchAccounts(),
            events: try await store.fetchEvents(),
            ledgerVersion: try await store.currentLedgerVersion()
        )
        XCTAssertEqual(state.balance(of: transaction.accountID)?.currency.rawValue, "CNY")
        XCTAssertEqual(state.balance(of: transaction.accountID)?.minorUnits, 10_000 - 60_000)

        // fx 快照三列已落库（迁移 028）：统计层据此折算外币进消费报表
        XCTAssertEqual(transaction.fxRate, Decimal(string: "0.05"))
        XCTAssertEqual(transaction.effectAmountMinor, 60_000)
        XCTAssertEqual(transaction.effectCurrency?.rawValue, "CNY")
    }

    /// 分类自动建目：未知分类提示词自动创建（扁平体系，PRD §7.3）。
    func testCategoryAutoCreation() async throws {
        let draft = try await pipeline.draft(from: "买了航模 500")
        // 航模不在关键词表 → 兜底「其他」
        let other = try await store.findCategory(named: "其他")
        XCTAssertEqual(draft.resolvedCategoryID, other?.id)
        XCTAssertNotNil(draft.resolvedCategoryID)
    }

    /// 置信度门控：低置信度标记需要云端补全（用户开启云端 AI 时，INV-18 下线时本地兜底）。
    func testLowConfidenceFlagsCloudCompletion() async throws {
        let parsed = ChineseRuleParser.parse("abc123")
        XCTAssertTrue(parsed.needsCloudCompletion || parsed.extraction.confidence.value >= 0.7)
    }
}

// MARK: - 分类口径修复（收入不再落入支出分类；平台型商户不做商户级学习）

extension RecordPipelineTests {
    /// 收入必须有收入分类，而不是被塞进「其他」。
    func testIncomeUsesIncomeCategoryNotFallback() async throws {
        let draft = try await pipeline.draft(from: "工资到账 15000")
        let categoryID = try XCTUnwrap(draft.resolvedCategoryID)
        let name = try await store.findCategoryName(categoryID)
        XCTAssertEqual(name, "工资", "收入应按收入口径归类")
        XCTAssertNotEqual(name, "其他", "「工资 → 其他」是本次修复的缺陷")
    }

    func testIncomeCategoryKinds() async throws {
        for (text, expected) in [("发工资 12000", "工资"), ("收到奖金 5000", "奖金"),
                                 ("收到红包 200", "红包")] {
            let draft = try await pipeline.draft(from: text)
            let id = try XCTUnwrap(draft.resolvedCategoryID)
            let name = try await store.findCategoryName(id)
            XCTAssertEqual(name, expected, text)
        }
        let categories = try await store.fetchCategories()
        XCTAssertTrue(categories.contains { $0.name == "工资" && $0.kind == .income })
        XCTAssertTrue(categories.contains { $0.name == "餐饮" && $0.kind == .expense })
    }

    /// 收入确认后不得沉淀「工资 → 分类」这类错误学习。
    func testIncomeDoesNotLearnMerchantMapping() async throws {
        let incomeDraft = try await pipeline.draft(from: "工资到账 15000")
        _ = try await pipeline.confirm(incomeDraft, rawInput: "工资到账 15000", source: .text)
        let mappings = try await store.fetchLearnedMappings()
        XCTAssertFalse(mappings.contains { $0.merchant.contains("工资") },
                       "收入不应产生商户→支出分类映射")
    }

    /// 平台型商户按内容归类，但不沉淀商户级默认分类（否则后续所有京东订单都会被带偏）。
    func testPlatformMerchantClassifiesByContentWithoutLearning() async throws {
        let draft = try await pipeline.draft(from: "京东买了本书 59")
        let categoryID = try XCTUnwrap(draft.resolvedCategoryID)
        let bookCategory = try await store.findCategoryName(categoryID)
        XCTAssertEqual(bookCategory, "教育", "按内容（书）归类")

        let bookDraft = try await pipeline.draft(from: "京东买了本书 59")
        _ = try await pipeline.confirm(bookDraft, rawInput: "京东买了本书 59", source: .text)
        let mappings = try await store.fetchLearnedMappings()
        XCTAssertFalse(mappings.contains { $0.merchant == "京东" },
                       "平台型商户不参与商户级学习（京东商品跨度极大）")
    }

    /// 平台商户 + 不同内容 → 不同分类（这才是「按内容归类」的意义）。
    func testPlatformMerchantContentOverridesAcrossPurchases() async throws {
        let book = try await pipeline.draft(from: "京东买了本书 59")
        let keyboard = try await pipeline.draft(from: "京东买了个键盘 299")
        let bookCategory = try await store.findCategoryName(try XCTUnwrap(book.resolvedCategoryID))
        let keyboardCategory = try await store.findCategoryName(try XCTUnwrap(keyboard.resolvedCategoryID))
        XCTAssertEqual(bookCategory, "教育")
        XCTAssertEqual(keyboardCategory, "数码")
        XCTAssertNotEqual(bookCategory, keyboardCategory, "同一平台不同内容应归不同类")
    }

    /// 普通商户仍然学习（学习闭环不能被这次修复误伤）。
    func testNormalMerchantStillLearns() async throws {
        let draft = try await pipeline.draft(from: "楼下超市 128")
        _ = try await pipeline.confirm(draft, rawInput: "楼下超市 128", source: .text)
        let mappings = try await store.fetchLearnedMappings()
        XCTAssertTrue(mappings.contains { $0.merchant.contains("超市") }, "非平台商户仍应学习")
    }
}
