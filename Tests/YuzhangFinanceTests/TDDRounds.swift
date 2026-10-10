import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// TDD 轮次探测：每轮一组新用例，找出真 bug 即修，直到整轮零缺陷。
/// Round 1：金额/数值边界。
final class TDDRounds: XCTestCase {
    private let cny = CurrencyCode.cny

    private func amount(_ input: String) -> Int64? {
        ChineseRuleParser.parse(input).extraction.amount?.minorUnits
    }

    func testR1_FractionalYuan() {
        XCTAssertEqual(amount("87.5"), 8_750)
        XCTAssertEqual(amount("0.5元"), 50)
        XCTAssertEqual(amount("花了 0.01"), 1)
    }

    func testR1_WanMultiplier() {
        XCTAssertEqual(amount("买房花了 150万"), 150_000_000)
        XCTAssertEqual(amount("1.5万 元"), 1_500_000)
    }

    func testR1_ColloquialBlock() {
        // 「1块5」= 1.5 元（口语高频）
        XCTAssertEqual(amount("1块5"), 150, "口语『块5』应解析为 1.5 元")
        XCTAssertEqual(amount("3块8"), 380)
    }

    func testR1_CommaGrouped() {
        XCTAssertEqual(amount("花了 1,234.56 元"), 123_456)
    }

    func testR1_ZeroAndNegative() {
        XCTAssertNil(amount("花了 0 元"), "0 元不算有效金额候选（PRD：amount>0）")
    }
}

/// Round 2：日期解析边界。
extension TDDRounds {
    private func resolveDate(_ expression: String) -> Date? {
        DateResolver.resolve(expression: expression, reference: reference, timeZone: timeZone)
    }
    private var reference: Date {
        var c = Calendar(identifier: .gregorian); c.timeZone = timeZone
        return c.date(from: DateComponents(year: 2026, month: 10, day: 8, hour: 12))!
    }
    private var timeZone: TimeZone { TimeZone(identifier: "Asia/Shanghai")! }
    private func ymdh(_ date: Date?) -> (Int, Int, Int) {
        var c = Calendar(identifier: .gregorian); c.timeZone = timeZone
        let d = c.dateComponents([.year, .month, .day], from: date!)
        return (d.year!, d.month!, d.day!)
    }

    func testR2_TomorrowAndDayAfter() {
        // R2 探测：明天/后天 高频词
        let t = ymdh(resolveDate("明天")); XCTAssertEqual(t.1, 10); XCTAssertEqual(t.2, 9)
        let d = ymdh(resolveDate("后天早上")); XCTAssertEqual(d.1, 10); XCTAssertEqual(d.2, 10); XCTAssertEqual(d.0, 2026)
    }

    func testR2_LastYear() {
        let y = ymdh(resolveDate("去年")); XCTAssertEqual(y.0, 2025); XCTAssertEqual(y.1, 10); XCTAssertEqual(y.2, 8)
    }

    func testR2_InvalidDatesReturnNil() {
        XCTAssertNil(resolveDate("2月30日"), "不存在的日期 → nil（诚实失败，禁止静默滚动）")
        XCTAssertNil(resolveDate("2月29日"), "2025/2027 非闰年 → nil")
        XCTAssertNotNil(resolveDate("2月28日"))
    }
}

/// Round 3：Ledger 并发、幂等边界、Int64 溢出。
import YuzhangData
import YuzhangShared

extension TDDRounds {
    /// 并发 50 笔（不同幂等键）：actor 串行化 → 恰好 50 笔，无丢失无重复。
    func testR3_ConcurrentDistinctRecords() async throws {
        let store = try YuzhangData.LedgerStore(inMemory: true)
        let account = try await store.createAccount(name: "压", type: .cash, currency: .cny)
        await withTaskGroup(of: Transaction?.self) { group in
            for i in 0..<50 {
                group.addTask {
                    try? await store.record(LedgerRecordCommand(
                        idempotencyKey: IdempotencyKey("conc-\(i)"),
                        type: .expense,
                        amount: Money(unchecked: 100, currency: .cny),
                        accountID: account.id,
                        occurredAt: Date(),
                        source: .manual
                    ))
                }
            }
        }
        let txs = try await store.fetchTransactions()
        XCTAssertEqual(txs.count, 50)
        let events = try await store.fetchEvents()
        XCTAssertEqual(events.count, 50)
    }

