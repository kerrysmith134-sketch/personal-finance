import XCTest
import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangProduct

/// **记账编排**（TDD）：提交 → 确认 → 旁路 → 出队 → 刷新。
///
/// 这段时序此前住在 `AppModel` 里、直接依赖具体类型，所以**完全测不到**——
/// 用户实测撞出的「全部确认漏做旁路」就出在这里。
/// 现在用协议注入 + 伪造 host，可以把时序完整覆盖。
final class RecordOrchestrationTests: XCTestCase {

    /// 伪造 host：只实现编排真正需要的能力。
    @MainActor
    private final class FakeHost: RecordOrchestrationHost {
        var pendingDrafts: [RecordFlow.PendingDraft] = []
        var recorded: [(raw: String, beneficiary: FinancialAPI.BeneficiaryOverride)] = []
        var appliedEffects: [PendingSideEffect] = []
        var notices: [(text: String, isError: Bool)] = []
        var refreshCount = 0
        var draftError: Error?
        var recordError: Error?
        /// 记账后返回的归属（模拟管线自动识别或用户手选的结果）。
        var recordedBeneficiary: BeneficiaryTagID?
        var tagNames: [String: BeneficiaryTagID] = [:]
        /// 从话里认出的归属名。
        var recognizedName: String?

        func makeDraft(from text: String) async throws -> TransactionDraft {
            if let draftError { throw draftError }
            return TransactionDraft(
                extraction: TransactionExtraction(merchant: "午饭", confidence: FieldConfidence(0.9)),
                resolvedAmount: Money(unchecked: 2_500, currency: .cny),
                resolvedAccountID: AccountID(),
                type: .expense
            )
        }

        func record(
            _ draft: TransactionDraft, raw: String, source: TransactionSource,
            receiptPath: String?, beneficiary: FinancialAPI.BeneficiaryOverride
        ) async throws -> Transaction {
            if let recordError { throw recordError }
            recorded.append((raw: raw, beneficiary: beneficiary))
            return Transaction(
                id: TransactionID(), accountID: AccountID(), type: .expense,
                amount: Money(unchecked: draft.resolvedAmount?.minorUnits ?? 0, currency: .cny),
                occurredAt: Date(), source: source,
                reimbursement: .notApplicable,
                beneficiaryTagID: recordedBeneficiary ?? {
                    if case .assign(let tagID) = beneficiary { return tagID }
                    return nil
                }()
            )
        }

        func apply(_ effect: PendingSideEffect, entry: RecordFlow.PendingDraft) async {
            appliedEffects.append(effect)
        }

        func beneficiaryName(in text: String) -> String? { recognizedName }

        func beneficiaryTagID(named name: String) -> BeneficiaryTagID? { tagNames[name] }

        func notice(_ text: String, isError: Bool) { notices.append((text, isError)) }

        func refreshAfterChange() async { refreshCount += 1 }
    }

    // MARK: 提交

    /// 提交成功 → 入队一条，并把归属一起认出来（确认卡要显示它）。
    @MainActor
    func testSubmitEnqueuesDraftWithRecognisedBeneficiary() async {
        let host = FakeHost()
        host.recognizedName = "儿子"
        let son = BeneficiaryTagID()
        host.tagNames["儿子"] = son

        await RecordOrchestration.submit("给儿子买书 68", to: host)

        XCTAssertEqual(host.pendingDrafts.count, 1)
        XCTAssertEqual(host.pendingDrafts.first?.raw, "给儿子买书 68")
        XCTAssertEqual(host.pendingDrafts.first?.beneficiaryName, "儿子")
        XCTAssertEqual(host.pendingDrafts.first?.beneficiaryTagID, son,
                       "认出的名字要落成 tagID，确认卡才能显示并一键去掉")
        XCTAssertTrue(host.notices.isEmpty)
    }

    /// 认出名字但标签还没建过 → 只填名字（**不强造 tagID**）。
    @MainActor
    func testSubmitWithUnbuiltTagKeepsNameOnly() async {
        let host = FakeHost()
        host.recognizedName = "老妈"
        await RecordOrchestration.submit("给老妈买菜 30", to: host)
        XCTAssertEqual(host.pendingDrafts.first?.beneficiaryName, "老妈")
        XCTAssertNil(host.pendingDrafts.first?.beneficiaryTagID)
    }

    /// 提交失败（例如没金额）→ **不入队**，并且要**说一句话**（不能静默）。
    @MainActor
    func testSubmitFailureNoticesAndDoesNotEnqueue() async {
        let host = FakeHost()
        host.draftError = RecordPipelineError.missingAmount
        await RecordOrchestration.submit("今天心情不错", to: host)

        XCTAssertTrue(host.pendingDrafts.isEmpty, "失败不该留下半条草稿")
        XCTAssertEqual(host.notices.count, 1)
        XCTAssertTrue(host.notices[0].isError)
        XCTAssertTrue(host.notices[0].text.contains("金额"), "要说清缺什么：\(host.notices[0].text)")
    }

