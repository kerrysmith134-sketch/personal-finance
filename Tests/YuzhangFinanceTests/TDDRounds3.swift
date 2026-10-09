import XCTest
import YuzhangDomain
import YuzhangProduct
import YuzhangShared
import YuzhangData
@testable import YuzhangFinance

/// TDD 战役三：新探测面。每轮找真 bug 即修，连续清洁轮后停。
final class TDDRounds3: XCTestCase {
    private let cny = CurrencyCode.cny

    // MARK: R1 —— Product 层 RecordSession 状态机

    @MainActor
    func testR1_SessionStateMachine() {
        let session = RecordSession()
        session.beginDrafting(input: "咖啡 35")
        if case .drafting = session.phase {} else { XCTFail("应进入 drafting") }

        var draft = TransactionDraft(type: .expense)
        draft.resolvedAmount = Money(unchecked: 3_500, currency: .cny)
        session.showDraft(draft)
        if case .pendingConfirmation = session.phase {} else { XCTFail("应进入 pendingConfirmation") }

        session.updateDraft { $0.resolvedCategoryID = CategoryID() }
        XCTAssertNotNil(session.draft?.resolvedCategoryID, "编辑面板修改必须落到 draft")

        session.markRecorded()
        if case .recorded = session.phase {} else { XCTFail("应进入 recorded") }
        XCTAssertNil(session.draft, "入账后草案清空")
    }

    @MainActor
    func testR1_UpdateDraftWithoutDraftIsNoop() {
        let session = RecordSession()
        session.updateDraft { $0.resolvedCategoryID = CategoryID() }
        XCTAssertNil(session.draft)
    }

    // MARK: R2 —— 编辑链路：卡片修改的分类必须真正进入 Ledger + 学习

    func testR2_EditedCategoryFlowsToLedger() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, isDefault: true)
        let pipeline = RecordPipeline(ledger: store, merchants: store, categories: store,
                                      clock: FixedClock(Date(timeIntervalSince1970: 1_760_000_000)))
        var draft = try await pipeline.draft(from: "咖啡 35")
        let dining = try await store.findCategory(named: "餐饮")!
        draft.resolvedCategoryID = dining.id // 模拟卡片编辑
        _ = try await pipeline.confirm(draft, rawInput: "咖啡 35", source: .text)

        let tx = try await store.fetchTransactions().first!
        XCTAssertEqual(tx.categoryID, dining.id, "编辑后的分类必须入账")
        // 学习闭环使用编辑后的值
        let learned = try await store.findMerchant(normalizedName: "咖啡")
        XCTAssertEqual(learned?.defaultCategoryID, dining.id, "学习必须记住编辑后的分类")
    }

    func testR2_EditedAccountFlowsToLedger() async throws {
        let store = try LedgerStore(inMemory: true)
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, isDefault: true)
        let bank = try await store.createAccount(name: "招行卡", type: .bank, currency: .cny)
        let pipeline = RecordPipeline(ledger: store, merchants: store, categories: store,
                                      clock: FixedClock(Date(timeIntervalSince1970: 1_760_000_000)))
        var draft = try await pipeline.draft(from: "咖啡 35")
        draft.resolvedAccountID = bank.id // 模拟卡片改账户
        let tx = try await pipeline.confirm(draft, rawInput: "咖啡 35", source: .text)
        XCTAssertEqual(tx.accountID, bank.id)
    }

    // MARK: R3 —— 报表周期数学

    func testR3_ReportPeriodIntervals() {
        let month = ReportPeriod.month.interval
        XCTAssertEqual(Calendar.current.component(.day, from: month.start), 1, "本月必须从 1 号开始")
        XCTAssertEqual(Calendar.current.component(.hour, from: month.start), 0)
        let year = ReportPeriod.year.interval
        XCTAssertEqual(Calendar.current.component(.month, from: year.start), 1)
        XCTAssertEqual(Calendar.current.component(.day, from: year.start), 1)
    }

    // MARK: R4 —— 旧 Mac 行尾（孤立 \r）

    func testR4_LoneCarriageReturnLineEndings() {
        let csv = CSVImporter.header + "\r" + "11111111-1111-1111-1111-111111111111,expense,25.00,CNY,2026-10-01T12:00:00Z,,,,text,active,confirmed" + "\r"
        let preview = CSVImporter.preview(csv)
        XCTAssertEqual(preview.valid.count, 1, "孤立 \\r 行尾必须成行（旧 Mac 格式）")
    }

    // MARK: R5 —— FX 天价汇率溢出防护

    func testR5_AbsurdFXRateDoesNotTrap() async throws {
        let provider = FixedRateFXProvider(["USD-CNY": Decimal(string: "1e18")!])
        let amount = Money(unchecked: 1_000_000_000, currency: .usd)
        do {
            let effect = try await RecordPipeline.resolveEffectAmount(amount: amount, accountCurrency: .cny, fx: provider)
            // 若未抛错，必须是可表示值（绝不能 trap 或回绕为负）
            XCTAssertNotNil(effect)
            XCTAssertGreaterThanOrEqual(effect!.minorUnits, 0)
        } catch {
            // 显式拒绝也是正确行为（Fail Closed）
        }
    }
}