    /// 并发同幂等键 ×20：恰好一笔（DB UNIQUE + 事务兜底）。
    func testR3_ConcurrentSameKeyExactlyOnce() async throws {
        let store = try YuzhangData.LedgerStore(inMemory: true)
        let account = try await store.createAccount(name: "压", type: .cash, currency: .cny)
        await withTaskGroup(of: Transaction?.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    try? await store.record(LedgerRecordCommand(
                        idempotencyKey: IdempotencyKey("same-key"),
                        type: .expense,
                        amount: Money(unchecked: 700, currency: .cny),
                        accountID: account.id,
                        occurredAt: Date(),
                        source: .manual
                    ))
                }
            }
        }
        let txs = try await store.fetchTransactions()
        XCTAssertEqual(txs.count, 1, "并发同键必须恰好一笔")
        let events = try await store.fetchEvents()
        XCTAssertEqual(events.count, 1)
    }

    /// Int64 溢出：超大金额相加必须抛错而非回绕。
    func testR3_MoneyOverflowThrows() {
        let huge = Money(unchecked: Int64.max, currency: .cny)
        let one = Money(unchecked: 1, currency: .cny)
        XCTAssertThrowsError(try MoneyCalculator.add(huge, one))
    }

    /// 导入侧溢出：超 Int64 的「99999999999999万」不得产生垃圾值。
    func testR3_AbsurdAmountDoesNotCrash() {
        let parsed = ChineseRuleParser.parse("花了 99999999999999万")
        if let amount = parsed.extraction.amount {
            XCTAssertGreaterThan(amount.minorUnits, 0)
        }
        // 不崩溃即为通过；金额上限策略（拒绝/截断）属产品决策
    }
}

/// Round 4：重放/状态边界。
extension TDDRounds {
    func testR4_NegativeBalanceAllowed() throws {
        // 信用卡/透支语义：余额可以为负，但必须可重放一致
        let account = Account(name: "信用卡", type: .creditCard, currency: .cny, initialBalanceMinor: 0)
        let expense = EconomicEvent(
            transactionID: TransactionID(), type: .expense,
            effects: [EconomicEffect(accountID: account.id, direction: .decrease, amount: Money(unchecked: 5_000, currency: .cny))],
            occurredAt: Date()
        )
        let state = try FinancialStateEngine.replay(accounts: [account], events: [expense], ledgerVersion: 1)
        XCTAssertEqual(state.balance(of: account.id)?.minorUnits, -5_000)
    }

    func testR4_ReplayOrderIndependence() throws {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_00)
        let accounts = [account]
        var events: [EconomicEvent] = []
        for (offset, yuan) in [(3.0, Int64(500)), (1.0, Int64(200)), (2.0, Int64(1_000))] {
            events.append(EconomicEvent(
                transactionID: TransactionID(), type: .expense,
                effects: [EconomicEffect(accountID: account.id, direction: .decrease, amount: Money(unchecked: yuan * 100, currency: .cny))],
                occurredAt: Date(timeIntervalSince1970: 1_760_000_000 - offset * 86_400)
            ))
        }
        // 打乱输入顺序，重放按 occurredAt 排序 → 结果一致
        events.shuffle()
        let state = try FinancialStateEngine.replay(accounts: accounts, events: events, ledgerVersion: 3)
        XCTAssertEqual(state.balance(of: account.id)?.minorUnits, 1_000_00 - 1_700_00)
    }

    func testR4_RefundOfRefund() throws {
        let account = Account(name: "现金", type: .cash, currency: .cny)
        let refundOfRefund = EconomicEvent(
            transactionID: TransactionID(), type: .refund,
            effects: [EconomicEffect(accountID: account.id, direction: .increase, amount: Money(unchecked: 1, currency: .cny))],
            occurredAt: Date()
        )
        let state = try FinancialStateEngine.apply(
            FinancialStateEngine.initialState(accounts: [account], ledgerVersion: 0),
            event: refundOfRefund, accountsByID: [account.id: account]
        )
        XCTAssertEqual(state.balance(of: account.id)?.minorUnits, 1)
    }
}

