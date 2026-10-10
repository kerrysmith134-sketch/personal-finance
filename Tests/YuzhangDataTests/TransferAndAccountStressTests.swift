import XCTest
import YuzhangDomain
import YuzhangFinance
import YuzhangShared
@testable import YuzhangData

/// 转账与账户解析的端到端压力测试：**parse → draft → confirm → 读回**。
///
/// 为什么单列一组：转账这条链路会自动**创建占位账户**（「转给妈妈」→ 建「外部·妈妈」），
/// 还会碰到账户线索匹配（「用招行卡」）。这类"自动改数据"的行为最需要断言，
/// 也最容易出"看起来对但账对不上"的问题。
final class TransferAndAccountStressTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!
    private let fx = CachedFXProvider()
    private let reference = Date(timeIntervalSince1970: 1_760_000_000)   // 2025-10-13 前后，固定即可

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        pipeline = RecordPipeline(
            ledger: store,
            merchants: store,
            categories: store,
            clock: FixedClock(reference),
            timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            fx: fx
        )
        _ = try await store.ensureAccount(name: "现金", type: .cash, currency: .cny)
        // 注入一条汇率：外币记账需要写入时快照（生产是 frankfurter.app，
        // 测试里不能依赖网络，否则用例会随网络状况飘）。
        fx.prime(Decimal(string: "7.2")!, from: CurrencyCode(unchecked: "USD"), to: .cny)
    }

    private func draftAndConfirm(_ input: String) async throws -> Transaction {
        let draft = try await pipeline.draft(from: input)
        return try await pipeline.confirm(draft, rawInput: input, source: .text)
    }

    // MARK: - 转账对方账户

    /// 「转给妈妈 2000」：转账 + 自动建「外部·妈妈」占位账户，且不影响收支。
    func testTransferCreatesPlaceholderDestinationAccount() async throws {
        let transaction = try await draftAndConfirm("转给妈妈 2000")
        XCTAssertEqual(transaction.type, .transfer)
        XCTAssertEqual(transaction.amount.minorUnits, 200_000)
        XCTAssertNotNil(transaction.destinationAccountID, "转账必须有对方账户，否则双边金额对不上")

        let accounts = try await store.fetchAccounts()
        let destination = accounts.first { $0.id == transaction.destinationAccountID }
        XCTAssertNotNil(destination)
        XCTAssertTrue(destination?.name.contains("妈妈") == true, "占位账户应带对方名字，实际：\(destination?.name ?? "nil")")

        // 转账不该影响收支统计
        let flow = CashflowEngine.cashflow(
            transactions: [transaction],
            period: DateInterval(start: reference.addingTimeInterval(-86_400), duration: 3 * 86_400),
            currency: .cny
        )
        XCTAssertEqual(flow.expenseMinor, 0)
        XCTAssertEqual(flow.incomeMinor, 0)
    }

    /// 同一个对方转账两次，不能建出两个占位账户（否则账户列表会被撑爆）。
    func testRepeatedTransferToSamePersonReusesAccount() async throws {
        _ = try await draftAndConfirm("转给妈妈 2000")
        _ = try await draftAndConfirm("转给妈妈 500")
        let accounts = try await store.fetchAccounts()
        let placeholders = accounts.filter { $0.name.contains("妈妈") }
        XCTAssertEqual(placeholders.count, 1, "同一对方应复用占位账户，实际建了 \(placeholders.count) 个")
    }

    /// 「还信用卡 3200」是转账（钱从储蓄卡挪到信用卡），不是支出。
    func testCreditCardRepaymentIsTransferNotExpense() async throws {
        let transaction = try await draftAndConfirm("还信用卡 3200")
        XCTAssertEqual(transaction.type, .transfer, "还信用卡是账户间腾挪，不是消费")
        XCTAssertEqual(transaction.amount.minorUnits, 320_000)
        XCTAssertNil(transaction.categoryID, "转账不该带支出分类")
    }

    /// 转账不能带支出分类（带了就会被列成「其他」，还会污染分类选择器）。
    func testTransferNeverCarriesExpenseCategory() async throws {
        for input in ["转给妈妈 2000"] {
            let transaction = try await draftAndConfirm(input)
            XCTAssertEqual(transaction.type, .transfer, "\(input) 应为转账")
            XCTAssertNil(transaction.categoryID, "\(input)：转账不该有分类，实际 \(transaction.categoryID.map { $0.rawValue.uuidString } ?? "nil")")
        }
    }

    /// 「取现」的语义是"从非现金账户取出现金"：来源应自动落到非现金账户上，
    /// 而不是变成"现金转现金"（那样会被校验挡下、记账失败）。
    func testCashWithdrawalPullsFromNonCashAccount() async throws {
        let bank = try await store.ensureAccount(name: "招商银行", type: .bank, currency: .cny)
        let cash = try await store.fetchAccounts().first { $0.type == .cash }
        let transaction = try await draftAndConfirm("取现 500")
        XCTAssertEqual(transaction.type, .transfer)
        XCTAssertEqual(transaction.accountID, bank.id, "取现应从银行账户出")
        XCTAssertEqual(transaction.destinationAccountID, cash?.id, "取现的对方是现金账户")
    }

    /// 只有现金账户时「取现」无法成立（没有可取的来源）——
    /// 此时**报错**比悄悄改资金来源安全，错误要能让用户看懂。
    func testCashWithdrawalWithoutNonCashAccountFailsLoudly() async throws {
        do {
            _ = try await draftAndConfirm("取现 500")
            XCTFail("只有现金账户时取现不该成功")
        } catch {
            // 明确失败即可（App 会把错误文案展示给用户）
            XCTAssertFalse(String(describing: error).isEmpty)
        }
    }

    // MARK: - 账户线索

    /// 账户线索命中时用该账户，而不是默认账户。
    func testAccountHintIsHonoured() async throws {
        let bank = try await store.ensureAccount(name: "招商银行", type: .bank, currency: .cny)
        try await store.setDefaultAccount(bank.id)
        let transaction = try await draftAndConfirm("用招行卡加油 300")
        XCTAssertEqual(transaction.accountID, bank.id, "「招行」应命中「招商银行」账户")
    }

    /// 显式币种要保留原币种（跨境交易）。
    func testExplicitCurrencyIsPreserved() async throws {
        let transaction = try await draftAndConfirm("买咖啡 5 美元")
        XCTAssertEqual(transaction.amount.currency.rawValue, "USD")
        XCTAssertEqual(transaction.amount.minorUnits, 500)
    }

    // MARK: - 幂等

    /// 同一句话在同一天重复确认只入一笔（幂等键 = 原始输入 + 参考日）。
    func testSameInputSameDayIsIdempotent() async throws {
        let first = try await draftAndConfirm("午饭 25")
        let second = try await draftAndConfirm("午饭 25")
        XCTAssertEqual(first.id, second.id, "同一句话重复确认应命中幂等，不产生第二笔")
        let all = try await store.fetchTransactions()
        XCTAssertEqual(all.count, 1)
    }

    /// 原始输入要落库（追溯用）。
    func testRawInputIsPersistedForEverySource() async throws {
        let transaction = try await draftAndConfirm("打车 23")
        XCTAssertEqual(transaction.rawInput, "打车 23")
    }
}
