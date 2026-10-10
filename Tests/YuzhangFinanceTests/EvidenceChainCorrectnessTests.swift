import XCTest
import Foundation
import YuzhangDomain
import YuzhangTrust
@testable import YuzhangFinance

/// 第 7 轮 TDD：**证据链必须真的是这条结论的证据**（INV-16）。
///
/// 发现的两个问题：
/// 1. `ground` 从调用方给的整份交易列表里取 `prefix(8)`，而该列表按 `occurred_at` **升序** →
///    "本月花了多少"的证据链列出的是**全账本最老的那 8 笔**（真实用户会看到几年前的账）；
/// 2. 算不算数（active+confirmed）的过滤在截断**之后**，于是链上会少于 8 条；
/// 3. 与账本无关的结论（贷款计算）也被塞进 8 笔交易当"证据"——假证据比没证据更糟。
final class EvidenceChainCorrectnessTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
    }

    private func tx(_ minor: Int64, daysAgo: Double, status: FinancialStatus = .active,
                    workflow: WorkflowStatus = .confirmed) -> Transaction {
        var t = Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: minor, currency: cny),
            occurredAt: now.addingTimeInterval(-daysAgo * 86_400), source: .manual
        )
        t.financialStatus = status
        t.workflowStatus = workflow
        return t
    }

    private func answer(_ intent: AskIntent, headline: String = "本月已支出 ¥100") -> FinancialAnswer {
        FinancialAnswer(
            intent: intent, headline: headline,
            keyMetrics: [AskMetric(label: "本月支出", valueMinor: 10_000, currency: cny)],
            evidence: [], calculations: ["按分类汇总本月支出"], caveats: []
        )
    }

    /// 证据只能来自**结论对应的那段账本**：几年前的账不能当本月的证据。
    func testEvidenceIsScopedToTheClaimPeriod() {
        let ancient = tx(999_900, daysAgo: 800)
        let thisMonth = tx(3_500, daysAgo: 2)
        let grounded = AnswerGrounding.ground(
            answer(.howMuchSpent), ledgerVersion: 7,
            transactions: [ancient, thisMonth], reference: now, calendar: calendar
        )
        let ids = grounded.chain.nodes.filter { $0.type == .transaction }.map(\.sourceID)
        XCTAssertTrue(ids.contains(thisMonth.id.rawValue.uuidString), "本月的账必须在链上")
        XCTAssertFalse(ids.contains(ancient.id.rawValue.uuidString),
                       "800 天前的账不该出现在「本月」的证据里")
    }

    /// 先筛再截断：链上永远是 8 笔"算数的"（此前会少于 8，因为截断后才过滤）。
    func testFiltersBeforeTruncatingSoChainIsFull() {
        var transactions: [Transaction] = []
        // 最老的 6 笔是已删除/未确认（不算数），后面 20 笔才算数
        for index in 0..<6 { transactions.append(tx(1_000, daysAgo: Double(40 - index), status: .deleted)) }
        for index in 0..<20 { transactions.append(tx(1_000 + Int64(index), daysAgo: Double(10 - index / 2))) }

        let grounded = AnswerGrounding.ground(
            answer(.howMuchSpent), ledgerVersion: 3, transactions: transactions,
            reference: now, calendar: calendar
        )
        let facts = grounded.chain.nodes.filter { $0.type == .transaction }
        XCTAssertEqual(facts.count, 8, "先筛后截断，链上应该是满的 8 条")
        XCTAssertTrue(facts.allSatisfy { $0.authority == .ledger })
    }

    /// 与账本无关的结论不该带交易节点（贷款计算的证据是计算本身）。
    func testNonLedgerClaimHasNoTransactionNodes() {
        let grounded = AnswerGrounding.ground(
            answer(.unknown, headline: "月供约 ¥7,138"), ledgerVersion: 3,
            transactions: [tx(3_500, daysAgo: 1)], reference: now, calendar: calendar
        )
        XCTAssertTrue(grounded.chain.nodes.filter { $0.type == .transaction }.isEmpty,
                      "贷款计算与用户账本无关，不该拿交易当证据")
        XCTAssertFalse(grounded.chain.nodes.isEmpty, "但必须仍有计算口径这条证据")
        XCTAssertEqual(grounded.coverage, 1.0)
    }

    /// INV-16：链上每条交易节点都必须能在账本里找到对应交易（≤3 次点击回到原始交易）。
    func testEveryTransactionNodeResolvesToARealTransaction() {
        let transactions = (0..<12).map { tx(1_000 + Int64($0) * 100, daysAgo: Double($0)) }
        let grounded = AnswerGrounding.ground(
            answer(.howMuchSpent), ledgerVersion: 5, transactions: transactions,
            reference: now, calendar: calendar
        )
        let ids = Set(transactions.map { $0.id.rawValue.uuidString })
        for node in grounded.chain.nodes where node.type == .transaction {
            XCTAssertTrue(ids.contains(node.sourceID), "链上的交易节点必须能指回真实交易：\(node.sourceID)")
        }
    }

    /// 链上必须带版本（否则同一条结论在账本变化后无法复现）。
    func testEveryNodeCarriesLedgerVersion() {
        let grounded = AnswerGrounding.ground(
            answer(.netFlow), ledgerVersion: 42, transactions: [tx(3_500, daysAgo: 1)],
            reference: now, calendar: calendar
        )
        for node in grounded.chain.nodes {
            XCTAssertEqual(node.ledgerVersion, 42, "证据必须指向版本：\(node.label)")
        }
    }
}
