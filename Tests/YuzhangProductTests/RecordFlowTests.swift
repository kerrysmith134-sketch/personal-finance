import XCTest
import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangProduct

/// **记账会话状态机**（TDD）：提交 → 改字段 → 确认 → 旁路动作。
///
/// 这条链此前住在 `AppModel` 里、直接 new 具体类型，所以**测不到**——
/// 用户实测撞出来的两个缺陷（不能改日期、「知道了/不用了」没反应）都在这一带。
/// 抽出来之后，这里可以逐条断言"该做的都做了、不该做的没做"。
final class RecordFlowTests: XCTestCase {
    private var entry: RecordFlow.PendingDraft {
        RecordFlow.PendingDraft(
            draft: TransactionDraft(
                extraction: TransactionExtraction(merchant: "停车费", confidence: FieldConfidence(0.8)),
                resolvedAmount: Money(unchecked: 1_000, currency: .cny),
                resolvedDate: Date(timeIntervalSince1970: 1_800_000_000),
                type: .expense
            ),
            raw: "停车费 10"
        )
    }

    // MARK: 改字段

    /// 金额/分类/账户/日期四项都要能改（对应确认卡上的四个可编辑项）。
    func testUpdateAppliesAllFourEditableFields() {
        var draft = entry
        let category = CategoryID()
        let account = AccountID()
        let newDate = Date(timeIntervalSince1970: 1_700_000_000)

        RecordFlow.update(
            &draft, amountMinor: 3_500, categoryID: category, accountID: account, date: newDate
        )

        XCTAssertEqual(draft.draft.resolvedAmount?.minorUnits, 3_500)
        XCTAssertEqual(draft.draft.resolvedCategoryID, category)
        XCTAssertEqual(draft.draft.resolvedAccountID, account)
        XCTAssertEqual(draft.draft.resolvedDate, newDate, "**日期必须能改**（补记昨天的账）")
    }

    /// 不传的字段**保持原值**（不能顺手清掉用户没改的东西）。
    func testUpdateLeavesUnspecifiedFieldsAlone() {
        var draft = entry
        let originalDate = draft.draft.resolvedDate
        let originalAmount = draft.draft.resolvedAmount?.minorUnits

        RecordFlow.update(&draft, categoryID: CategoryID())

        XCTAssertEqual(draft.draft.resolvedAmount?.minorUnits, originalAmount)
        XCTAssertEqual(draft.draft.resolvedDate, originalDate)
    }

    /// 非法金额（0/负数）不该被写进去（否则会覆盖成 0 而用户没注意）。
    func testUpdateIgnoresNonPositiveAmount() {
        var draft = entry
        RecordFlow.update(&draft, amountMinor: 0)
        XCTAssertEqual(draft.draft.resolvedAmount?.minorUnits, 1_000, "0 元不该覆盖原金额")
        RecordFlow.update(&draft, amountMinor: -5)
        XCTAssertEqual(draft.draft.resolvedAmount?.minorUnits, 1_000)
    }

    /// 改金额时**保留币种**（不能因为改数字就把外币变成本币）。
    func testUpdatePreservesCurrencyWhenChangingAmount() {
        var draft = entry
        draft.draft.resolvedAmount = Money(unchecked: 1_000, currency: .usd)
        RecordFlow.update(&draft, amountMinor: 2_000)
        XCTAssertEqual(draft.draft.resolvedAmount?.currency, .usd)
    }

    // MARK: 归属的三态

    /// 手动选标签 / 明确取消 / 不干预 —— 三态要能区分，且都能表达给记账管线。
    func testBeneficiaryThreeStates() {
        let son = BeneficiaryTagID()

        var auto = entry
        XCTAssertEqual(RecordFlow.beneficiaryOverride(for: auto), .auto)

        RecordFlow.setBeneficiary(&auto, tagID: son, name: "儿子")
        XCTAssertEqual(RecordFlow.beneficiaryOverride(for: auto), .assign(son))
        XCTAssertEqual(auto.beneficiaryName, "儿子")
        XCTAssertFalse(auto.suppressBeneficiary)

        var cleared = entry
        RecordFlow.setBeneficiary(&cleared, tagID: nil, name: nil)
        XCTAssertEqual(RecordFlow.beneficiaryOverride(for: cleared), .cleared,
                       "明确取消必须区别于'不干预'（前者不该再从原话里认）")
    }

