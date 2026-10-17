import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **学习的覆盖面**：哪些"用户的纠正"真的会被学到？（TDD，新规律）
///
/// ## 为什么这一组存在
///
/// 上一轮发现了一条规律：**新增功能会连带破坏既有路径**。顺着它往下问一层，是更根本的问题：
///
/// > 这个系统有 6 条写 `transactions` 的路径（记一笔 / 编辑 / 冲正 / 导入 / 重复计划 / 恢复），
/// > 但**只有 `RecordPipeline.confirm` 喂学习传感器**。
/// > 那么"在**已记的账**上改分类"到底会不会被学到？
///
/// 用户的原话是：*"手动调整之后，AI 就应该学习并记住"*——
/// 他说的"手动调整"**既包括确认卡上改，也包括事后在详情里改**。
/// 如果后者学不到，那么"我先随便记、回头再改"这条最自然的用法就白费了。
final class LearningCoverageTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
        pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            beneficiaries: store, learning: store,
            clock: FixedClock(base), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    private func confirm(_ text: String) async throws -> Transaction {
        let draft = try await pipeline.draft(from: text)
        return try await pipeline.confirm(draft, rawInput: text, source: .text)
    }

    /// **确认卡上改** → 学到（这一条本来就对，锁住它）。
    func testCorrectingOnTheConfirmationCardIsLearned() async throws {
        let target = try await store.ensureCategory(named: "母婴")
        var draft = try await pipeline.draft(from: "青桔折叠滑板车 3")
        draft.resolvedCategoryID = target.id
        _ = try await pipeline.confirm(draft, rawInput: "青桔折叠滑板车 3", source: .text)

        let learned = try await store.fetchLearnedClassKeywords()
        XCTAssertTrue(learned.contains { $0.keyword == "青桔折叠滑板车" && $0.category == "母婴" },
                      "确认时改的分类应当被学到：\(learned)")
    }

    /// **事后在详情里改分类** → 也必须学到。
    ///
    /// 这是"我先随便记、回头再改"这条最自然用法的全部依据。
    /// 不学到的话，用户会得出"我改了它却不记住"的结论——而那正是他最初抱怨的问题。
    func testCorrectingAfterTheFactThroughAmendIsAlsoLearned() async throws {
        let transaction = try await confirm("青桔折叠滑板车 3")
        let target = try await store.ensureCategory(named: "母婴")

        // 事后改分类（走编辑路径）
        let account = try await store.fetchAccounts()[0]
        _ = try await store.amend(
            transactionID: transaction.id,
            to: TransactionAmendment(
                type: .expense, amountMinor: 300, currency: .cny,
                accountID: account.id, categoryID: target.id,
                occurredAt: base, note: nil
            ),
            reason: "改分类", clock: FixedClock(base)
        )

        let learned = try await store.fetchLearnedClassKeywords()
        XCTAssertTrue(learned.contains { $0.keyword == "青桔折叠滑板车" && $0.category == "母婴" },
                      "事后改分类也必须被学到，否则'先记后改'这条用法白费：\(learned)")
    }

    /// 事后再说一遍同样的说法 → 应当已经自动对（学到生效）。
    func testAfterTheFactCorrectionAffectsTheNextUtterance() async throws {
        let transaction = try await confirm("阿米巴折叠车 3")
        let target = try await store.ensureCategory(named: "母婴")
        let account = try await store.fetchAccounts()[0]
        _ = try await store.amend(
            transactionID: transaction.id,
            to: TransactionAmendment(
                type: .expense, amountMinor: 300, currency: .cny,
                accountID: account.id, categoryID: target.id,
                occurredAt: base, note: nil
            ),
            reason: "改分类", clock: FixedClock(base)
        )

        let next = try await pipeline.draft(from: "阿米巴折叠车 5")
        // 按**名字**断言而不是 ID：`draft` 解析出的分类记录来自目录查询，
        // 与测试里 `ensureCategory` 拿到的可能是不同实例（ID 相同与否不影响"归对了"）。
        XCTAssertEqual(next.extraction.category, "母婴",
                       "下一次说同样的话应当自动归对（这才是'记住'）")
        XCTAssertEqual(next.matchedLearnedKeyword, "阿米巴折叠车",
                       "应当能看到是**哪个学到的词**起了作用（可解释）")
    }

    /// **改金额**也要留下观察（否则"金额老被改"这类规律永远挖不出来）。
    func testCorrectionLeavesALearningObservation() async throws {
        let transaction = try await confirm("瑞幸拿铁 15")
        // 装置检查：确认时应当已经记下一条观察（否则后面的"加一条"无从比较）
        let initialEvents = try await store.fetchLearningEvents(since: nil, limit: 10)
        XCTAssertEqual(initialEvents.count, 1)
        let account = try await store.fetchAccounts()[0]
        _ = try await store.amend(
            transactionID: transaction.id,
            to: TransactionAmendment(
                type: .expense, amountMinor: 5_100, currency: .cny,
                accountID: account.id, categoryID: transaction.categoryID,
                merchantID: transaction.merchantID,
                occurredAt: base, note: nil
            ),
            reason: "金额记错", clock: FixedClock(base)
        )

        let events = try await store.fetchLearningEvents(since: nil, limit: 100)
        XCTAssertGreaterThanOrEqual(events.count, 2,
                                    "记一笔 1 条 + 事后纠正 1 条 = 2 条观察（实际 \(events.count)）")
        XCTAssertTrue(events.contains { $0.correctedFields.contains("amount") },
                      "纠正金额要留下字段级观察：\(events.flatMap(\.correctedFields))")
    }

    /// **导入不该污染学习**：导入是"把数据搬过来"，不是 AI 的猜测。
    ///
    /// 若把导入也算成 AI 参与，那些"导出再导入"的自我纠正会喂进一堆噪声，
    /// 而它们与 AI 的能力毫无关系。
    func testImportDoesNotFeedTheLearningSensor() async throws {
        let csv = """
        id,type,amount,currency,occurred_at,merchant,category,note,source,financial_status,workflow_status,account,destination_account,raw_input,receipt_path
        11111111-1111-4111-8111-111111111111,expense,12.00,CNY,2026-10-01T12:00:00Z,咖啡,餐饮,,manual,active,confirmed,现金,,,
        """
        _ = try await CSVImporter.confirm(
            CSVImporter.preview(csv), ledger: store, merchants: store, categories: store
        )
        let events = try await store.fetchLearningEvents(since: nil, limit: 100)
        XCTAssertTrue(events.isEmpty, "导入不是 AI 的猜测，不该进学习传感器：\(events.count) 条")
    }
}