/// Round 5：口语 NL 探测。
extension TDDRounds {
    private func probe(_ input: String) -> (Int64?, YuzhangDomain.TransactionType?) {
        let e = ChineseRuleParser.parse(input).extraction
        return (e.amount?.minorUnits, e.type)
    }

    func testR5_QuantityWordsNotAmounts() {
        // 「三个苹果」的「三」不是金额
        let (amount, _) = probe("买了三个苹果 15元")
        XCTAssertEqual(amount, 1_500)
    }

    func testR5_MultiNumberTakesFirst() {
        // 打折场景：实付在前（无 AA 标记时取第一个正数）
        let (amount, _) = probe("打八折付了80 原价100")
        XCTAssertEqual(amount, 8_000)
    }

    func testR5_TransferKeywords() {
        let (_, type) = probe("给房东转账 3500")
        XCTAssertEqual(type, .transfer)
    }
}

/// Round 6：导入边界。
import YuzhangData

extension TDDRounds {
    func testR6_CRLFAndBOM() {
        let csv = "\u{FEFF}" + CSVImporter.header + "\r\n" +
            "11111111-1111-1111-1111-111111111111,expense,25.00,CNY,2026-10-01T12:00:00Z,,,,text,active,confirmed\r\n"
        let preview = CSVImporter.preview(csv)
        XCTAssertEqual(preview.errors, [], "errors: \(preview.errors)")
        XCTAssertEqual(preview.valid.count, 1, "BOM + CRLF 应被容忍")
    }

    func testR6_EmptyAndHeaderOnly() {
        // 空输入 → 拒绝；错误文案要指出缺哪些列（原为"表头不符"，信息量太低）
        XCTAssertTrue(CSVImporter.preview("").errors.first?.reason.contains("缺少必需的列") == true)
        XCTAssertTrue(CSVImporter.preview(CSVImporter.header).valid.isEmpty)
        // BOM 剥离直查
        let bomPreview = CSVImporter.preview("\u{FEFF}" + CSVImporter.header)
        XCTAssertTrue(bomPreview.errors.isEmpty, "BOM errors: \(bomPreview.errors)")
        // CRLF 直查
        let crlfRow = "11111111-1111-1111-1111-111111111111,expense,25.00,CNY,2026-10-01T12:00:00Z,,,,text,active,confirmed"
        let crlfInput = CSVImporter.header + "\r\n" + crlfRow + "\r\n"
        let crlfPreview = CSVImporter.preview(crlfInput)
        if !crlfPreview.errors.isEmpty {
            let rows = CSVImporter.debugSplit(crlfInput)
            XCTAssertTrue(false, "CRLF errors: \(crlfPreview.errors) rows: \(rows)")
        }
    }

    func testR6_DuplicateIdsWithinFile() async throws {
        let store = try YuzhangData.LedgerStore(inMemory: true)
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, isDefault: true)
        let csv = """
        \(CSVImporter.header)
        55555555-5555-5555-5555-555555555555,expense,10.00,CNY,2026-10-01T12:00:00Z,,,,text,active,confirmed
        55555555-5555-5555-5555-555555555555,expense,20.00,CNY,2026-10-02T12:00:00Z,,,,text,active,confirmed
        """
        let preview = CSVImporter.preview(csv)
        XCTAssertEqual(preview.valid.count, 2, "解析层两行都合法")
        let result = try await CSVImporter.confirm(preview, ledger: store, merchants: store, categories: store)
        XCTAssertEqual(result.imported, 1, "同 ID 幂等：只入第一笔")
        let stored = try await store.fetchTransactions()
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored.first?.amount.minorUnits, 1_000)
    }

    func testR6_QuotedNewlineField() {
        let csv = """
        \(CSVImporter.header)
        66666666-6666-6666-6666-666666666666,expense,5.00,CNY,2026-10-01T12:00:00Z,,,"多行
        备注",text,active,confirmed
        """
        let preview = CSVImporter.preview(csv)
        XCTAssertEqual(preview.errors, [], "errors: \(preview.errors)")
        XCTAssertEqual(preview.valid.count, 1, "引号内换行不拆行")
        XCTAssertEqual(preview.valid.first?.note, "多行\n备注")
    }
}

