import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance
@testable import YuzhangAI

/// 审计 §九「验收标准」：五套独立的 Golden Dataset（不只是验证不崩，而是验证财务结论正确）。
///   1. Ledger & Financial Truth   —— 现金流 / 退款 / 转账中性 / 分类榜
///   2. Financial Forecasting      —— 预测中位数 / 事件驱动现金流 / 校准记分卡
///   3. Personal Model             —— 收入规律 / 月均 / 画像（周末强度）
///   4. Decision & Planning        —— 多目标 / 债务优化 / 安全可花
///   5. Agent Execution & Recovery —— 槽位渲染 / 语义归属 / 防火墙 / 证据保留
///
/// 每个数据集在 `GoldenCases/*.json` 里，可读、可审、可增补（`GOLDEN.md` 记录数量与口径）。
final class GoldenDatasetsTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date { calendar.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 12))! }

    private func load<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "GoldenCases"),
            "Golden 数据集缺失：\(name).json"
        )
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }

    private func parseISO(_ text: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        return try XCTUnwrap(formatter.date(from: text), "ISO 时间格式错误：\(text)")
    }

    // MARK: - 1. Ledger & Financial Truth

    private struct LedgerDataset: Decodable {
        struct Tx: Decodable { let type: String; let amountMinor: Int64; let daysAgo: Int; let category: String? }
        struct Expected: Decodable {
            let incomeMinor: Int64; let expenseMinor: Int64; let netMinor: Int64; let refundMinor: Int64
            let topCategory: String?; let topCategoryMinor: Int64
        }
        struct Case: Decodable { let id: String; let periodDays: Int; let transactions: [Tx]; let expected: Expected }
        let dataset: String
        let cases: [Case]
    }

    func testGoldenLedgerAndFinancialTruth() throws {
        let data = try load("ledger_truth", as: LedgerDataset.self)
        XCTAssertEqual(data.dataset, "Ledger & Financial Truth")
        XCTAssertGreaterThanOrEqual(data.cases.count, 3)
        var failures: [String] = []
        for item in data.cases {
            var categoriesByName: [String: CategoryRecord] = [:]
            var txs: [Transaction] = []
            for tx in item.transactions {
                var categoryID: CategoryID?
                if let name = tx.category {
                    if categoriesByName[name] == nil { categoriesByName[name] = CategoryRecord(name: name) }
                    categoryID = categoriesByName[name]?.id
                }
                let type: TransactionType
                switch tx.type {
                case "income": type = .income
                case "expense": type = .expense
                case "refund": type = .refund
                case "transfer": type = .transfer
                default: type = .expense
                }
                txs.append(Transaction(
                    accountID: AccountID(), type: type,
                    amount: Money(unchecked: tx.amountMinor, currency: cny),
                    occurredAt: reference.addingTimeInterval(-Double(tx.daysAgo) * 86_400),
                    categoryID: categoryID, source: .manual
                ))
            }
            let period = DateInterval(start: reference.addingTimeInterval(-Double(item.periodDays) * 86_400), end: reference)
            let summary = CashflowEngine.cashflow(transactions: txs, period: period, currency: cny)
            if summary.incomeMinor != item.expected.incomeMinor { failures.append("\(item.id) income \(summary.incomeMinor) ≠ \(item.expected.incomeMinor)") }
            if summary.expenseMinor != item.expected.expenseMinor { failures.append("\(item.id) expense \(summary.expenseMinor) ≠ \(item.expected.expenseMinor)") }
            if summary.netMinor != item.expected.netMinor { failures.append("\(item.id) net \(summary.netMinor) ≠ \(item.expected.netMinor)") }
            if summary.refundMinor != item.expected.refundMinor { failures.append("\(item.id) refund \(summary.refundMinor) ≠ \(item.expected.refundMinor)") }
            let slices = SpendingEngine.byCategory(
                transactions: txs, categories: Array(categoriesByName.values), period: period, currency: cny
            )
            if let top = item.expected.topCategory {
                if slices.first?.categoryName != top || slices.first?.totalMinor != item.expected.topCategoryMinor {
                    failures.append("\(item.id) topCategory \(slices.first.map { "\($0.categoryName)/\($0.totalMinor)" } ?? "nil") ≠ \(top)/\(item.expected.topCategoryMinor)")
                }
            } else if !slices.isEmpty {
                failures.append("\(item.id) 不应有分类结果：\(slices.map(\.categoryName))")
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    // MARK: - 2. Financial Forecasting

    private struct ForecastDataset: Decodable {
        struct Event: Decodable { let kind: String; let day: Int; let amountMinor: Int64 }
        struct Record: Decodable { let p10Minor: Int64; let p50Minor: Int64; let p90Minor: Int64; let actualMinor: Int64; let baselineMinor: Int64? }
        struct Case: Decodable {
            let id: String; let kind: String
            let dailyExpenseMinor: Int64?; let historyDays: Int?; let forecastDays: Int?
            let openingCashMinor: Int64?; let variableDailyMinor: Int64?; let horizonDays: Int?; let events: [Event]?
            let records: [Record]?
            struct Expected: Decodable {
                let p50Minor: Int64?
                let minimumCashMinor: Int64?; let minimumDay: Int?; let firstBreachDay: Int?; let endBalanceMinor: Int64?
                let samples: Int?; let reliability: String?; let coveragePercent: Double?; let biasPercent: Double?
                let directionAccuracyPercent: Double?; let intervalFactor: Double?
            }
            let expected: Expected
        }
        let dataset: String
        let cases: [Case]
    }

    func testGoldenFinancialForecasting() throws {
        let data = try load("forecasting", as: ForecastDataset.self)
        var failures: [String] = []
        for item in data.cases {
            switch item.kind {
            case "forecast":
                let daily = item.dailyExpenseMinor ?? 0
                let history = item.historyDays ?? 30
                var txs: [Transaction] = []
                for d in 1...history {
                    txs.append(Transaction(
                        accountID: AccountID(), type: .expense,
                        amount: Money(unchecked: daily, currency: cny),
                        occurredAt: reference.addingTimeInterval(-Double(d) * 86_400), source: .manual
                    ))
                }
                guard let forecast = ForecastEngine.expenseForecast(
                    transactions: txs, reference: reference, lookbackDays: 30,
                    days: item.forecastDays ?? 30, currency: cny, simulations: 1_000
                ) else { failures.append("\(item.id) 应给出预测"); continue }
                if let expected = item.expected.p50Minor, forecast.p50Minor != expected {
                    failures.append("\(item.id) p50 \(forecast.p50Minor) ≠ \(expected)")
                }
                if forecast.p10Minor > forecast.p50Minor || forecast.p50Minor > forecast.p90Minor {
                    failures.append("\(item.id) 分位顺序错误：\(forecast.p10Minor)/\(forecast.p50Minor)/\(forecast.p90Minor)")
                }
            case "event_cashflow":
                let events = (item.events ?? []).map { e -> CashflowEvent in
                    let kind: CashflowEvent.Kind
                    switch e.kind {
                    case "income": kind = .income
                    case "obligation": kind = .obligation
                    case "debtPayment": kind = .debtPayment
                    default: kind = .oneOff
                    }
                    return CashflowEvent(
                        date: reference.addingTimeInterval(Double(e.day) * 86_400),
                        kind: kind, amountMinor: e.amountMinor, label: e.kind, source: .user
                    )
                }
                let sim = EventBasedCashflowSimulator.simulate(
                    openingCashMinor: item.openingCashMinor ?? 0, events: events, assumptions: .base,
                    variableDailyMinor: item.variableDailyMinor ?? 0, bufferMinor: nil,
                    horizonDays: item.horizonDays ?? 30, from: reference, calendar: calendar
                )
                if let expected = item.expected.minimumCashMinor, sim.minimum.balanceMinor != expected {
                    failures.append("\(item.id) minimum \(sim.minimum.balanceMinor) ≠ \(expected)")
                }
                if let day = item.expected.minimumDay {
                    let expectedDate = reference.addingTimeInterval(Double(day) * 86_400)
                    if sim.minimum.date != expectedDate { failures.append("\(item.id) minimumDay \(sim.minimum.date) ≠ \(expectedDate)") }
                }
                if let breach = item.expected.firstBreachDay {
                    let expectedDate = reference.addingTimeInterval(Double(breach) * 86_400)
                    if sim.firstBreachDate != expectedDate { failures.append("\(item.id) breach \(String(describing: sim.firstBreachDate)) ≠ \(expectedDate)") }
                } else if sim.firstBreachDate != nil {
                    failures.append("\(item.id) 不应透支：\(String(describing: sim.firstBreachDate))")
                }
                if let expected = item.expected.endBalanceMinor, sim.endBalanceMinor != expected {
                    failures.append("\(item.id) end \(sim.endBalanceMinor) ≠ \(expected)")
                }
            case "scorecard":
                let records = (item.records ?? []).enumerated().map { index, r in
                    ForecastRecord(
                        id: "golden-\(index)", madeAt: reference.addingTimeInterval(-Double(index + 40) * 86_400),
                        horizonDays: 30, currency: "CNY",
                        p10Minor: r.p10Minor, p50Minor: r.p50Minor, p90Minor: r.p90Minor,
                        baselineMinor: r.baselineMinor, ledgerVersion: 1, inputSnapshot: "golden",
                        modelVersion: ForecastEngine.modelVersion, actualMinor: r.actualMinor,
                        evaluatedAt: reference
                    )
                }
                guard let card = ForecastCalibrator.scorecard(records: records) else {
                    failures.append("\(item.id) 应给出记分卡"); continue
                }
                let expected = item.expected
                if let s = expected.samples, card.samples != s { failures.append("\(item.id) samples \(card.samples) ≠ \(s)") }
                if let r = expected.reliability, card.reliability.rawValue != r { failures.append("\(item.id) reliability \(card.reliability.rawValue) ≠ \(r)") }
                if let c = expected.coveragePercent, abs(card.coveragePercent - c) > 1e-9 { failures.append("\(item.id) coverage \(card.coveragePercent) ≠ \(c)") }
                if let b = expected.biasPercent, abs(card.biasPercent - b) > 0.05 { failures.append("\(item.id) bias \(card.biasPercent) ≠ \(b)") }
                if let d = expected.directionAccuracyPercent {
                    guard let actual = card.directionAccuracyPercent, abs(actual - d) < 0.01 else {
                        failures.append("\(item.id) direction \(String(describing: card.directionAccuracyPercent)) ≠ \(d)"); continue
                    }
                }
                if let f = expected.intervalFactor, abs(card.intervalFactor - f) > 0.01 {
                    failures.append("\(item.id) factor \(card.intervalFactor) ≠ \(f)")
                }
            default:
                failures.append("\(item.id) 未知 kind：\(item.kind)")
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    // MARK: - 3. Personal Model

    private struct PersonalDataset: Decodable {
        struct Income: Decodable { let amountMinor: Int64; let date: String }
        struct Case: Decodable {
            let id: String; let kind: String; let referenceDate: String
            let incomes: [Income]?
            let weeks: Int?; let weekdayMinor: Int64?; let weekendMinor: Int64?
            struct Expected: Decodable {
                let regularity: String?; let hasNextExpectedAt: Bool?; let monthlyAverageWithin: Int64?
                let monthlyAverageTolerance: Int64?; let monthlyAverageIsNil: Bool?; let occurrences: Int?
                let weekendIntensity: Double?; let sufficiency: String?
            }
            let expected: Expected
        }
        let dataset: String
        let cases: [Case]
    }

    func testGoldenPersonalModel() throws {
        let data = try load("personal_model", as: PersonalDataset.self)
        var failures: [String] = []
        for item in data.cases {
            let reference = try parseISO(item.referenceDate)
            switch item.kind {
            case "income":
                let txs = try (item.incomes ?? []).map { income in
                    Transaction(
                        accountID: AccountID(), type: .income,
                        amount: Money(unchecked: income.amountMinor, currency: cny),
                        occurredAt: try parseISO(income.date), source: .manual
                    )
                }
                let income = IncomeIntelligenceEngine.analyze(
                    aggregates: LedgerAggregates(transactions: txs, currency: cny, calendar: calendar),
                    categories: [], reference: reference
                )
                let expected = item.expected
                if let r = expected.regularity, income.regularity.rawValue != r {
                    failures.append("\(item.id) regularity \(income.regularity.rawValue) ≠ \(r)")
                }
                if let hasNext = expected.hasNextExpectedAt, (income.nextExpectedAt != nil) != hasNext {
                    failures.append("\(item.id) hasNextExpectedAt \(income.nextExpectedAt != nil) ≠ \(hasNext)")
                }
                if let within = expected.monthlyAverageWithin {
                    if let avg = income.monthlyAverageMinor {
                        let tolerance = expected.monthlyAverageTolerance ?? 0
                        if abs(avg - within) > tolerance {
                            failures.append("\(item.id) monthlyAverage \(avg) 超出 \(within) ± \(tolerance)")
                        }
                    } else {
                        failures.append("\(item.id) monthlyAverage 为 nil，期望约 \(within)")
                    }
                }
                if let expectNil = expected.monthlyAverageIsNil, (income.monthlyAverageMinor == nil) != expectNil {
                    failures.append("\(item.id) monthlyAverage nil 判断不符：\(String(describing: income.monthlyAverageMinor))")
                }
                if let occurrence = expected.occurrences, income.occurrences != occurrence {
                    failures.append("\(item.id) occurrences \(income.occurrences) ≠ \(occurrence)")
                }
            case "profile":
                let weeks = item.weeks ?? 8
                let weekday = item.weekdayMinor ?? 0
                let weekend = item.weekendMinor ?? 0
                var txs: [Transaction] = []
                for day in 0..<(weeks * 7) {
                    let date = calendar.date(byAdding: .day, value: -(day + 1), to: reference)!
                    let wd = calendar.component(.weekday, from: date)
                    let isWeekend = wd == 1 || wd == 7
                    txs.append(Transaction(
                        accountID: AccountID(), type: .expense,
                        amount: Money(unchecked: isWeekend ? weekend : weekday, currency: cny),
                        occurredAt: date, source: .manual
                    ))
                }
                let profile = PersonalProfileEngine.build(
                    transactions: txs, merchantNames: [:], recurring: [], incomeModel: nil,
                    lookbackDays: 90, reference: reference, currency: cny,
                    timeZone: TimeZone(identifier: "Asia/Shanghai")!
                )
                if let expected = item.expected.weekendIntensity {
                    if let actual = profile.weekendIntensity {
                        if abs(actual - expected) > 0.001 { failures.append("\(item.id) weekendIntensity \(actual) ≠ \(expected)") }
                    } else {
                        failures.append("\(item.id) weekendIntensity 为 nil")
                    }
                }
                if let expected = item.expected.sufficiency, profile.sufficiency != expected {
                    failures.append("\(item.id) sufficiency \(profile.sufficiency) ≠ \(expected)")
                }
            default:
                failures.append("\(item.id) 未知 kind：\(item.kind)")
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    // MARK: - 4. Decision & Planning

    private struct DecisionDataset: Decodable {
        struct Goal: Decodable { let name: String; let targetMinor: Int64; let monthsToDeadline: Int; let savedMinor: Int64 }
        struct Debt: Decodable { let name: String; let balanceMinor: Int64; let annualRatePercent: Double; let minimumPaymentMinor: Int64 }
        struct Case: Decodable {
            let id: String; let kind: String
            let monthlyCapacityMinor: Int64?; let goals: [Goal]?
            let extraMonthlyMinor: Int64?; let debts: [Debt]?
            let availableCashMinor: Int64?; let reliableExpectedIncomeMinor: Int64?
            let expectedObligationsMinor: Int64?; let requiredGoalContributionMinor: Int64?
            let minimumCashBufferMinor: Int64?; let riskAdjustmentMinor: Int64?
            let expectedNeverPaysOff: Bool?
            struct Expected: Decodable {
                let estimate: Int64?
                let feasible: Bool?; let totalRequiredMonthlyMinor: Int64?; let shortfallMinor: Int64?
                let nearAllocatedMinor: Int64?; let farAllocatedMinor: Int64?; let farCompletionMonths: Int?
                let recommended: String?; let avalancheInterestMinor: Int64?; let avalancheMonths: Int?
                let snowballInterestMinor: Int64?; let snowballMonths: Int?
                let baselineInterestMinor: Int64?; let baselineMonths: Int?
                let interestSavedMinor: Int64?; let monthsSaved: Int?
            }
            let expected: Expected?
        }
        let dataset: String
        let cases: [Case]
    }

    func testGoldenDecisionAndPlanning() throws {
        let data = try load("decision_planning", as: DecisionDataset.self)
        var failures: [String] = []
        for item in data.cases {
            switch item.kind {
            case "multi_goal":
                let goals: [GoalProgress] = (item.goals ?? []).map { g in
                    let definition = GoalDefinition(
                        name: g.name, targetMinor: g.targetMinor, currency: cny,
                        deadline: calendar.date(byAdding: .month, value: g.monthsToDeadline, to: reference),
                        createdAt: reference
                    )
                    return GoalProgress(
                        goal: definition, savedMinor: g.savedMinor,
                        remainingMinor: max(0, g.targetMinor - g.savedMinor),
                        percent: Double(g.savedMinor) / Double(g.targetMinor) * 100,
                        requiredMonthlyMinor: g.monthsToDeadline > 0 ? g.targetMinor / Int64(g.monthsToDeadline) : nil,
                        projectedNetPaceMonthlyMinor: nil, status: .onTrack
                    )
                }
                let plan = MultiGoalPlanner.plan(
                    goals: goals, monthlyCapacityMinor: item.monthlyCapacityMinor ?? 0,
                    reference: reference, calendar: calendar
                )
                let expected = item.expected
                if let f = expected?.feasible, plan.feasible != f { failures.append("\(item.id) feasible \(plan.feasible) ≠ \(f)") }
                if let t = expected?.totalRequiredMonthlyMinor, plan.totalRequiredMonthlyMinor != t { failures.append("\(item.id) totalRequired \(plan.totalRequiredMonthlyMinor) ≠ \(t)") }
                if let s = expected?.shortfallMinor, plan.shortfallMinor != s { failures.append("\(item.id) shortfall \(plan.shortfallMinor) ≠ \(s)") }
                if let near = expected?.nearAllocatedMinor, plan.allocations.first(where: { $0.name == "近的" })?.allocatedMonthlyMinor != near {
                    failures.append("\(item.id) near allocation 不符")
                }
                if let far = expected?.farAllocatedMinor, plan.allocations.first(where: { $0.name == "远的" })?.allocatedMonthlyMinor != far {
                    failures.append("\(item.id) far allocation 不符")
                }
                if let months = expected?.farCompletionMonths, plan.allocations.first(where: { $0.name == "远的" })?.projectedCompletionMonths != months {
                    failures.append("\(item.id) far completion 不符")
                }
            case "debt":
                let debts = (item.debts ?? []).map {
                    DebtEngine.DebtObligation(
                        name: $0.name, balanceMinor: $0.balanceMinor,
                        annualRatePercent: $0.annualRatePercent, minimumPaymentMinor: $0.minimumPaymentMinor
                    )
                }
                let outcome = DebtEngine.optimize(debts: debts, extraMonthlyMinor: item.extraMonthlyMinor ?? 0)
                if item.expectedNeverPaysOff == true {
                    if case .neverPaysOff = outcome {} else { failures.append("\(item.id) 应返回 neverPaysOff") }
                    continue
                }
                guard case .plans(let plans) = outcome, let expected = item.expected else {
                    failures.append("\(item.id) 应返回 plans"); continue
                }
                if let r = expected.recommended, plans.recommended.rawValue != r { failures.append("\(item.id) recommended \(plans.recommended.rawValue) ≠ \(r)") }
                if let v = expected.avalancheInterestMinor, plans.avalanche.totalInterestMinor != v { failures.append("\(item.id) avalanche interest \(plans.avalanche.totalInterestMinor) ≠ \(v)") }
                if let v = expected.avalancheMonths, plans.avalanche.monthsToDebtFree != v { failures.append("\(item.id) avalanche months \(plans.avalanche.monthsToDebtFree) ≠ \(v)") }
                if let v = expected.snowballInterestMinor, plans.snowball.totalInterestMinor != v { failures.append("\(item.id) snowball interest \(plans.snowball.totalInterestMinor) ≠ \(v)") }
                if let v = expected.snowballMonths, plans.snowball.monthsToDebtFree != v { failures.append("\(item.id) snowball months \(plans.snowball.monthsToDebtFree) ≠ \(v)") }
                if let v = expected.baselineInterestMinor, plans.baseline.totalInterestMinor != v { failures.append("\(item.id) baseline interest \(plans.baseline.totalInterestMinor) ≠ \(v)") }
                if let v = expected.baselineMonths, plans.baseline.monthsToDebtFree != v { failures.append("\(item.id) baseline months \(plans.baseline.monthsToDebtFree) ≠ \(v)") }
                if let v = expected.interestSavedMinor, plans.interestSavedMinor != v { failures.append("\(item.id) saved \(plans.interestSavedMinor) ≠ \(v)") }
                if let v = expected.monthsSaved, plans.monthsSaved != v { failures.append("\(item.id) monthsSaved \(plans.monthsSaved) ≠ \(v)") }
            case "safe_to_spend":
                let input = SafeToSpendInput(
                    availableCashMinor: item.availableCashMinor,
                    reliableExpectedIncomeMinor: item.reliableExpectedIncomeMinor,
                    expectedObligationsMinor: item.expectedObligationsMinor,
                    requiredGoalContributionMinor: item.requiredGoalContributionMinor,
                    minimumCashBufferMinor: item.minimumCashBufferMinor,
                    riskAdjustmentMinor: item.riskAdjustmentMinor
                )
                let estimate = SafeToSpendEngine.compute(input)
                guard let expected = item.expected?.estimate else { break }
                let value: Int64?
                switch estimate {
                case .exact(let v), .approximate(let v): value = v
                case .insufficientData: value = nil
                }
                if value != expected { failures.append("\(item.id) safeToSpend \(String(describing: value)) ≠ \(expected)") }
            default:
                failures.append("\(item.id) 未知 kind：\(item.kind)")
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    // MARK: - 5. Agent Execution & Recovery

    private struct AgentDataset: Decodable {
        struct Case: Decodable {
            let id: String; let kind: String
            let tool: String
            let output: String?
            let template: String?
            let arguments: [String: String]?
            let composeAnswer: String?
            struct Expected: Decodable {
                let rendered: String?
                let rejected: Bool?
                let reasonContains: String?
                let usedAI: Bool?
                let fallbackReasonContains: String?
                let toolResults: Int?
                let stopReason: String?
            }
            let expected: Expected
        }
        let dataset: String
        let cases: [Case]
    }

    private final class StaticPlanner: AgentPlanner {
        let calls: [ToolCall]
        let answer: String
        init(calls: [ToolCall], answer: String) { self.calls = calls; self.answer = answer }
        func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] { calls }
        func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String { answer }
    }

    func testGoldenAgentExecutionAndRecovery() async throws {
        let data = try load("agent_execution_recovery", as: AgentDataset.self)
        var failures: [String] = []
        for item in data.cases {
            switch item.kind {
            case "render":
                let annotated = AnswerSlotAnnotator.annotate([
                    ToolResult(call: ToolCall(tool: item.tool), output: item.output ?? "{}", isError: false)
                ])
                // 模板里用 §name 指定"按字段后缀挑槽位"（如 {{expense}} → month_expense_minor）
                var template = item.template ?? ""
                // 把 {{word}} 换成对应槽位的 {{nN}}（字段以 _word_minor 结尾或等于 word）
                let slotsBySuffix: [(String, AgentAnswerSlot)] = annotated.slots.map { ($0.key, $0.value) }
                let regex = try NSRegularExpression(pattern: #"\{\{([a-z_]+)\}\}"#)
                let ns = template as NSString
                let matches = regex.matches(in: template, range: NSRange(location: 0, length: ns.length))
                for match in matches.reversed() {
                    let word = ns.substring(with: match.range(at: 1))
                    let slot = slotsBySuffix.first { $0.1.path.hasSuffix("_\(word)_minor") || $0.1.path.hasSuffix(".\(word)") }
                    if let slot {
                        let range = Range(match.range, in: template)!
                        template.replaceSubrange(range, with: "{{\(slot.0)}}")
                    }
                }
                do {
                    let rendered = try AnswerSlotRenderer.render(
                        ExplanationResponse(headline: template, detail: ""), slots: annotated.slots
                    ).headline
                    let claims = EvidenceBinder.claims(from: annotated.slots, ledgerVersion: 1, currency: "CNY")
                    let violations = ClaimConsistencyChecker.violations(in: rendered, claims: claims)
                    if item.expected.rejected == true {
                        if violations.isEmpty {
                            failures.append("\(item.id) 应被语义检查拒绝，实际渲染为：\(rendered)")
                        }
                        continue
                    }
                    if !violations.isEmpty { failures.append("\(item.id) 不应有语义违规：\(violations)") }
                    if let expected = item.expected.rendered, rendered != expected {
                        failures.append("\(item.id) rendered \(rendered) ≠ \(expected)")
                    }
                } catch {
                    let text = String(describing: error)
                    if item.expected.rejected == true {
                        if let contains = item.expected.reasonContains, !text.contains(contains) {
                            failures.append("\(item.id) 拒绝原因不含「\(contains)」：\(text)")
                        }
                    } else {
                        failures.append("\(item.id) 不应抛错：\(text)")
                    }
                }
            case "orchestrator":
                let args = item.arguments ?? [:]
                let tool = AgentTool(name: item.tool, description: "golden", arguments: Array(args.keys)) { a in
                    // echo：把参数原样作为 JSON 输出
                    let body = a.keys.sorted().map { "\"\($0)\":\($0 == "v" ? (a[$0] ?? "0") : "\"\(a[$0] ?? "")\"")" }.joined(separator: ",")
                    return "{" + body + "}"
                }
                let outcome = await AgentOrchestrator.run(
                    question: "golden", availableTools: [tool],
                    planner: StaticPlanner(calls: [ToolCall(tool: item.tool, arguments: args)], answer: item.composeAnswer ?? ""),
                    checkpointKey: "golden-\(item.id)"
                )
                if let expected = item.expected.usedAI, outcome.turn.usedAI != expected {
                    failures.append("\(item.id) usedAI \(outcome.turn.usedAI) ≠ \(expected)")
                }
                if let expected = item.expected.fallbackReasonContains {
                    if outcome.turn.fallbackReason?.contains(expected) != true {
                        failures.append("\(item.id) fallbackReason \(outcome.turn.fallbackReason ?? "nil") 不含 \(expected)")
                    }
                }
                if let expected = item.expected.toolResults, outcome.turn.toolResults.count != expected {
                    failures.append("\(item.id) toolResults \(outcome.turn.toolResults.count) ≠ \(expected)")
                }
                if let expected = item.expected.stopReason, outcome.stopReason.rawValue != expected {
                    failures.append("\(item.id) stopReason \(outcome.stopReason.rawValue) ≠ \(expected)")
                }
            default:
                failures.append("\(item.id) 未知 kind：\(item.kind)")
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }
}