/// R6：解析器边界。
extension TDDRounds3 {
    private func amountOf(_ input: String) -> Int64? {
        ChineseRuleParser.parse(input).extraction.amount?.minorUnits
    }

    func testR6_SmallAmounts() {
        XCTAssertEqual(amountOf("花了0.5元"), 50)
        XCTAssertEqual(amountOf("花了 0.05 元"), 5)
    }

    func testR6_DateNumbersNotAmounts() {
        // 「10月12日」的两个数字都不是金额；真正的金额是 3200
        XCTAssertEqual(amountOf("10月12日花了一笔 3200 的医疗支出"), 320_000)
    }

    func testR6_WeekdayWords() {
        // 周几词（周末消费场景高频）——v1.2 记录行为：可能未识别为时间
        let parsed = ChineseRuleParser.parse("周六吃饭 200")
        XCTAssertEqual(parsed.extraction.amount?.minorUnits, 20_000, "周几词不应干扰金额")
        if parsed.extraction.dateExpression == nil {
            // 记录已知缺口（不失败）：周几词 v1.3 排期
            print("[R6] 周几词未实现（已知缺口）: \(parsed.extraction.dateExpression.map { $0 } ?? "nil")")
        }
    }

    func testR6_NonNumericPseudoAmounts() {
        XCTAssertNil(amountOf("买了一打啤酒"), "「一打」不是金额")
        XCTAssertEqual(amountOf("买了一打啤酒 30"), 3_000)
    }
}

/// R7：外键完整性（不存在的商户 ID 不得写入）。
extension TDDRounds3 {
    func testR7_NonExistentMerchantRejected() async throws {
        let store = try LedgerStore(inMemory: true)
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        do {
            _ = try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("fk-1"), type: .expense,
                amount: Money(unchecked: 100, currency: .cny), accountID: account.id,
                occurredAt: Date(), merchantID: MerchantID(), source: .manual
            ))
            XCTFail("不存在的商户应违反外键")
        } catch {
            // 预期：FK 拒绝，账本无副作用
        }
        let count = try await store.fetchTransactions().count
        XCTAssertEqual(count, 0, "FK 失败后账本零副作用")
    }
}

/// R8：ActionKernel 状态与幂等。
extension TDDRounds3 {
    func testR8_GoalActionIdempotentOnDuplicate() async throws {
        let store = try LedgerStore(inMemory: true)
        let kernel = ActionKernel(goals: store, reminders: nil, clock: FixedClock(Date(timeIntervalSince1970: 1_760_000_000)))
        let action = CreateGoalAction(idempotencyKey: IdempotencyKey("g-1"), name: "目标A", targetMinor: 1_000_000, currency: .cny, deadline: nil)
        let first = await kernel.perform(action, proof: .approved(actionID: action.actionID))
        let second = await kernel.perform(action, proof: .approved(actionID: action.actionID))
        XCTAssertEqual(first.status, .completed)
        XCTAssertEqual(second.status, .completed, "同 actionID 重试 = 幂等成功")
        let count = try await store.fetchGoals().count
        XCTAssertEqual(count, 1)
    }

    func testR8_GoalExpiredDeadlinePlanning() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        guard let start = cal.date(from: DateComponents(year: 2026, month: 9, day: 1, hour: 12)),
              let deadline = cal.date(from: DateComponents(year: 2026, month: 10, day: 1, hour: 12)),
              let ref = cal.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12)) else {
            throw XCTSkip("date construction failed")
        }
        let goal = GoalDefinition(name: "过期", targetMinor: 5_000_000, currency: .cny, deadline: deadline, createdAt: start)
        let plan = PlanningEngine.plan(for: goal, transactions: [], reference: ref, timeZone: cal.timeZone)
        XCTAssertEqual(plan?.driftLevel, .constraintBreach, "截止已过且未达标 → constraintBreach")
    }
}

/// R9：账单遗留行变体。
extension TDDRounds3 {
    func testR9_WechatZeroPurseVariants() {
        let csv = """
        微信支付账单明细,,,,,,,
        交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
        2026-09-07 10:00:00,商户消费,便利店,饮料,支出,5.00,零钱通,已存入零钱通,1000100201,Mer1,/
        """
        let (rows, _, platform) = BillImporter.parse(text: csv)
        XCTAssertEqual(platform, "wechat")
        // 记录行为：零钱通状态变体当前是否被接受
        print("[R9] 零钱通行数 = \(rows.count)")
    }

    func testR9_AlipayIncomeRow() {
        let csv = """
        支付宝交易记录明细查询
        交易号,商家订单号,交易创建时间,付款时间,最近修改时间,交易来源地,类型,交易对方,商品名称,金额（元）,收/支,交易状态
        2026091011111111,POI1,2026-09-10 10:00:00,2026-09-10 10:00:01,2026-09-10 10:00:02, OTHERS ,转账,张三,转账,500.00,收入,交易成功
        """
        let (rows, _, _) = BillImporter.parse(text: csv)
        XCTAssertEqual(rows.count, 1, "收入行必须入账")
        XCTAssertEqual(rows.first?.type, .income)
    }