// MARK: - 每条写入路径都必须接上学习与归属

/// 上一轮发现"新增功能会连带破坏既有路径"。这一组把规律**变成可执行的检查**：
/// 每一条写交易的路径都必须同时具备 `learning` 与 `beneficiaries`，
/// 否则那条入口的账**永远不学习、也不认归属**——而用户不会知道是哪个入口的问题。
final class WritePathCoverageTests: XCTestCase {

    /// 走 `RecordPipeline` 的入口必须注入 `learning` 与 `beneficiaries`。
    ///
    /// 为什么用**源码静态检查**：这是个"组装"错误——每个入口各自 `RecordPipeline(...)`，
    /// 漏一个只是那条路径静默不学习（没有编译错、没有运行时错）。
    /// 等用户发现"我用 Siri 记的账它从来不学"时，已经过了很久。
    func testEveryPipelineConstructionInjectsLearningAndBeneficiaries() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // YuzhangDataTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // 仓库根
        let appRoot = root.appendingPathComponent("App/YuzhangApp")
        let files = try FileManager.default.contentsOfDirectory(at: appRoot, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }

        var checked = 0
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            guard source.contains("RecordPipeline(") else { continue }
            checked += 1
            // 只检查"真正构造 RecordPipeline"的地方（不是类型声明或注释）
            let constructions = source.components(separatedBy: "RecordPipeline(").dropFirst()
            for construction in constructions {
                let body = String(construction.prefix(600))
                XCTAssertTrue(body.contains("learning:"),
                              "\(file.lastPathComponent) 构造的 RecordPipeline 没有注入 `learning`——"
                                + "这条入口记的账**永远不会被学到**（静默）")
                XCTAssertTrue(body.contains("beneficiaries:"),
                              "\(file.lastPathComponent) 构造的 RecordPipeline 没有注入 `beneficiaries`——"
                                + "这条入口记的账不会认归属（静默）")
            }
        }
        XCTAssertGreaterThan(checked, 0, "没找到任何 RecordPipeline 构造点——检查逻辑可能失效了")
    }
}
