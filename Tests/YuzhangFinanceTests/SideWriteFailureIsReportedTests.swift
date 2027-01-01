import XCTest
import YuzhangDomain
import YuzhangShared
import YuzhangData
import YuzhangFinance

/// 审计特别要求：「所有写操作都必须有明确结果」——用户话里带的附加意图
/// （"要报销" / "给儿子买的"）写失败时，不能静默变成"没这回事"。
///
/// 修前：`try? await beneficiaries.setBeneficiary(...)`——账记下了，归属丢了，界面说"已记"。
/// 修后：抛 `sideWriteFailed`，文案如实说"账已经记下了，但归属没存上，再试一次（不会重复记账）"。
/// 幂等键保证重试不重复入账。
final class SideWriteFailureIsReportedTests: XCTestCase {
    private var store: LedgerStore!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    /// 可切换"坏掉"的身份目录。
    private final class FlakyBeneficiaries: BeneficiaryDirectory, @unchecked Sendable {
        var broken = false
        var writes = 0
        func fetchBeneficiaryTags() async throws -> [BeneficiaryTag] {
            if broken { throw LedgerError.unknownTransaction(UUID()) }
            return []
        }
        func ensureBeneficiaryTag(named: String) async throws -> BeneficiaryTag {
            if broken { throw LedgerError.unknownTransaction(UUID()) }
            return BeneficiaryTag(id: BeneficiaryTagID(), name: named)
        }
        func setBeneficiary(transactionID: TransactionID, tagID: BeneficiaryTagID?) async throws {
            if broken { throw LedgerError.unknownTransaction(UUID()) }
            writes += 1
        }
    }

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000, isDefault: true)
    }

    // 第 121 轮：归属写失败 → 抛 sideWriteFailed（不是静默"已记"），且账**已经**记下。
    func testBeneficiaryWriteFailureIsReportedAndTransactionExists() async throws {
        let beneficiaries = FlakyBeneficiaries(); beneficiaries.broken = true
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store, beneficiaries: beneficiaries,
            clock: FixedClock(ref), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let draft = try await pipeline.draft(from: "给儿子买书 68")
        do {
            _ = try await pipeline.confirm(draft, rawInput: "给儿子买书 68", source: .text)
            XCTFail("归属写失败必须报出来")
        } catch let error as RecordPipelineError {
            guard case .sideWriteFailed(let what) = error else {
                return XCTFail("应是 sideWriteFailed，实际：\(error)")
            }
            XCTAssertTrue(what.contains("归属"), what)
        }
        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(transactions.count, 1, "账已经记下了（这是事实，文案要如实说）")
        XCTAssertNil(transactions.first?.beneficiaryTagID, "归属没存上，交易上为空")
    }

    // 第 122 轮：重试（目录恢复）→ 同一句话再确认：归属补上，**不重复入账**（幂等键）。
    func testRetryAfterFailureAttachesBeneficiaryWithoutDuplicate() async throws {
        let beneficiaries = FlakyBeneficiaries()
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store, beneficiaries: beneficiaries,
            clock: FixedClock(ref), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let draft = try await pipeline.draft(from: "给女儿买玩具 199")
        beneficiaries.broken = true
        do {
            _ = try await pipeline.confirm(draft, rawInput: "给女儿买玩具 199", source: .text)
            XCTFail("应当失败")
        } catch { /* 预期 */ }
        beneficiaries.broken = false
        let retried = try await pipeline.confirm(draft, rawInput: "给女儿买玩具 199", source: .text)
        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(transactions.count, 1, "重试不能重复记账")
        XCTAssertEqual(beneficiaries.writes, 1, "重试时归属写了一次")
        _ = retried
    }

    // 第 123 轮：没带身份意图的句子不受影响（正常路径零扰动）。
    func testPlainExpenseIsUnaffected() async throws {
        let beneficiaries = FlakyBeneficiaries(); beneficiaries.broken = true
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store, beneficiaries: beneficiaries,
            clock: FixedClock(ref), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let draft = try await pipeline.draft(from: "午饭 35")
        let transaction = try await pipeline.confirm(draft, rawInput: "午饭 35", source: .text)
        XCTAssertEqual(transaction.amount.minorUnits, 3_500)
    }
}