    // MARK: 确认

    /// 成功确认：记账 → 旁路 → 出队 → 刷新（时序）。
    @MainActor
    func testConfirmRecordsAppliesEffectsDequeuesAndRefreshes() async {
        let host = FakeHost()
        let category = CategoryID()
        let tag = BeneficiaryTagID()
        host.pendingDrafts = [RecordFlow.PendingDraft(
            draft: TransactionDraft(type: .expense), raw: "买菜 128.6",
            splits: [CategorySplit(categoryID: category, amountMinor: 12_860, itemNames: ["炒锅"])],
            splitItemCount: 1, beneficiaryTagID: tag
        )]
        let id = host.pendingDrafts[0].id

        let ok = await RecordOrchestration.confirm(id, in: host)

        XCTAssertTrue(ok)
        XCTAssertEqual(host.recorded.count, 1, "必须先记账")
        XCTAssertEqual(host.recorded[0].beneficiary, .assign(tag), "手选归属要传给记账管线")
        XCTAssertTrue(host.appliedEffects.contains { if case .saveSplits = $0 { return true } else { return false } },
                      "拆分要落库")
        XCTAssertTrue(host.pendingDrafts.isEmpty, "成功后出队")
        XCTAssertEqual(host.refreshCount, 1)
    }

    /// **记账失败时草稿必须留在队列里**（失败还报成功是最伤的）。
    @MainActor
    func testConfirmFailureKeepsDraftInQueue() async {
        let host = FakeHost()
        host.pendingDrafts = [RecordFlow.PendingDraft(
            draft: TransactionDraft(type: .expense), raw: "午饭 25"
        )]
        let id = host.pendingDrafts[0].id
        host.recordError = RecordPipelineError.missingAccount

        let ok = await RecordOrchestration.confirm(id, in: host)

        XCTAssertFalse(ok)
        XCTAssertEqual(host.pendingDrafts.count, 1, "失败的草稿要留下，用户可以重试")
        XCTAssertEqual(host.refreshCount, 0, "失败不该刷新成'已记账'的样子")
        XCTAssertTrue(host.notices.contains { $0.isError }, "必须如实说失败")
    }

    /// 确认不存在的草稿 → 安全返回 false（不崩）。
    @MainActor
    func testConfirmUnknownDraftReturnsFalse() async {
        let host = FakeHost()
        let ok = await RecordOrchestration.confirm(UUID(), in: host)
        XCTAssertFalse(ok)
        XCTAssertTrue(host.recorded.isEmpty)
    }

    /// 明细对不上（放弃了拆分）→ 确认时要**如实提示**。
    @MainActor
    func testConfirmWithAbandonedSplitsNotices() async {
        let host = FakeHost()
        host.pendingDrafts = [RecordFlow.PendingDraft(
            draft: TransactionDraft(type: .expense), raw: "超市 100",
            splitsAbandoned: true
        )]
        _ = await RecordOrchestration.confirm(host.pendingDrafts[0].id, in: host)
        XCTAssertTrue(host.appliedEffects.contains(.noteSplitsAbandoned),
                      "明细没读准要如实说，不能假装拆了")
    }

    // MARK: 批量确认（与逐笔**同一套旁路**）

    /// 批量确认必须做**与逐笔相同**的旁路——这是之前漏掉的那件事。
    @MainActor
    func testConfirmAllAppliesTheSameSideEffectsAsSingle() async {
        let host = FakeHost()
        let category = CategoryID()
        let tag = BeneficiaryTagID()
        let planID = RecurringPlanID()
        host.pendingDrafts = [
            RecordFlow.PendingDraft(
                draft: TransactionDraft(type: .expense), raw: "买菜 128.6",
                splits: [CategorySplit(categoryID: category, amountMinor: 12_860)],
                splitItemCount: 1, beneficiaryTagID: tag, recurringPlanID: planID
            ),
            RecordFlow.PendingDraft(draft: TransactionDraft(type: .expense), raw: "午饭 25"),
        ]

        let failed = await RecordOrchestration.confirmAll(in: host)

        XCTAssertEqual(failed, 0)
        XCTAssertEqual(host.recorded.count, 2)
        XCTAssertTrue(host.appliedEffects.contains { if case .saveSplits = $0 { return true } else { return false } },
                      "批量确认也要落库拆分（此前漏了）")
        XCTAssertTrue(host.appliedEffects.contains { if case .writeBeneficiaryBackToPlan = $0 { return true } else { return false } },
                      "批量确认也要写回计划（此前漏了）")
        XCTAssertTrue(host.pendingDrafts.isEmpty)
        XCTAssertEqual(host.refreshCount, 1)
    }

