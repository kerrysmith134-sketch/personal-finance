import XCTest
import YuzhangFinance
@testable import YuzhangDomain
@testable import YuzhangShared
@testable import YuzhangData

/// 第 31 轮 TDD：**新装用户先用 Siri 记账**（App 从未运行过）。
///
/// 缺陷来源：App 首次启动会预置分类 + 建一个"现金"账户，而 Siri 的管线**不做**这件事。
/// 于是"用语账记一笔 咖啡 35"在首次使用时必然失败，用户还会被告知
/// "去「我的」里加一个账户"——那是 App 里的操作，Siri 入口不该有这种死路。
final class SiriFirstUseTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    /// 重现缺陷：干净库里没有账户 → 记账失败（这条钉住"为什么必须初始化"）。
    func testRecordingFailsOnAnEmptyLedgerWithoutAccounts() async throws {
        let store = try LedgerStore(inMemory: true)          // 空库：没有分类、没有账户
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store, clock: FixedClock(ref)
        )
        let draft = try await pipeline.draft(from: "咖啡 35")
        do {
            _ = try await pipeline.confirm(draft, rawInput: "咖啡 35", source: .siri)
            XCTFail("没有账户时不该成功——这正是需要 initialise 的原因")
        } catch let error as RecordPipelineError {
            XCTAssertEqual(error, .missingAccount)
        }
    }

    /// Siri 的初始化（预置分类 + 默认现金账户）之后，第一次说话就能记账。
    func testRecordingSucceedsAfterSiriReadiness() async throws {
        let store = try LedgerStore(inMemory: true)
        // 与 AppServices.ensureReady() 完全相同的两步
        try await store.seedDefaultCategories()
        let empty = try await store.fetchAccounts()
        XCTAssertTrue(empty.isEmpty)
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true)

        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store, clock: FixedClock(ref)
        )
        let draft = try await pipeline.draft(from: "咖啡 35")
        let recorded = try await pipeline.confirm(draft, rawInput: "咖啡 35", source: .siri)
        XCTAssertEqual(recorded.amount.minorUnits, 3_500)
        XCTAssertEqual(recorded.source, .siri, "来源要如实标注（用户能看出这笔是 Siri 记的）")

        // 分类也要能落到**预置分类**上（而不是一律兜底「其他」）——
        // 这正是"先初始化"的另一半价值：没有预置分类时关键词映射无处可落。
        let coffee = try await store.findCategory(named: "咖啡饮品")
        XCTAssertEqual(recorded.categoryID, coffee?.id, "咖啡应归到预置的「咖啡饮品」")
        let fallback = try await store.findCategory(named: CategoryFallback.name)
        XCTAssertNotEqual(recorded.categoryID, fallback?.id, "不该落到兜底分类")
    }

    /// 初始化是幂等的：重复调用不会造出第二个默认账户。
    func testReadinessIsIdempotent() async throws {
        let store = try LedgerStore(inMemory: true)
        for _ in 0..<3 {
            try await store.seedDefaultCategories()
            if try await store.fetchAccounts().isEmpty {
                _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true)
            }
        }
        let accounts = try await store.fetchAccounts()
        XCTAssertEqual(accounts.count, 1, "重复初始化不该造出多个账户：\(accounts.map { $0.name })")
        XCTAssertEqual(accounts.filter { $0.isDefault }.count, 1, "默认账户只能有一个")
    }
}
