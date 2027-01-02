import SwiftUI
import XCTest
import YuzhangDomain
@testable import YuzhangProduct

/// TDD 加固轮（第 253–265 轮）：Product 层新模型（首页仲裁 / 意图路由 / 账本时间线 / 图标目录 / 动效）。
final class ProductUXRoundTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private let cny = CurrencyCode.cny

    // 第 253 轮：收件箱预算对负数 / Int.min 不得溢出，夹到 0。
    func testR253InboxBudgetClampsNegatives() {
        let extreme = HomeCommandCenter.inboxBudget(primaryCount: Int.min, secondaryCount: Int.min)
        XCTAssertEqual(extreme.primary, 0)
        XCTAssertEqual(extreme.secondary, 0)
        XCTAssertEqual(extreme.hidden, 0, "负数不能溢出成巨大 hidden")
        XCTAssertEqual(HomeCommandCenter.inboxBudget(primaryCount: -3, secondaryCount: -1).hidden, 0)
    }

    // 第 254 轮（性质）：任意输入组合下，区块顺序恒为文档顺序、不重复、今日简报永远第一。
    func testR254SectionOrderInvariantAcrossAllCombinations() {
        let canonical: [HomeSection] = [.todayBrief, .verifiedOutcome, .decisionInbox, .watchlist, .safeToSpend, .recentActivity]
        for mask in 0..<64 {
            let input = HomeCommandCenterInput(
                hasBootstrapFailure: mask & 1 != 0, hasReview: mask & 2 != 0, hasPendingDecision: mask & 4 != 0,
                hasVerifiedOutcome: mask & 8 != 0, hasTodayItems: mask & 16 != 0, hasWatchItems: mask & 32 != 0,
                hasSafeToSpend: true, hasRecentActivity: true, isLedgerIncomplete: false
            )
            let sections = HomeCommandCenter.sections(for: input)
            XCTAssertEqual(sections.first, .todayBrief)
            XCTAssertEqual(sections.count, Set(sections).count, "不能重复")
            let indices = sections.compactMap { canonical.firstIndex(of: $0) }
            XCTAssertEqual(indices, indices.sorted(), "顺序必须与设计文档一致：\(sections)")
        }
    }

    // 第 255 轮：显式记账动词优先于「帮我」——「帮我记一笔午饭 30」是记账（tell），不是委托。
    func testR255RecordVerbBeatsDelegateMarker() {
        XCTAssertEqual(GlobalAssistantRouter.intent(for: "帮我记一笔午饭 30"), .tell)
        XCTAssertEqual(GlobalAssistantRouter.intent(for: "帮我记一下今天打车 26"), .tell)
        XCTAssertEqual(GlobalAssistantRouter.intent(for: "帮我把餐饮预算调到 2000"), .delegate, "没有记账动词仍是委托")
        XCTAssertEqual(GlobalAssistantRouter.intent(for: "帮我取消 iCloud 订阅"), .delegate)
    }

    // 第 256 轮：英文疑问句 → ask（之前只认中文疑问词，英文问句带数字会被误判成记账）。
    func testR256EnglishQuestionsRouteToAsk() {
        XCTAssertEqual(GlobalAssistantRouter.intent(for: "coffee 35"), .tell)
        XCTAssertEqual(GlobalAssistantRouter.intent(for: "why did I spend 35 on coffee"), .ask)
        XCTAssertEqual(GlobalAssistantRouter.intent(for: "how much can I spend this month"), .ask)
        XCTAssertEqual(GlobalAssistantRouter.intent(for: "should I buy a 300 usd keyboard"), .ask)
    }

    // 第 257 轮：时间线同一时间戳的排序必须确定（按 id 稳定）；重复调用结果一致。
    func testR257TimelineOrderIsDeterministicOnTies() {
        let date = calendar.date(from: DateComponents(year: 2026, month: 10, day: 2, hour: 12))!
        let idA = TransactionID(UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!)
        let idB = TransactionID(UUID(uuidString: "00000000-0000-0000-0000-0000000000BB")!)
        let a = Transaction(id: idA, accountID: AccountID(), type: .expense, amount: Money(unchecked: 100, currency: cny), occurredAt: date, source: .manual)
        let b = Transaction(id: idB, accountID: AccountID(), type: .expense, amount: Money(unchecked: 200, currency: cny), occurredAt: date, source: .manual)
        let first = LedgerEventTimelineBuilder.days(transactions: [a, b], currency: cny, calendar: calendar)
        let second = LedgerEventTimelineBuilder.days(transactions: [b, a], currency: cny, calendar: calendar)
        XCTAssertEqual(first[0].rows.map(\.transaction.id), second[0].rows.map(\.transaction.id), "输入顺序不同，输出必须一致")
        XCTAssertEqual(first[0].rows.map(\.transaction.id), [idA, idB], "同一时间按 id 升序")
    }

    // 第 258 轮：外币有写入时快照（effectAmountMinor）才计入当日净额；无快照排除（Fail Closed）。
    func testR258TimelineNetUsesForeignSnapshotOnly() {
        let date = calendar.date(from: DateComponents(year: 2026, month: 10, day: 2, hour: 12))!
        let withSnapshot = Transaction(
            accountID: AccountID(), type: .expense, amount: Money(unchecked: 1_200, currency: .jpy),
            occurredAt: date, source: .manual, effectAmountMinor: 6_200, effectCurrency: cny
        )
        let withoutSnapshot = Transaction(
            accountID: AccountID(), type: .expense, amount: Money(unchecked: 9_999, currency: .jpy),
            occurredAt: date, source: .manual
        )
        let days = LedgerEventTimelineBuilder.days(transactions: [withSnapshot, withoutSnapshot], currency: cny, calendar: calendar)
        XCTAssertEqual(days[0].netMinor, -6_200, "有快照折算 62.00 元；无快照不猜")
        XCTAssertEqual(days[0].rows.count, 2, "两笔都出现在时间线（可见即可审计）")
    }

    // 第 259 轮：商户名与分类同名时，次行不重复显示同一词。
    func testR259SecondaryDoesNotRepeatPrimary() {
        let category = CategoryRecord(name: "餐饮")
        let merchant = MerchantID()
        let date = calendar.date(from: DateComponents(year: 2026, month: 10, day: 2, hour: 12))!
        let tx = Transaction(accountID: AccountID(), type: .expense, amount: Money(unchecked: 100, currency: cny),
                             occurredAt: date, merchantID: merchant, categoryID: category.id, source: .manual)
        let row = LedgerEventTimelineBuilder.row(
            for: tx, categoryNames: [category.id: "餐饮"], merchantNames: [merchant: "餐饮"]
        )
        XCTAssertEqual(row.primary, "餐饮")
        XCTAssertEqual(row.secondary, "支出")
    }

    // 第 260 轮：语义图标的 symbol 必须互不相同（退款与撤销曾共用同一符号）。
    func testR260SemanticIconSymbolsAreUnique() {
        var seen: [String: String] = [:]
        for name in YZIconName.allCases {
            if let other = seen[name.symbol] {
                XCTFail("\(name.rawValue) 与 \(other) 共用了符号 \(name.symbol)")
            }
            seen[name.symbol] = name.rawValue
        }
        XCTAssertEqual(YZIconName.refund.symbol, "arrow.uturn.backward.circle")
        XCTAssertEqual(YZIconName.undo.symbol, "arrow.uturn.backward")
    }

    // 第 261 轮：Reduce Motion 开关——开则 nil（不动画），关则给回原动画。
    func testR261ReduceMotionRespectsSwitch() {
        XCTAssertNil(YZMotion.respectingReduceMotion(true))
        XCTAssertNil(YZMotion.respectingReduceMotion(true, .snappy(duration: 0.14)))
        XCTAssertNotNil(YZMotion.respectingReduceMotion(false))
        XCTAssertNotNil(YZMotion.respectingReduceMotion(false, .snappy(duration: 0.14)))
    }

    // 第 262 轮：Trust Center 分组拼接等于全部入口（不重不漏），且组头说明与标题齐全。
    func testR262TrustCenterGroupsPartitionAllSections() {
        let ordered = TrustCenterLayout.orderedGroups.flatMap { TrustCenterLayout.sections(in: $0) }
        XCTAssertEqual(ordered.count, TrustCenterSectionID.allCases.count)
        XCTAssertEqual(Set(ordered), Set(TrustCenterSectionID.allCases))
        for group in TrustCenterGroup.allCases {
            XCTAssertFalse(group.title.isEmpty)
            XCTAssertFalse(group.caption.isEmpty)
        }
    }
}
