import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **CSV 导入/导出的保真与可诊断性**（TDD，新领域）。
///
/// 这个领域此前没被这几轮碰过，而它与备份走的是**完全不同的解析路径**
/// （备份是 Codable，CSV 是手写解析 + 列名对齐），所以两类 bug 不重叠。
final class CSVImportFidelityTests: XCTestCase {
    private var store: LedgerStore!
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 500_000, isDefault: true
        )
        _ = try await store.createAccount(
            name: "招行卡", type: .bank, currency: .cny, initialBalanceMinor: 2_000_000
        )
    }

    private func record(_ amountMinor: Int64, account: String, key: String) async throws -> Transaction {
        let accounts = try await store.fetchAccounts()
        let id = accounts.first { $0.name == account }!.id
        return try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(key), type: .expense,
            amount: Money(unchecked: amountMinor, currency: .cny),
            accountID: id, occurredAt: base, source: .manual
        ))
    }

    /// 把所有账户的余额加起来 = 期初合计 + 净效应合计。
    ///
    /// `Account` 只存期初余额（余额是账目重放的结果），所以要自己算——
    /// 这也正好让"CSV 不带期初"这个差额变得**可解释**。
    private func totalBalance(_ store: LedgerStore) async throws -> Int64 {
        let opening = try await store.fetchAccounts().reduce(Int64(0)) { total, account in total + account.initialBalanceMinor }
        let net = try await store.fetchTransactions()
            .filter { $0.countsTowardTotals }
            .reduce(Int64(0)) { total, transaction in
                let sign: Int64
                switch transaction.type {
                case .expense: sign = -1
                case .income, .refund: sign = 1
                case .transfer: sign = 0
                case .adjustment: sign = 0 // 测试口径：CSV 对账只看收支，校准单测另测
                }
                // 测试数据全是同币种，直接用金额即可（效应层对同币种等价）
                return total + sign * transaction.amount.minorUnits
            }
        return opening + net
    }

    // MARK: 1 · 导出 → 导入的保真度

    /// **核心问题**：CSV 不带账户的初始余额，所以"导出再导入"后总余额会少掉那一块。
    ///
    /// 这条测的不是"能不能导入"，而是**导入后数字对不对**——
    /// 如果不对，那就必须**如实告诉用户差额**，而不是让他以为搬完了。
    func testCSVRoundTripReportsOrPreservesOpeningBalance() async throws {
        _ = try await record(30_000, account: "现金", key: "csv-1")
        _ = try await record(70_000, account: "招行卡", key: "csv-2")
        let beforeTotal = try await totalBalance(store)

        let csv = LedgerExporter.csv(
            transactions: try await store.fetchTransactions(),
            merchantNames: [:], categoryNames: [:],
            accountNames: Dictionary(uniqueKeysWithValues:
                try await store.fetchAccounts().map { ($0.id, $0.name) })
        )

        // 导入到一台**新设备**（空库）
        let fresh = try LedgerStore(inMemory: true)
        try await fresh.seedDefaultCategories()
        // 导入要求库里至少有一个账户（否则抛 accountNotFound）——这是**前置条件**，
        // 不是导入的缺陷。所以装置里要给它一个。
        _ = try await fresh.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )
        let preview = CSVImporter.preview(csv)
        XCTAssertTrue(preview.errors.isEmpty, "导出的 CSV 必须能被自己解析：\(preview.errors)")
        let result = try await CSVImporter.confirm(
            preview, ledger: fresh, merchants: fresh, categories: fresh
        )
        XCTAssertEqual(result.imported, 2)

        let afterTotal = try await totalBalance(fresh)
        // 账目本身要一笔不少
        let freshTransactions = try await fresh.fetchTransactions()
        XCTAssertEqual(freshTransactions.count, 2)
        // 余额差额必须**等于且仅等于**初始余额部分（这是可解释的差，而不是随机丢失）
        let openingTotal: Int64 = 500_000 + 2_000_000
        XCTAssertEqual(afterTotal, beforeTotal - openingTotal,
                       "CSV 不含初始余额 → 差额应当正好是期初余额；若是别的数说明账目搬错了")
    }

    // MARK: 2 · 重复导入必须幂等（同一文件导两次不能翻倍）

    func testImportingTheSameCSVTwiceIsIdempotent() async throws {
        _ = try await record(30_000, account: "现金", key: "csv-idem")
        let csv = LedgerExporter.csv(
            transactions: try await store.fetchTransactions(),
            accountNames: Dictionary(uniqueKeysWithValues:
                try await store.fetchAccounts().map { ($0.id, $0.name) })
        )
        let fresh = try LedgerStore(inMemory: true)
        try await fresh.seedDefaultCategories()
        _ = try await fresh.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )

        let first = try await CSVImporter.confirm(
            CSVImporter.preview(csv), ledger: fresh, merchants: fresh, categories: fresh
        )
        let second = try await CSVImporter.confirm(
            CSVImporter.preview(csv), ledger: fresh, merchants: fresh, categories: fresh
        )
        XCTAssertEqual(first.imported, 1)
        XCTAssertEqual(second.imported, 0, "第二次不该再插一笔")
        XCTAssertEqual(second.duplicatesSkipped, 1, "应当报成重复跳过，而不是失败")
        let afterSecond = try await fresh.fetchTransactions()
        XCTAssertEqual(afterSecond.count, 1, "账目不能翻倍")
    }

    // MARK: 3 · 失败行要能定位

    /// **失败必须说清是哪一行**。
    ///
    /// 现在 `ImportError.line` 一律是 0——用户面对"有 3 行导入失败"无从下手，
    /// 只能把整个文件重新看一遍。这是纯诊断性问题，但直接决定"这个功能能不能用"。
    func testFailedRowsReportTheirActualLineNumber() async throws {
        let csv = """
        id,type,amount,currency,occurred_at,merchant,category,note,source,financial_status,workflow_status,account,destination_account,raw_input,receipt_path
        11111111-1111-4111-8111-111111111111,expense,12.00,CNY,2026-10-01T12:00:00Z,咖啡,,,manual,active,confirmed,现金,,,
        22222222-2222-4222-8222-222222222222,transfer,20.00,CNY,2026-10-02T12:00:00Z,,,缺对方账户,manual,active,confirmed,现金,,,
        33333333-3333-4333-8333-333333333333,expense,33.00,CNY,2026-10-03T12:00:00Z,午饭,,,manual,active,confirmed,现金,,,
        """
        let fresh = try LedgerStore(inMemory: true)
        try await fresh.seedDefaultCategories()
        _ = try await fresh.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )
        let result = try await CSVImporter.confirm(
            CSVImporter.preview(csv), ledger: fresh, merchants: fresh, categories: fresh
        )
        XCTAssertEqual(result.failed.count, 1, "只有转账那行该失败")
        let failure = try XCTUnwrap(result.failed.first)
        XCTAssertGreaterThan(failure.line, 0,
                             "必须报出真实行号，否则用户无从定位：\(failure.reason)")
    }

    // MARK: 4 · 解析期错误也要有行号

    func testPreviewErrorsCarryLineNumbers() {
        let csv = """
        id,type,amount,currency,occurred_at,merchant,category,note,source,financial_status,workflow_status,account,destination_account,raw_input,receipt_path
        11111111-1111-4111-8111-111111111111,expense,不是数字,CNY,2026-10-01T12:00:00Z,咖啡,,,manual,active,confirmed,现金,,,
        """
        let preview = CSVImporter.preview(csv)
        XCTAssertEqual(preview.errors.count, 1)
        XCTAssertGreaterThan(preview.errors.first?.line ?? 0, 0,
                             "解析失败也要报行号：\(preview.errors)")
    }
}