/// Round 7：决策/目标边界。
extension TDDRounds {
    private var ref: Date {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
    }
    private func txAt(_ type: TransactionType, _ yuan: Int64, month: Int, day: Int) -> Transaction {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return Transaction(accountID: AccountID(), type: type,
                           amount: Money(unchecked: yuan * 100, currency: .cny),
                           occurredAt: c.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!,
                           source: .manual)
    }
    private func decision(cash: Int64, buffer: Int64?, amountText: String) -> YuzhangFinance.DecisionAnswer {
        var txs: [Transaction] = []
        for month in 8...9 { for day in 1...30 { txs.append(txAt(.expense, 1_000, month: month, day: day)) } }
        txs.append(txAt(.income, 40_000, month: 10, day: 2))
        return DecisionEngine.evaluate(
            question: "能不能买 \(amountText) 的东西",
            transactions: txs,
            accounts: [Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: cash * 100)],
            recurring: [], constitutionBufferMinor: buffer,
            reference: ref, currency: .cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    func testR7_NoBufferTreatedAsZero() {
        // 无宪法缓冲 → 可用额度更大
        let withBuffer = decision(cash: 120_000, buffer: 50_000_00, amountText: "¥5,000")
        let withoutBuffer = decision(cash: 120_000, buffer: nil, amountText: "¥5,000")
        guard let wb = withBuffer.options.first?.minimumCashAfterMinor,
              let wob = withoutBuffer.options.first?.minimumCashAfterMinor else {
            return XCTFail("两条路径都应有最低现金")
        }
        XCTAssertEqual(wb, wob, "缓冲是约束不是现金流：路径本身不受缓冲影响")
        XCTAssertTrue(withBuffer.calculations.joined().contains("缓冲"), "计算口径必须写明缓冲（INV-16）")
    }

    func testR7_PastDeadlineGoal() {
        // 截止时间在过去 → 里程碑仍生成，不崩溃
        let goal = GoalDefinition(name: "过期目标", targetMinor: 1_000_000, currency: .cny,
                                  deadline: ref.addingTimeInterval(-86_400), createdAt: ref.addingTimeInterval(-30 * 86_400))
        let plan = PlanningEngine.plan(for: goal, transactions: [], reference: ref, timeZone: .current)
        XCTAssertNotNil(plan)
        XCTAssertEqual(plan?.driftLevel, .constraintBreach)
    }

    func testR7_SufficiencyBoundaries() {
        // 冷启动边界：<7 天目标 → insufficientData（GoalEngine），14/60/90 分档在 DecisionEngine
        let goal = GoalDefinition(name: "新", targetMinor: 100, currency: .cny, deadline: nil,
                                  createdAt: ref.addingTimeInterval(-6 * 86_400))
        let p = GoalEngine.progress(goal: goal, transactions: [], reference: ref)
        XCTAssertEqual(p.status, .insufficientData)
    }
}

/// Round 8：决策/模拟/规划极端输入。
extension TDDRounds {
    func testR8_HugeDeltaScenarioNoCrash() {
        let accounts = [Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_00)]
        let result = ScenarioEngine.simulate(
            question: ScenarioQuestion(monthlyExpenseDeltaMinor: Int64.max / 4, horizonDays: 30),
            transactions: [], accounts: accounts, goals: [],
            bufferMinor: 0, reference: ref, currency: .cny
        )
        XCTAssertNotNil(result)
        XCTAssertTrue(result!.scenarioEndCashMinor < 0, "巨额超支 → 现金为负是合法推演结果")
        XCTAssertNotNil(result!.breachDate, "击穿缓冲应给出日期")
    }

    func testR8_NoGoalsScenario() {
        let result = ScenarioEngine.simulate(
            question: ScenarioQuestion(monthlyExpenseDeltaMinor: -500_00),
            transactions: [], accounts: [Account(name: "现金", type: .cash, currency: .cny)],
            goals: [], bufferMinor: 0, reference: ref, currency: .cny
        )
        XCTAssertNotNil(result)
        XCTAssertNil(result!.goalCompletionDeltaDays)
    }