    /// 批量确认里**部分失败**：成功的出队、失败的留下（可重试）。
    @MainActor
    func testConfirmAllKeepsOnlyFailedDrafts() async {
        let host = FakeHost()
        host.pendingDrafts = [
            RecordFlow.PendingDraft(draft: TransactionDraft(type: .expense), raw: "a 10"),
            RecordFlow.PendingDraft(draft: TransactionDraft(type: .expense), raw: "b 20"),
        ]
        // 第二笔失败
        var calls = 0
        host.recordError = nil
        let hostRef = host
        // 用闭包式失败：第一次成功、第二次抛错
        host.draftError = nil
        host.recordError = nil
        // 借助自定义 host 子类实现"第二笔失败"
        final class FlakyHost: RecordOrchestrationHost {
            var pendingDrafts: [RecordFlow.PendingDraft]
            var attempts = 0
            init(_ drafts: [RecordFlow.PendingDraft]) { pendingDrafts = drafts }
            func makeDraft(from text: String) async throws -> TransactionDraft { TransactionDraft() }
            func record(
                _ draft: TransactionDraft, raw: String, source: TransactionSource,
                receiptPath: String?, beneficiary: FinancialAPI.BeneficiaryOverride
            ) async throws -> Transaction {
                attempts += 1
                if attempts == 2 { throw RecordPipelineError.missingAmount }
                return Transaction(
                    id: TransactionID(), accountID: AccountID(), type: .expense,
                    amount: Money(unchecked: 2_500, currency: .cny),
                    occurredAt: Date(), source: source
                )
            }
            func apply(_ effect: PendingSideEffect, entry: RecordFlow.PendingDraft) async {}
            func beneficiaryName(in text: String) -> String? { nil }
            func beneficiaryTagID(named name: String) -> BeneficiaryTagID? { nil }
            func notice(_ text: String, isError: Bool) { notices.append(text) }
            var notices: [String] = []
            func refreshAfterChange() async {}
        }
        let flaky = await FlakyHost(host.pendingDrafts)
        _ = calls
        _ = hostRef
        let failed = await RecordOrchestration.confirmAll(in: flaky)
        XCTAssertEqual(failed, 1, "一笔失败应报 1")
        XCTAssertEqual(flaky.pendingDrafts.count, 1, "失败的留在队列里")
        XCTAssertEqual(flaky.pendingDrafts.first?.raw, "b 20")
    }
}

/// 记账错误文案（用户据此行动，说错了会让他做错事）。
final class RecordErrorMessageTests: XCTestCase {
    func testMissingAmountTellsUserWhatToSay() {
        let text = RecordErrorMessage.text(for: RecordPipelineError.missingAmount, input: "停车费")
        XCTAssertTrue(text.contains("金额"))
        XCTAssertTrue(text.contains("停车费"), "要给出可照做的例子：\(text)")
    }

    func testMissingAccountPointsToTheFix() {
        let text = RecordErrorMessage.text(for: RecordPipelineError.missingAccount, input: "午饭 25")
        XCTAssertTrue(text.contains("账户"), text)
    }

    func testAccountHintNotFoundNamesTheHint() {
        let text = RecordErrorMessage.text(
            for: RecordPipelineError.accountHintNotFound("招行卡"), input: "用招行卡买菜 30"
        )
        XCTAssertTrue(text.contains("招行卡"), "要说清是哪个账户找不到：\(text)")
    }

    func testFXErrorNamesBothCurrencies() {
        let text = RecordErrorMessage.text(
            for: RecordPipelineError.fxRateUnavailable(from: .usd, to: .cny), input: "x"
        )
        XCTAssertTrue(text.contains("USD"))
        XCTAssertTrue(text.contains("CNY"))
    }

    /// 「还没准备好」要给出**不同的**行动指引（"稍等一下" ≠ "没听出金额"）。
    func testNotReadyTellsUserToWaitNotToRetry() {
        let text = RecordErrorMessage.text(for: RecordPipelineError.notReady, input: "午饭 25")
        XCTAssertFalse(text.contains("金额"), "这不是'没听出金额'：\(text)")
        XCTAssertTrue(text.contains("稍等") || text.contains("启动"), text)
        XCTAssertTrue(text.contains("不要重复"), "要明确劝阻重复输入（否则会记成两笔）：\(text)")
    }

    /// 未知错误要**带上原始描述**（便于诊断），而不是一句"出错了"。
    func testUnknownErrorKeepsOriginalDescription() {
        struct Boom: Error, LocalizedError { var errorDescription: String? { "磁盘满了" } }
        let text = RecordErrorMessage.text(for: Boom(), input: "午饭 25")
        XCTAssertTrue(text.contains("磁盘满了"), "诊断信息要保留：\(text)")
    }
}
