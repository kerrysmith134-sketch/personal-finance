import XCTest
import Foundation
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangProduct

/// UX 重构（docs/47 §5）：账本 = Financial Record（事件时间线）。
/// 锁住：类型语义齐全、商户优先/类别次级、按天新→旧分组、当日净额口径（转账/校准/更正不算）。
final class LedgerEventTimelineTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private let cny = CurrencyCode.cny
    private let dining = CategoryRecord(name: "餐饮")
    private let coffeeMerchant = MerchantID()

    private func at(day: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour))!
    }
    private func tx(
        _ type: TransactionType, _ minor: Int64, day: Int, hour: Int = 12,
        category: CategoryRecord? = nil, merchant: MerchantID? = nil,
        status: FinancialStatus = .active
    ) -> Transaction {
        Transaction(
            accountID: AccountID(), type: type, amount: Money(unchecked: minor, currency: cny),
            occurredAt: at(day: day, hour: hour), merchantID: merchant, categoryID: category?.id,
            source: .manual, financialStatus: status
        )
    }

    // 第 229 轮：五种事件类型都有明确语义（文案 / 图标 / 语义等级），且只有收支类进现金流。
    func testEventKindsCarryExplicitSemantics() {
        XCTAssertEqual(LedgerEventKind.allCases.map(\.title), ["收入", "支出", "转账", "退款", "余额校准"])
        let icons = LedgerEventKind.allCases.map(\.icon)
        XCTAssertEqual(icons.count, Set(icons.map(\.rawValue)).count, "五种事件类型的图标互不相同")
        for kind in LedgerEventKind.allCases {
            XCTAssertEqual(LedgerEventKind(kind.type), kind, "TransactionType ↔ kind 互为逆映射")
        }
        XCTAssertTrue(LedgerEventKind.income.countsTowardCashflow)
        XCTAssertTrue(LedgerEventKind.expense.countsTowardCashflow)
        XCTAssertTrue(LedgerEventKind.refund.countsTowardCashflow)
        XCTAssertFalse(LedgerEventKind.transfer.countsTowardCashflow, "转账中性")
        XCTAssertFalse(LedgerEventKind.adjustment.countsTowardCashflow, "余额校准不算收支")
    }

    // 第 230 轮：商家优先、类别次级；没有商户时用类别名当主行；更正过的记录带标记。
    func testRowsPreferMerchantThenCategory() {
        let names = [dining.id: "餐饮"]
        let merchantNames = [coffeeMerchant: "瑞幸咖啡"]
        let withMerchant = LedgerEventTimelineBuilder.row(
            for: tx(.expense, 1_800, day: 1, category: dining, merchant: coffeeMerchant),
            categoryNames: names, merchantNames: merchantNames
        )
        XCTAssertEqual(withMerchant.primary, "瑞幸咖啡", "商户优先")
        XCTAssertEqual(withMerchant.secondary, "餐饮 · 支出", "类别次级")
        XCTAssertEqual(withMerchant.amountText, "−¥18", "复用统一金额口径")
        XCTAssertFalse(withMerchant.isCorrected)

        let noMerchant = LedgerEventTimelineBuilder.row(
            for: tx(.expense, 1_200, day: 2, category: dining),
            categoryNames: names, merchantNames: merchantNames
        )
        XCTAssertEqual(noMerchant.primary, "餐饮")
        XCTAssertEqual(noMerchant.secondary, "支出", "主行已是类别，次行只留类型")

        let corrected = LedgerEventTimelineBuilder.row(
            for: tx(.expense, 500, day: 3, category: dining, merchant: coffeeMerchant, status: .reversed),
            categoryNames: names, merchantNames: merchantNames
        )
        XCTAssertTrue(corrected.isCorrected, "被更正的记录仍可见但必须标出来")
    }

    // 第 231 轮：按天分组（新→旧），天内新→旧；当日净额 = 收入 + 退款 − 支出（转账/校准/更正不算）。
    func testDaysGroupNewestFirstAndNetExcludesNeutralKinds() {
        let txs = [
            tx(.expense, 1_000, day: 1, hour: 9),
            tx(.income, 50_000, day: 2, hour: 9),
            tx(.expense, 2_000, day: 2, hour: 10),
            tx(.refund, 500, day: 2, hour: 11),
            tx(.transfer, 9_999, day: 2, hour: 12),
            tx(.adjustment, 7_777, day: 2, hour: 13),
            tx(.expense, 3_000, day: 2, hour: 14, status: .deleted),
        ]
        let days = LedgerEventTimelineBuilder.days(
            transactions: txs, categoryNames: [:], merchantNames: [:], currency: cny, calendar: calendar
        )
        XCTAssertEqual(days.count, 2)
        XCTAssertEqual(calendar.component(.day, from: days[0].day), 2, "新的一天在前")
        XCTAssertEqual(calendar.component(.day, from: days[1].day), 1)
        XCTAssertEqual(days[0].rows.map(\.transaction.occurredAt), days[0].rows.map(\.transaction.occurredAt).sorted(by: >), "天内新→旧")
        // 60,000... no: 50_000 + 500 − 2_000 = 48_500（转账/校准/已删除不计）
        XCTAssertEqual(days[0].netMinor, 48_500)
        XCTAssertEqual(days[1].netMinor, -1_000)
        XCTAssertTrue(days[0].rows.contains { $0.isCorrected }, "被删除的记录仍出现在时间线（可审计）")
    }

    // 第 232 轮：空输入返回空（不造空日）。
    func testEmptyInputYieldsNoDays() {
        XCTAssertEqual(LedgerEventTimelineBuilder.days(transactions: [], calendar: calendar), [])
    }
}