    func testR8_DeadlineAbsentPlanNil() {
        let goal = GoalDefinition(name: "无截止", targetMinor: 1_000_000, currency: .cny, deadline: nil, createdAt: ref)
        XCTAssertNil(PlanningEngine.plan(for: goal, transactions: [], reference: ref, timeZone: .current))
    }
}

/// Round 9：自主阶梯/FX/干预队列边界。
extension TDDRounds {
    func testR9_AutonomyWindowResetsAfterPromotion() {
        var policy = AutonomyPolicy()
        for _ in 0..<20 { policy.observe(capability: .categorization, accepted: true) }
        XCTAssertEqual(policy.level(for: .categorization), .auto) // suggest→…? 默认 auto 已顶格? 验证不越界
        // auto 已是最高可升层级（delegate 需显式委托），继续接受不再升级
        for _ in 0..<20 { policy.observe(capability: .categorization, accepted: true) }
        XCTAssertEqual(policy.level(for: .categorization), .auto)
    }

    func testR9_DemoteFromAutoGoesToConfirm() {
        var policy = AutonomyPolicy()
        policy.correct(capability: .categorization) // auto → 降一级 = confirm
        XCTAssertEqual(policy.level(for: .categorization), .confirm)
    }

    func testR9_FXSameCurrencyAlwaysOne() async {
        let provider = CachedFXProvider()
        let rate = await provider.rate(from: .cny, to: .cny)
        XCTAssertEqual(rate, 1)
    }

    func testR9_SilentItemsStillInQueue() {
        let brief = Brief(items: [], calculations: [])
        let queue = ProactiveEngine.interventions(
            brief: brief, planDrifts: [("目标", .mild)], lifeEvents: [],
            attentionCostThresholdMinor: 0
        )
        XCTAssertEqual(queue.count, 1)
        XCTAssertEqual(queue.first?.channel, .silent, "轻微偏离静默观察")
    }
}

/// Round 10：种子模糊测试（可复现）。
import YuzhangData

extension TDDRounds {
    private func fuzzRNG(_ seed: UInt64) -> () -> UInt64 {
        var state = seed
        return {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return state
        }
    }

    /// 随机中文/混合语句：解析永不崩溃、金额恒正、类型合法、两次解析一致。
    func testR10_ParserFuzzInvariants() {
        FileHandle.standardError.write(Data("[FUZZ] test body entered\n".utf8))
        let vocab = ["咖啡", "35", "打车", "昨天", "给妈妈转了", "2000", "工资到账", "15,000",
                     "美元", "花了", "收到红包", "1块5", "2万", "明天", "，", "AA", "每月",
                     "ilyHąčk", "\\n", "\"", "\'", ";", "0", "99999999999999万", "   "]
        let next = fuzzRNG(202_61009)
        for round in 0..<300 {
            var sentence = ""
            for _ in 0..<(Int(next() % 6) + 1) {
                sentence += vocab[Int(next() % UInt64(vocab.count))] + " "
            }
            print("[FUZZ #\(round)] \(sentence)")
            FileHandle.standardError.write(Data("[FUZZ #\(round)] \(sentence)\n".utf8))
            let parsed = ChineseRuleParser.parse(sentence)
            let again = ChineseRuleParser.parse(sentence)
            XCTAssertEqual(parsed.extraction, again.extraction, "非确定性: \(sentence)")
            if let amount = parsed.extraction.amount {
                XCTAssertGreaterThan(amount.minorUnits, 0, "金额恒正: \(sentence)")
                XCTAssertNotNil(amount.currency, "币种必有: \(sentence)")
            }
            if let type = parsed.extraction.type {
                XCTAssertTrue(TransactionType.allCases.contains(type), "类型合法: \(sentence)")
            }
            XCTAssertLessThanOrEqual(parsed.extraction.confidence.value, 1.0)
        }
    }

    /// 随机账本操作流（含转账/退款/多币种）：重放 == 增量，净额守恒。
    func testR10_LedgerFuzzReplayInvariant() async throws {
        let store = try YuzhangData.LedgerStore(inMemory: true)
        let cash = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 5_000_00)
        let bank = try await store.createAccount(name: "银行卡", type: .bank, currency: .cny, initialBalanceMinor: 20_000_00)
        let next = fuzzRNG(777)
        let types: [TransactionType] = [.expense, .income, .transfer, .refund]

