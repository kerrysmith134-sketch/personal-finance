import XCTest
import Foundation
import YuzhangAI
import YuzhangData
import YuzhangDomain
import YuzhangFinance
import YuzhangShared
@testable import YuzhangProduct

/// A-25：用户在确认卡上明确选的「归属」，写入失败时**不能被静默吞掉**。
///
/// 修前 `confirm` 用 `try?` 包住归属写入，失败仍返回交易、调用方以为一切正常。
/// 归属是属性、记账是事实——两者必须分开报告：账记下了要说，归属没写上更要说。
final class ConfirmEnrichmentTests: XCTestCase {
    private var store: LedgerStore!
    private var api: FinancialAPI!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000, isDefault: true
        )
        let clock = FixedClock(ref)
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            // **必须传 store**：默认的 NoBeneficiaryDirectory 是空实现——
            // 漏传会让"写归属"静默变成 no-op，测试与生产都看不出来。
            beneficiaries: store,
            clock: clock, timeZone: tz
        )
        let agent = TransactionAgent(
            gateway: MockLLMGateway(), config: NLParserConfig(cloudThreshold: 0.99),
            onDeviceGateway: MockLLMGateway()
        )
        api = FinancialAPI(pipeline: pipeline, agent: agent, clock: clock, timeZone: tz)
    }

    /// 归属写入失败（标签在确认前被删掉）→ 账照记，但必须回报 `.failed`。
    func testBeneficiaryWriteFailureIsReportedNotSwallowed() async throws {
        let draft = try await api.draft(from: "买牛奶 35")
        // 模拟"确认卡打开着的时候那个标签已经被删了"：外键会拒绝这次归属写入
        let vanishedTagID = BeneficiaryTagID()

        let outcome = try await api.confirmDetailed(
            draft, rawInput: "买牛奶 35", source: .text,
            beneficiary: .assign(vanishedTagID)
        )

        // 账是事实：必须记下
        let stored = try await store.fetchTransaction(outcome.transaction.id)
        XCTAssertNotNil(stored, "归属失败不该影响记账本身")
        // 但归属失败必须被报告，而不是当作成功
        guard case .failed = outcome.enrichment else {
            return XCTFail("归属写入失败必须回报，实际 \(outcome.enrichment)")
        }
    }

    /// 归属写入成功 → `.applied`，且库里的归属确实是用户选的那个。
    func testBeneficiaryWriteSuccessIsReportedApplied() async throws {
        let tag = try await store.ensureBeneficiaryTag(named: "儿子")
        let draft = try await api.draft(from: "买牛奶 35")
        let outcome = try await api.confirmDetailed(
            draft, rawInput: "买牛奶 35", source: .text,
            beneficiary: .assign(tag.id)
        )
        XCTAssertEqual(outcome.enrichment, .applied)
        let stored = try await store.fetchTransaction(outcome.transaction.id)
        XCTAssertEqual(stored?.beneficiaryTagID, tag.id, "用户选的归属必须真的落库")
    }

    /// 没传归属 → `.notRequested`（不假装做过什么）。
    func testAutoBeneficiaryIsNotRequested() async throws {
        let draft = try await api.draft(from: "买牛奶 35")
        let outcome = try await api.confirmDetailed(draft, rawInput: "买牛奶 35", source: .text)
        XCTAssertEqual(outcome.enrichment, .notRequested)
    }
}