    /// 点掉标签 → 变成"明确取消"（**这条要真的生效**，否则界面点掉了库里还写着）。
    func testSuppressingBeneficiaryBecomesExplicitClear() {
        var draft = entry
        RecordFlow.setBeneficiary(&draft, tagID: BeneficiaryTagID(), name: "儿子")
        RecordFlow.suppressBeneficiary(&draft)

        XCTAssertTrue(draft.suppressBeneficiary)
        XCTAssertNil(draft.beneficiaryTagID)
        XCTAssertNil(draft.beneficiaryName)
        XCTAssertEqual(RecordFlow.beneficiaryOverride(for: draft), .cleared)
    }

    // MARK: 旁路动作

    /// 有拆分 → 要落库；没有 → 不该产生"落库"动作（避免空写）。
    func testSplitsProduceASaveEffectOnlyWhenPresent() {
        let transactionID = TransactionID()
        var withSplits = entry
        let category = CategoryID()
        withSplits.splits = [CategorySplit(categoryID: category, amountMinor: 1_000, itemNames: ["炒锅"])]
        withSplits.splitItemCount = 1

        let effects = RecordFlow.sideEffects(
            for: withSplits, recordedTransactionID: transactionID, recordedBeneficiary: nil
        )
        XCTAssertEqual(effects, [.saveSplits(transactionID: transactionID, splits: withSplits.splits, itemCount: 1)])

        let none = RecordFlow.sideEffects(
            for: entry, recordedTransactionID: transactionID, recordedBeneficiary: nil
        )
        XCTAssertTrue(none.isEmpty, "没有拆分就不该产生落库动作：\(none)")
    }

    /// **明细没读准而放弃拆分**时要"说一声"——不能假装拆了。
    func testAbandonedSplitsProduceAnHonestNote() {
        var draft = entry
        draft.splitsAbandoned = true
        let effects = RecordFlow.sideEffects(
            for: draft, recordedTransactionID: TransactionID(), recordedBeneficiary: nil
        )
        XCTAssertTrue(effects.contains(.noteSplitsAbandoned),
                      "明细对不上时要如实说明：\(effects)")
    }

    /// **只有用户明确表过态**才把归属写回计划。
    ///
    /// 从原话自动认出来的归属**不写回**：那可能只是这一次的说法，
    /// 把一次性的说法固化成长期规则，等于替用户做了他没说过的决定。
    func testPlanWriteBackRequiresExplicitUserIntent() {
        let planID = RecurringPlanID()
        let son = BeneficiaryTagID()
        let transactionID = TransactionID()

        var auto = entry
        auto.recurringPlanID = planID
        auto.beneficiaryTagID = son
        auto.beneficiaryName = "儿子"
        // 从原话认出的（只填了名字，没有 tagID/suppress）→ 不写回
        var recognized = entry
        recognized.recurringPlanID = planID
        recognized.beneficiaryName = "儿子"
        XCTAssertTrue(
            RecordFlow.sideEffects(
                for: recognized, recordedTransactionID: transactionID, recordedBeneficiary: son
            ).isEmpty,
            "只从原话认出来（用户没在卡上表态）不该写回计划"
        )

        // 手动选了 → 写回
        XCTAssertTrue(
            RecordFlow.sideEffects(
                for: auto, recordedTransactionID: transactionID, recordedBeneficiary: son
            ).contains(.writeBeneficiaryBackToPlan(planID: planID, tagID: son))
        )

        // 明确取消 → 也要写回（"以后都别记归属"）
        var cleared = entry
        cleared.recurringPlanID = planID
        cleared.suppressBeneficiary = true
        XCTAssertTrue(
            RecordFlow.sideEffects(
                for: cleared, recordedTransactionID: transactionID, recordedBeneficiary: nil
            ).contains(.writeBeneficiaryBackToPlan(planID: planID, tagID: nil))
        )
    }

    /// 非计划草稿**不该**产生"写回计划"动作（没有计划可写）。
    func testNonPlanDraftNeverWritesBackToAPlan() {
        var draft = entry
        RecordFlow.setBeneficiary(&draft, tagID: BeneficiaryTagID(), name: "儿子")
        let effects = RecordFlow.sideEffects(
            for: draft, recordedTransactionID: TransactionID(), recordedBeneficiary: nil
        )
        XCTAssertFalse(effects.contains { if case .writeBeneficiaryBackToPlan = $0 { return true } else { return false } })
    }

    /// `isFromPlan` 要能正确反映来源（界面据此标注"计划生成"）。
    func testIsFromPlanReflectsOrigin() {
        XCTAssertFalse(entry.isFromPlan)
        var planned = entry
        planned.recurringPlanID = RecurringPlanID()
        XCTAssertTrue(planned.isFromPlan)
    }
}

