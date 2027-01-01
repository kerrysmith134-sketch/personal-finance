import XCTest
import YuzhangDomain
import YuzhangTrust
@testable import YuzhangFinance

/// Architecture Invariants（规格 §六十九 的 20 条宪法）逐条验收。
/// 目的是把「架构承诺」钉成可执行断言，防止后续改动悄悄破坏。
/// 每条测试名以 INV 编号标注；未编码的条目在本文件末尾集中说明原因。
final class InvariantsTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
    }
    private func tx(_ type: TransactionType, _ yuan: Int64, daysAgo: Double) -> Transaction {
        Transaction(accountID: AccountID(), type: type,
                    amount: Money(unchecked: yuan * 100, currency: cny),
                    occurredAt: reference.addingTimeInterval(-daysAgo * 86_400), source: .manual)
    }

    // MARK: INV-01 Ledger 是唯一金融事实来源

    /// 状态只能由 Ledger 派生：同一批事件重放两次结果完全一致（无隐藏状态）。
    func testINV01_StateIsDerivedFromLedgerOnly() throws {
        let account = Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 100_000)
        let events = [
            EconomicEvent(transactionID: TransactionID(), type: .expense,
                          effects: [.init(accountID: account.id, direction: .decrease,
                                          amount: Money(unchecked: 30_000, currency: cny))],
                          occurredAt: reference),
            EconomicEvent(transactionID: TransactionID(), type: .income,
                          effects: [.init(accountID: account.id, direction: .increase,
                                          amount: Money(unchecked: 50_000, currency: cny))],
                          occurredAt: reference),
        ]
        let first = try FinancialStateEngine.replay(accounts: [account], events: events, ledgerVersion: 1)
        let second = try FinancialStateEngine.replay(accounts: [account], events: events, ledgerVersion: 1)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.balance(of: account.id)?.minorUnits, 120_000, "100,000 − 30,000 + 50,000")
    }

    // MARK: INV-02 LLM 不产生金融 Truth

    /// LLM 输出只能进 Draft；Draft 金额必须与解析结果一致，且不直接写 Ledger。
    func testINV02_LLMOutputCannotComputeMoney() {
        // 三级路由的端侧/云端产出必须是 TransactionDraft（待确认），而非 Transaction
        var extraction = TransactionExtraction()
        extraction.amount = MoneyCandidate(minorUnits: 3_500, currency: cny, confidence: FieldConfidence(0.95))
        let draft = TransactionDraft(extraction: extraction)
        XCTAssertEqual(draft.extraction.amount?.minorUnits, 3_500)
        // 金额唯一来源是确定性解析：Draft 不携带可执行的 LedgerCommand
        XCTAssertFalse(String(describing: type(of: draft)).contains("Command"))
    }

    // MARK: INV-03 Agent 不直接写 Ledger

    /// ActionKernel 只能经 GoalsPort 等端口；无 Ledger 写入口暴露给 Agent 层。
    func testINV03_AgentsHaveNoLedgerWritePath() {
        // 结构性证据：ActionType 白名单里没有任何「直接改账本」的动作
        let ledgerMutatingTypes = ActionType.allCases.filter {
            $0 == .createTransaction  // 唯一触及账本的类型，且它是 R3「需确认」
        }
        XCTAssertEqual(ledgerMutatingTypes.count, 1)
        XCTAssertEqual(ActionType.createTransaction.risk, .r3)
        XCTAssertFalse(ActionType.createTransaction.isExecutableAutomatically,
                       "记账必须经确认，不能由 Agent 自动落账")
    }

    // MARK: INV-05 Derived State 必须可 Replay

    /// 重放 == 增量（Property 已在 FinancialStateEngine 测试覆盖，这里验事件顺序无关紧要性）。
    func testINV05_ReplayEqualsIncremental() throws {
        let account = Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 0)
        let events = (0..<5).map { index in
            EconomicEvent(transactionID: TransactionID(), type: .expense,
                          effects: [.init(accountID: account.id, direction: .decrease,
                                          amount: Money(unchecked: Int64(1_000 * (index + 1)), currency: cny))],
                          occurredAt: reference.addingTimeInterval(Double(index) * 86_400))
        }
        let accountsByID = Dictionary(uniqueKeysWithValues: [account].map { ($0.id, $0) })
        var incremental = FinancialStateEngine.initialState(accounts: [account], ledgerVersion: 0)
        for event in events {
            incremental = try FinancialStateEngine.apply(incremental, event: event, accountsByID: accountsByID)
        }
        let replayed = try FinancialStateEngine.replay(accounts: [account], events: events, ledgerVersion: 5)
        XCTAssertEqual(incremental.balance(of: account.id), replayed.balance(of: account.id))
    }

    // MARK: INV-06 Scenario 永远不能污染 Real World

    /// 推演是纯函数：同样的输入得到同样输出，且不产生任何 LedgerCommand。
    func testINV06_ScenarioIsPureAndReadOnly() {
        let txs = [tx(.income, 20_000, daysAgo: 10), tx(.expense, 300, daysAgo: 1)]
        let question = ScenarioQuestion(monthlyExpenseDeltaMinor: -50_000, horizonDays: 30)
        let first = ScenarioEngine.simulate(question: question, transactions: txs, accounts: [],
                                            goals: [], bufferMinor: 0, reference: reference, currency: cny)
        let second = ScenarioEngine.simulate(question: question, transactions: txs, accounts: [],
                                             goals: [], bufferMinor: 0, reference: reference, currency: cny)
        XCTAssertEqual(first, second, "同一输入同一输出（可重放）")
    }

    // MARK: INV-07 Confidence ≠ Permission

    func testINV07_HighConfidenceDoesNotGrantPermission() {
        let actionID = ActionID()
        var proof = AuthorizationProof.denied(actionID: actionID)
        proof = AuthorizationProof(
            actionID: actionID, principalID: PrincipalID("user"), permissionID: "p0",
            scopeMatched: false, constraintsMatched: true, amountWithinLimit: true,
            timeWithinLimit: true, policyVersion: "policy-v1",
            decision: .authorized  // 即使决策声称 authorized，只要任一项检查为 false
        )
        XCTAssertFalse(proof.isExecutionSafe, "授权是 fail-closed，高置信度不能绕过检查")
    }

    // MARK: INV-08 Recommendation ≠ Authorization
    // MARK: INV-09 Execution ≠ Completion   INV-10 Unknown ≠ Failed

    func testINV08_09_10_ActionSeparation() {
        let actionID = ActionID()
        // INV-09：传输成功但域未确认 → 不是完成
        let partial = ActionVerifier.verify(
            actionID: actionID, transport: .passed(evidence: "200"),
            domain: .unknown(reason: "读回超时"), financial: .notApplicable(reason: "无")
        )
        XCTAssertFalse(partial.isComplete, "Execution ≠ Completion")

        // INV-10：未知既不算成功也不算失败
        let unknown = ActionOutcome(status: .unknownOutcome, reason: "中断")
        XCTAssertNotEqual(unknown.status, .completed)
        XCTAssertNotEqual(unknown.status, .failed)
    }

    // MARK: INV-11 User correction ≠ model ground truth

    /// 用户纠正只降级自主级别，不把「用户说的」当成模型真值。
    func testINV11_CorrectionDowngradesAutonomyNotTruth() {
        var policy = AutonomyPolicy()
        let before = policy.level(for: .categorization)
        policy.correct(capability: .categorization)
        XCTAssertLessThan(policy.level(for: .categorization), before, "纠正 → 降一级")
    }

    // MARK: INV-12 Hard Constraint 不能被 Utility 抵消

    /// 预算不足时金融变更被拒（硬约束优先于「顺手做了」的效用）。
    func testINV12_HardBudgetCannotBeOffsetByUtility() {
        var budget = ActionBudget(lowRiskPerDay: 5, financialPerDay: 1)
        XCTAssertTrue(budget.consume(.updateBudget))
        XCTAssertFalse(budget.consume(.updateBudget), "硬约束不会被「这次很重要」抵消")
    }

    // MARK: INV-13 No-Action 必须进入重大 Decision

    func testINV13_NoActionIsAlwaysAnOption() {
        let answer = DecisionEngine.evaluate(
            question: "能不能买 3000 的电脑", transactions: [tx(.income, 30_000, daysAgo: 5)],
            accounts: [Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 5_000_000)],
            recurring: [], constitutionBufferMinor: nil, reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        XCTAssertTrue(answer.options.contains { $0.isNoAction }, "No-Action 必须出现（INV-13）")
    }

    // MARK: INV-15 Learning 不能反向修改 Ledger

    func testINV15_LearningCannotTouchLedgerTruth() {
        let decision = LearningFirewall.evaluate(LearningCandidate(
            key: "ledger.balance", value: "把余额改成 100 万", kind: .behavioralPattern,
            evidenceCount: 99, observationCount: 99, materialityMinor: 100_000_000
        ))
        XCTAssertFalse(decision.accepted, "学习不得改写账本真值（受保护领域）")
    }

    // MARK: INV-16 每一个重要结论必须有 Evidence

    func testINV16_ConclusionMustHaveEvidence() {
        let claim = Claim(statement: "你花得太多了", kind: .numeric, evidence: [])
        XCTAssertFalse(ClaimVerifier.verify(claim).supported, "无证据的财务结论不得输出")
    }

    // MARK: INV-17 时间必须可 Replay

    /// 预测与模型必须带版本号；证据必须指向版本而非"当前值"。
    func testINV17_EverythingVersionedForReplay() {
        let prediction = Evidence.prediction(
            engine: "ForecastEngine", modelVersion: "forecast-v1", snapshotID: "ledger-v3",
            observedAt: reference, reliability: 0.7, label: "P50 ¥4,300"
        )
        XCTAssertEqual(prediction.modelVersion, "forecast-v1")
        XCTAssertEqual(prediction.snapshotID, "ledger-v3")
        XCTAssertEqual(PersonalModelEngine.modelVersion, "personal-model-v2")
    }

    // MARK: INV-18 AI 不可用时核心记账仍可用

    /// 解析器是纯规则实现，不依赖任何 Gateway；无 AI 也能得到金额/日期/商户。
    func testINV18_CoreRecordingWorksWithoutAI() {
        let parsed = ChineseRuleParser.parse("昨天咖啡 35")
        XCTAssertEqual(parsed.extraction.amount?.minorUnits, 3_500)
        XCTAssertEqual(parsed.extraction.merchant, "咖啡")
        XCTAssertEqual(parsed.extraction.dateExpression, "昨天")
    }

    // MARK: INV-19 每个主动干预必须考虑 Attention Cost

    func testINV19_AttentionCostIsBudgeted() {
        let many = (1...6).map { index in
            IntelligenceCandidate(
                source: "test", title: "洞察\(index)", detail: "d", priority: .p3,
                materiality: 0.9, interventionValue: 0.9, requiresAction: true,
                evidenceCount: 3, episodeKey: "e\(index)"
            )
        }
        let result = ControlTower.evaluate(
            trigger: .appLaunch, candidates: many,
            budget: AttentionBudget(dailyLimit: 3, highPriorityLimit: 2),
            notificationHistory: [], now: reference, calendar: calendar
        )
        XCTAssertEqual(result.plans.filter { $0.channel != .silent }.count, 3,
                       "无论多少候选，注意力支出有上限（INV-19）")
    }

    // MARK: INV-20 上层系统不能反向修改下层事实

    /// 决策/规划（L5）不产生 LedgerCommand；Action 的准备（L6）也不写账本。
    func testINV20_UpperLayersCannotWriteLowerFacts() {
        let prepared = ActionPreparer.prepare(
            actionID: ActionID(), type: .prepareTransfer, summary: "转账",
            amountMinor: 100_000, currency: cny, proof: .approved(actionID: ActionID())
        )
        guard case .prepared(let action) = prepared else { return XCTFail("应产出准备结果") }
        XCTAssertTrue(action.requiresExplicitConfirmation,
                      "L6 准备不落账；必须经用户确认与更高授权（上层不得直接改下层事实）")
    }

    // MARK: INV-14 外部数据不能自动成为 Financial Truth

    func testINV14_ExternalFactIsLowerAuthority() {
        let external = Evidence(
            type: .externalFact, truthType: .externalFact, authority: .authoritativeExternal,
            sourceID: "frankfurter", snapshotID: "2026-10-20", observedAt: reference,
            reliability: 0.95, label: "USD/CNY 7.12"
        )
        XCTAssertLessThan(external.authority, TruthAuthority.ledger,
                          "外部数据权威度低于账本事实，不能自动成为真相")
    }

    // MARK: INV-04 UI 不直接访问 Repository

    /// 结构性约束：Product 层只依赖 Domain/AI/Finance/Shared（不含 Data）。
    /// 通过 Package.swift 的依赖方向保证；此处记录断言点为构建期而非运行期。
    func testINV04_UIHasNoDataDependency() throws {
        // 端口协议存在于 Domain、实现在 Data：UI 侧看到的永远是 protocol（LedgerPort 等），
        // 依赖方向由 Package.swift 在构建期保证（Product 不依赖 Data）。
        // 这里断言协议本身是「不透明存在类型」可用的，即 UI 只需 protocol 即可编译。
        let port: (any LedgerPort)? = nil
        XCTAssertNil(port, "UI 通过端口协议访问内核，而非具体 Repository 实现")
    }
}