    func testR9_BillFileWithBOMAndNoHeader() {
        let bom = "\u{FEFF}微信支付账单明细,,,,,,,\n交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注\n"
        let (rows, _, platform) = BillImporter.parse(text: bom)
        XCTAssertEqual(platform, "wechat", "BOM 不应干扰平台探测")
        XCTAssertTrue(rows.isEmpty)

        let (rows2, errors, platform2) = BillImporter.parse(text: "完全没有表头的文本")
        XCTAssertNil(platform2)
        XCTAssertFalse(errors.isEmpty)
        XCTAssertTrue(rows2.isEmpty)
    }
}


/// R10：时钟回拨（reference 早于 goal.createdAt）——不应崩溃。
extension TDDRounds3 {
    func testR10_ClockSkewBeforeGoalCreation() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        guard let futureStart = cal.date(from: DateComponents(year: 2026, month: 10, day: 1, hour: 12)),
              let pastRef = cal.date(from: DateComponents(year: 2026, month: 4, day: 1, hour: 12)),
              let deadline = cal.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 12)) else {
            throw XCTSkip("date")
        }
        let goal = GoalDefinition(name: "未来创建", targetMinor: 1_000_000, currency: .cny,
                                  deadline: deadline, createdAt: futureStart)
        // 时钟回拨：参考时间在创建时间之前
        let progress = GoalEngine.progress(goal: goal, transactions: [], reference: pastRef)
        XCTAssertEqual(progress.status, .insufficientData, "时钟回拨 → 数据不足，不崩溃")
        let plan = PlanningEngine.plan(for: goal, transactions: [], reference: pastRef, timeZone: cal.timeZone)
        XCTAssertNil(plan, "时钟回拨下不产计划（数据不足），不崩溃")
    }
}

/// R15（v1.3）：周几词解析——TDD 战役三 R6 记录的缺口关闭验证。
extension TDDRounds3 {
    private var r15cal: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    /// 2026-10-08 是周四。
    private var r15ref: Date {
        r15cal.date(from: DateComponents(year: 2026, month: 10, day: 8, hour: 12))!
    }
    private func resolveWeekday(_ expr: String) -> DateComponents? {
        guard let d = DateResolver.resolve(expression: expr, reference: r15ref, timeZone: r15cal.timeZone) else { return nil }
        return r15cal.dateComponents([.month, .day, .hour], from: d)
    }

    func testR15_BareWeekdayIsMostRecent() {
        // 周六：最近一次 = 10-03 的周六（今天周四，本周六 10-10 在未来 → 取上次）
        let sat = resolveWeekday("周六")
        XCTAssertEqual(sat?.month, 10); XCTAssertEqual(sat?.day, 3); XCTAssertEqual(sat?.hour, 12)
        // 周四（今天）→ 最近一次 = 今天
        XCTAssertEqual(resolveWeekday("周四")?.day, 8)
    }

    func testR15_LastAndNextWeek() {
        // 今天是周四 10-08：本周 = 10/4(日)–10/10(六)；上周 = 9/27–10/3
        let lastSat = resolveWeekday("上周六")
        XCTAssertEqual(lastSat?.month, 10); XCTAssertEqual(lastSat?.day, 3, "上周六 = 10-03")
        let lastSun = resolveWeekday("上周日")
        XCTAssertEqual(lastSun?.month, 9); XCTAssertEqual(lastSun?.day, 27, "上周日 = 9-27（区分验证）")
        // 下周三 = 严格未来 = 10-14
        let nextWed = resolveWeekday("下周三")
        XCTAssertEqual(nextWed?.month, 10); XCTAssertEqual(nextWed?.day, 14)
    }

    func testR15_WeekendMapsToSaturday() {
        let weekend = resolveWeekday("周末")
        XCTAssertEqual(weekend?.day, 3, "周末 = 最近一次周六")
    }

    func testR15_WeekdayWithTimeOfDay() {
        // 周五晚上 = 10-02（最近一次周五）20:00
        let fri = resolveWeekday("周五晚上")
        XCTAssertEqual(fri?.day, 2); XCTAssertEqual(fri?.hour, 20)
    }

    func testR15_ParserIntegration() {
        // 端到端：整句解析出 dateExpression 且不再干扰金额
        let parsed = ChineseRuleParser.parse("周六吃饭 200")
        XCTAssertEqual(parsed.extraction.dateExpression, "周六")
        XCTAssertEqual(parsed.extraction.amount?.minorUnits, 20_000)
        // 「周围」类普通词不误伤
        XCTAssertNil(DateResolver.resolveWeekday("周围", reference: r15ref, calendar: r15cal), "「周围」不是周几词")
    }
}