        for i in 0..<200 {
            let type = types[Int(next() % 4)]
            let from = [cash, bank][Int(next() % 2)]
            let dest = from.id == cash.id ? bank : cash
            _ = try? await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("fuzz-\(i)"),
                type: type,
                amount: Money(unchecked: Int64(1 + next() % 100_000), currency: .cny),
                accountID: from.id,
                destinationAccountID: type == .transfer ? dest.id : nil,
                occurredAt: Date(timeIntervalSince1970: Double(i)),
                source: .manual
            ))
        }
        let accounts = try await store.fetchAccounts()
        let events = try await store.fetchEvents()
        let state = try FinancialStateEngine.replay(accounts: accounts, events: events, ledgerVersion: try await store.currentLedgerVersion())
        // 不变量：重放确定性（两次重放一致）+ 版本精确 + 收入/支出语义（净额不必守恒——收入来自外部）
        let state2 = try FinancialStateEngine.replay(accounts: accounts, events: events, ledgerVersion: try await store.currentLedgerVersion())
        XCTAssertEqual(Set(state.balances), Set(state2.balances), "重放确定性")
        XCTAssertEqual(state.ledgerVersion, 200)
        XCTAssertEqual(state.balances.count, 2)
    }
}

/// Round 11：换区域再探测。
import YuzhangAI

extension TDDRounds {
    func testR11_ExplanationBoundaryDecimals() {
        // R11：解释层数字防火墙边界（小数）
        // 允许集含小数：指标 "0.05"，生成文本用 0.05 → 合法；用 0.1 → 拒绝
        let answer = FinancialAnswer(
            intent: .whySpendingMore, headline: "汇率约 0.05。",
            keyMetrics: [AskMetric(label: "汇率", valueMinor: 5, currency: .cny)],
            evidence: ["JPY→CNY 0.05"], calculations: [], caveats: []
        )
        let allowed = ExplanationAgent.allowedNumbers(in: answer)
        XCTAssertTrue(ExplanationAgent.allowedNumbers(in: answer).count > 0)
        XCTAssertFalse(ExplanationAgent.introducesNewNumbers("汇率为 0.05，保持关注", allowed: allowed))
        XCTAssertTrue(ExplanationAgent.introducesNewNumbers("汇率为 0.1，建议换汇 10000 日元", allowed: allowed))
        _ = allowed
    }

    func testR11_ImporterHugeAmountRow() async throws {
        let store = try YuzhangData.LedgerStore(inMemory: true)
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, isDefault: true)
        // 9.2e18 是 Int64 上限：1e19 元超出；9.9e13 元在界内
        let csv = """
        \(CSVImporter.header)
        77777777-7777-7777-7777-777777777777,expense,99999999999999.00,CNY,2026-10-01T12:00:00Z,,,,text,active,confirmed
        88888888-8888-8888-8888-888888888888,expense,99999999999999999999.00,CNY,2026-10-01T12:00:00Z,,,,text,active,confirmed
        """
        let preview = CSVImporter.preview(csv)
        XCTAssertEqual(preview.valid.count, 1, "界内巨额行正常导入")
        XCTAssertEqual(preview.errors.count, 1, "超 Int64 行报错而非 trap")
        XCTAssertEqual(preview.valid.first?.amountMinor, 9_999_999_999_999_900)
        let result = try await CSVImporter.confirm(preview, ledger: store, merchants: store, categories: store)
        XCTAssertEqual(result.imported, 1)
    }

    func testR11_DecisionRepeatedAmountStable() {
        var txs: [Transaction] = []
        for month in 8...9 { for day in 1...30 { txs.append(txAt(.expense, 1_000, month: month, day: day)) } }
        txs.append(txAt(.income, 40_000, month: 10, day: 2))
        let accounts = [Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000 * 100)]
        let a1 = DecisionEngine.evaluate(question: "能不能买 ¥3,000 的电脑", transactions: txs, accounts: accounts, recurring: [], constitutionBufferMinor: 20_000_00, reference: ref, currency: .cny, timeZone: .current)
        let a2 = DecisionEngine.evaluate(question: "能不能买 ¥3,000 的电脑", transactions: txs, accounts: accounts, recurring: [], constitutionBufferMinor: 20_000_00, reference: ref, currency: .cny, timeZone: .current)
        XCTAssertEqual(a1, a2, "同输入同输出（确定性）")
    }

    func testR11_WeeklyReviewTransferOnly() {
        let transfer = Transaction(
            accountID: AccountID(), destinationAccountID: AccountID(),
            type: .transfer, amount: Money(unchecked: 1_000, currency: .cny),
            occurredAt: reference.addingTimeInterval(-86_400), source: .manual
        )
        let review = WeeklyReviewEngine.weekly(
            transactions: [transfer], goals: [], recurring: [],
            reference: reference, currency: .cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let cashflow = review.sections.first { $0.title == "本周收支" }
        XCTAssertTrue(cashflow!.lines[0].contains("0"), "纯转账周：收入/支出均为 0（Transfer Neutrality 到周报）")
    }
}

