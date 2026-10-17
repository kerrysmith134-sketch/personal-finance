import XCTest
import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangProduct

/// **重复计划物化**（TDD）：到期期次 → 待确认草稿。
///
/// 这段此前在 `AppModel` 里、测不到，而它历史上出过两个真问题：
/// 归属静默丢失、期次记录失败被忽略导致"反复出现"。
final class RecurringMaterializationTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func plan(
        id: RecurringPlanID = RecurringPlanID(), name: String = "儿子学费",
        amountMinor: Int64 = 480_000, beneficiary: BeneficiaryTagID? = nil,
        cadence: RecurrenceCadence = .monthly(day: 1)
    ) -> RecurringPlan {
        RecurringPlan(
            id: id, name: name, amountMinor: amountMinor, currency: .cny,
            categoryID: CategoryID(), accountID: AccountID(),
            cadence: cadence, nextDueAt: base, createdAt: base, beneficiaryTagID: beneficiary
        )
    }

    private func occurrence(
        plan: RecurringPlan, dueDate: Date? = nil, periodKey: String = "k1"
    ) -> RecurringOccurrence {
        RecurringOccurrence(
            planID: plan.id, name: plan.name, amountMinor: plan.amountMinor, currency: plan.currency,
            categoryID: plan.categoryID, accountID: plan.accountID,
            dueDate: dueDate ?? base, periodKey: periodKey, nextDueAfter: base
        )
    }

    // MARK: 契约 1：继承归属（曾经静默丢失）

    /// 计划上记着归属 → 生成的草稿**必须带上**。
    ///
    /// 不带的后果：按月给儿子的学费**第二期开始就没有标签**，
    /// 年底看"给儿子花了多少"会少算 11 个月——而这笔最可预测，用户不会去检查。
    func testDraftInheritsPlanBeneficiary() {
        let son = BeneficiaryTagID()
        let p = plan(beneficiary: son)
        let specs = RecurringMaterialization.draftSpecs(
            for: [occurrence(plan: p)], plans: [p], queuedPeriodKeys: []
        )
        XCTAssertEqual(specs.count, 1)
        XCTAssertEqual(specs[0].draft.beneficiaryTagID, son,
                       "生成的账要继承计划里的归属（否则第二期起静默丢掉）")
    }

    /// 计划没设归属 → 草稿也不该凭空出现一个。
    func testDraftWithoutPlanBeneficiaryStaysUnattributed() {
        let p = plan()
        let specs = RecurringMaterialization.draftSpecs(
            for: [occurrence(plan: p)], plans: [p], queuedPeriodKeys: []
        )
        XCTAssertNil(specs[0].draft.beneficiaryTagID)
    }

    // MARK: 契约 2：不重复（界面与幂等）

    /// **队列里已有同一期 → 不再生成**（否则界面出现两笔一样的）。
    func testAlreadyQueuedPeriodIsSkipped() {
        let p = plan()
        let specs = RecurringMaterialization.draftSpecs(
            for: [occurrence(plan: p, periodKey: "k1")], plans: [p], queuedPeriodKeys: ["k1"]
        )
        XCTAssertTrue(specs.isEmpty, "同一期已在队列里就不该再来一条")
    }

    /// 不同期次都要生成（不要因为跳过某一期而漏掉别的）。
    func testDifferentPeriodsAreAllGenerated() {
        let p = plan()
        let specs = RecurringMaterialization.draftSpecs(
            for: [occurrence(plan: p, periodKey: "k1"), occurrence(plan: p, periodKey: "k2")],
            plans: [p], queuedPeriodKeys: ["k1"]
        )
        XCTAssertEqual(specs.map(\.periodKey), ["k2"])
    }

    // MARK: 草稿内容

    /// 生成的草稿要是**支出**、金额/日期/账户/分类都来自计划、
    /// 且**没有目的账户**（它不是转账）。
    func testDraftCarriesPlanFieldsAndIsNotATransfer() {
        let p = plan()
        let specs = RecurringMaterialization.draftSpecs(
            for: [occurrence(plan: p)], plans: [p], queuedPeriodKeys: []
        )
        let draft = specs[0].draft
        XCTAssertEqual(draft.type, .expense)
        XCTAssertEqual(draft.resolvedAmount?.minorUnits, 480_000)
        XCTAssertEqual(draft.resolvedAccountID, p.accountID)
        XCTAssertEqual(draft.resolvedCategoryID, p.categoryID)
        XCTAssertEqual(draft.resolvedDate, base)
        XCTAssertNil(draft.resolvedDestinationAccountID, "生成的是支出，不该带目的账户")
        XCTAssertEqual(specs[0].planID, p.id)
    }

    /// 原文要让用户看懂"这笔是哪来的、多少钱"。
    func testRawTextExplainsTheOrigin() {
        let p = plan(name: "房贷", amountMinor: 350_000, cadence: .monthly(day: 15))
        let specs = RecurringMaterialization.draftSpecs(
            for: [occurrence(plan: p)], plans: [p], queuedPeriodKeys: []
        )
        XCTAssertTrue(specs[0].raw.contains("房贷"), specs[0].raw)
        XCTAssertTrue(specs[0].raw.contains("3500"), "要说清金额：\(specs[0].raw)")
        XCTAssertTrue(specs[0].raw.contains("每月 15 号"), "要说清是什么周期：\(specs[0].raw)")
        XCTAssertTrue(specs[0].raw.contains("自动生成"), "要让用户知道这是系统生成的：\(specs[0].raw)")
    }

    /// 计划找不到（被删了）也要能生成，退回"计划"二字而不是崩或空白。
    func testMissingPlanStillProducesReadableText() {
        let p = plan()
        let specs = RecurringMaterialization.draftSpecs(
            for: [occurrence(plan: p)], plans: [], queuedPeriodKeys: []
        )
        XCTAssertEqual(specs.count, 1, "计划被删了，但到期的这一期仍应可确认")
        XCTAssertTrue(specs[0].raw.contains("计划"), specs[0].raw)
        XCTAssertNil(specs[0].draft.beneficiaryTagID)
    }

    // MARK: 队列条目

    /// 草稿 → 队列条目：要带上"来自计划"的标记与期次键
    /// （界面据此标注"计划生成"，确认后据此写回归属）。
    func testEntriesCarryPlanMarkers() {
        let p = plan()
        let specs = RecurringMaterialization.draftSpecs(
            for: [occurrence(plan: p, periodKey: "k9")], plans: [p], queuedPeriodKeys: []
        )
        let entries = RecurringMaterialization.entries(from: specs)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].recurringPlanID, p.id)
        XCTAssertEqual(entries[0].periodKey, "k9")
        XCTAssertEqual(entries[0].source, .recurring)
        XCTAssertTrue(entries[0].isFromPlan, "界面要能标出'计划生成'")
    }

    // MARK: 期次落库失败（曾经静默）

    /// 期次没记上**必须说**——否则下次启动又生成一次，
    /// 用户会把"同一笔反复出现"理解成"这 App 有毛病"。
    func testOccurrenceFailureNoticeIsHonestAboutRepetition() {
        struct Boom: Error, LocalizedError { var errorDescription: String? { "库锁住了" } }
        let text = RecurringMaterialization.occurrenceFailureNotice(
            planID: RecurringPlanID(rawValue: "ABCDEFGH-1234"), error: Boom()
        )
        XCTAssertTrue(text.contains("没记上"), text)
        XCTAssertTrue(text.contains("再提示一次"), "要预告会重复出现：\(text)")
        XCTAssertTrue(text.contains("库锁住了"), "要带上原因：\(text)")
    }

    // MARK: 金额书写

    /// 整数金额不带小数点，非整数保留两位（显示错了会误导核对）。
    func testYuanFormatting() {
        XCTAssertEqual(RecurringMaterialization.formatYuan(480_000), "4800")
        XCTAssertEqual(RecurringMaterialization.formatYuan(350_000), "3500")
        XCTAssertEqual(RecurringMaterialization.formatYuan(12_860), "128.60")
        XCTAssertEqual(RecurringMaterialization.formatYuan(1), "0.01")
        XCTAssertEqual(RecurringMaterialization.formatYuan(0), "0")
    }
}