// MARK: - 逐笔确认 与 "全部确认" 必须**做同一套事**

/// 用户实测撞到过"两条路径行为不一致"这类问题（同一功能两个入口，一个做了另一个没做）。
///
/// 具体到这里：**「全部确认」此前只做了记账 + 建重复计划**，
/// 漏掉了"拆分落库""归属写回计划""明细对不上要提示"——
/// 于是同一批草稿，逐笔确认与全部确认得到的结果**不一样**，而用户看不出为什么。
///
/// 这组测试锁住"一套动作清单，两个入口共用"。
final class ConfirmPathParityTests: XCTestCase {
    private func entry(
        splits: [CategorySplit] = [],
        splitsAbandoned: Bool = false,
        planID: RecurringPlanID? = nil,
        beneficiaryTagID: BeneficiaryTagID? = nil,
        suppress: Bool = false
    ) -> RecordFlow.PendingDraft {
        RecordFlow.PendingDraft(
            draft: TransactionDraft(
                extraction: TransactionExtraction(merchant: "买菜"),
                resolvedAmount: Money(unchecked: 12_860, currency: .cny),
                type: .expense
            ),
            raw: "买菜 128.6",
            splits: splits, splitItemCount: splits.count, splitsAbandoned: splitsAbandoned,
            beneficiaryTagID: beneficiaryTagID, suppressBeneficiary: suppress,
            recurringPlanID: planID
        )
    }

    /// 带拆分的草稿：两个入口都必须落库拆分。
    func testSplitsAreSavedFromBothEntryPoints() {
        let category = CategoryID()
        let draft = entry(splits: [CategorySplit(categoryID: category, amountMinor: 12_860)])
        let effects = RecordFlow.sideEffects(
            for: draft, recordedTransactionID: TransactionID(), recordedBeneficiary: nil
        )
        XCTAssertTrue(effects.contains { if case .saveSplits = $0 { return true } else { return false } },
                      "拆分必须落库（逐笔与全部确认都要）")
    }

    /// 计划来的那一期 + 用户表过态：两个入口都必须写回计划。
    func testPlanWriteBackHappensFromBothEntryPoints() {
        let planID = RecurringPlanID()
        let son = BeneficiaryTagID()
        let draft = entry(planID: planID, beneficiaryTagID: son)
        let effects = RecordFlow.sideEffects(
            for: draft, recordedTransactionID: TransactionID(), recordedBeneficiary: son
        )
        XCTAssertTrue(effects.contains(.writeBeneficiaryBackToPlan(planID: planID, tagID: son)))
    }

    /// 明细对不上：两个入口都要如实提示（不能只在逐笔确认里说）。
    func testAbandonedNoteHappensFromBothEntryPoints() {
        let draft = entry(splitsAbandoned: true)
        let effects = RecordFlow.sideEffects(
            for: draft, recordedTransactionID: TransactionID(), recordedBeneficiary: nil
        )
        XCTAssertTrue(effects.contains(.noteSplitsAbandoned))
    }

    /// **一套动作清单要覆盖全部旁路**：这条防的是"以后加第三个旁路时只改了一个入口"。
    ///
    /// 做法：构造一个"什么旁路都该触发"的草稿，断言清单里出现**所有种类**的旁路。
    func testSideEffectKindsCoverAllKnownBypasses() {
        let planID = RecurringPlanID()
        let son = BeneficiaryTagID()
        let category = CategoryID()
        let draft = entry(
            splits: [CategorySplit(categoryID: category, amountMinor: 12_860)],
            planID: planID, beneficiaryTagID: son
        )
        let effects = RecordFlow.sideEffects(
            for: draft, recordedTransactionID: TransactionID(), recordedBeneficiary: son
        )
        var kinds: Set<String> = []
        for effect in effects {
            switch effect {
            case .saveSplits: kinds.insert("saveSplits")
            case .noteSplitsAbandoned: kinds.insert("noteSplitsAbandoned")
            case .writeBeneficiaryBackToPlan: kinds.insert("writeBeneficiaryBackToPlan")
            }
        }
        XCTAssertTrue(kinds.contains("saveSplits"))
        XCTAssertTrue(kinds.contains("writeBeneficiaryBackToPlan"))
        // 这一条是"清单是唯一实现"的可执行形式：
        // 若将来加了新旁路却没在这里被触发，说明清单不完整
        XCTAssertEqual(kinds.count, 2, "该草稿应当触发两种旁路（拆分 + 写回计划），实际：\(kinds)")
    }
}