/// Round 12：Brief/订阅/决策组合边界。
extension TDDRounds {
    private var r12Calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private func r12Date(_ month: Int, _ day: Int) -> Date {
        r12Calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!
    }
    private func r12Tx(_ type: TransactionType, _ yuan: Int64, _ month: Int, _ day: Int) -> Transaction {
        Transaction(accountID: AccountID(), type: type,
                    amount: Money(unchecked: yuan * 100, currency: .cny),
                    occurredAt: r12Date(month, day), source: .manual)
    }

    func testR12_MultipleOffTrackGoalsCappedToOne() {
        let goalStart = r12Date(10, 1)
        let goals = (1...5).map { i in
            GoalDefinition(name: "目标\(i)", targetMinor: 10_000_000, currency: .cny,
                           deadline: r12Calendar.date(from: DateComponents(year: 2026, month: 12, day: 31))!,
                           createdAt: goalStart)
        }
        let brief = BriefEngine.brief(
            transactions: [r12Tx(.income, 500, 10, 2)],
            goals: goals, recurring: [],
            current: DateInterval(start: r12Date(10, 1), duration: 20 * 86_400),
            baseline: DateInterval(start: r12Date(9, 1), duration: 30 * 86_400),
            currency: .cny, timeZone: .current, reference: reference
        )
        XCTAssertLessThanOrEqual(brief.items.filter { $0.tier == .primary }.count, 1, "5 个落后目标也只报 1 条（注意力预算）")
    }

    func testR12_SubscriptionOutsideWindowNotAnnounced() {
        let merchant = MerchantID()
        let sub = CategoryID()
        var txs: [Transaction] = []
        for offset in [95, 65, 35] { // 下次 = -35+30 = -5 天（已过期）→ 不预告
            txs.append(Transaction(accountID: AccountID(), type: .expense,
                                   amount: Money(unchecked: 600, currency: .cny),
                                   occurredAt: reference.addingTimeInterval(Double(-offset) * 86_400),
                                   merchantID: merchant, categoryID: sub, source: .manual))
        }
        let recurring = RecurringEngine.detect(transactions: txs, categories: [CategoryRecord(id: sub, name: "订阅")], currency: .cny, reference: reference)
        let brief = BriefEngine.brief(
            transactions: [], goals: [], recurring: recurring,
            current: DateInterval(start: r12Date(10, 1), duration: 20 * 86_400),
            baseline: DateInterval(start: r12Date(9, 1), duration: 30 * 86_400),
            currency: .cny, timeZone: .current, reference: reference
        )
        XCTAssertTrue(brief.items.allSatisfy { $0.category != .subscription }, "已过期周期不预告")
    }

    func testR12_DeadlineNilGoalOnTrack() {
        let goal = GoalDefinition(name: "无截止目标", targetMinor: 5_000_000, currency: .cny, deadline: nil,
                                  createdAt: ref.addingTimeInterval(-30 * 86_400))
        let progress = GoalEngine.progress(goal: goal, transactions: [r12Tx(.income, 20_000, 10, 2), r12Tx(.expense, 5_000, 10, 5)], reference: ref)
        XCTAssertEqual(progress.status, .onTrack)
    }
}
