import XCTest
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangAI

/// **工具契约测试**：注册表里每一个给模型用的工具都要有一条。
///
/// 为什么必须成体系：工具的返回值是**数字防火墙的允许集合来源**——
/// 工具输出坏掉（少字段、非法 JSON、空对象）时，模型复述真实数字会被判成幻觉、
/// 整条回答被丢弃，而用户在界面上只会看到"AI 没回答"，完全看不到根因。
/// `get_budgets` 就曾因为一个转义的 `\\(` 输出字面垃圾 JSON，而且**从无任何测试**。
/// 所以这里的纪律是：**注册表里的名字，必须在这个文件里被验证过**（由
/// `testEveryRegisteredToolHasAContractTest` 强制）。
final class AgentToolContractTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))! }

    // MARK: 夹具

    private func account() -> Account {
        Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 2_000_000)
    }

    private func transactions(accountID: AccountID) -> [Transaction] {
        var txs: [Transaction] = []
        txs.append(Transaction(accountID: accountID, type: .income,
                               amount: Money(unchecked: 1_500_000, currency: cny),
                               occurredAt: reference.addingTimeInterval(-5 * 86_400), source: .manual))
        for day in 1...10 {
            txs.append(Transaction(accountID: accountID, type: .expense,
                                   amount: Money(unchecked: 8_000, currency: cny),
                                   occurredAt: reference.addingTimeInterval(-Double(day) * 86_400),
                                   source: .manual))
        }
        return txs
    }

    /// 完整夹具：目标 / 预测 / 画像 / 资产表 / 现金流 / 预算 全都有值，
    /// 这样才能真正走到每个工具的"成功分支"，而不是只测到"不可用"。
    ///
    /// 一律**用真实引擎构造**（而不是手搓结构体）：这样契约测试同时验证了
    /// "引擎产物喂进工具"这条链路，而不是我臆想出来的一个理想输入。
    private func snapshot(withBudget: Bool = true) -> AgentSnapshot {
        let account = account()
        let txs = transactions(accountID: account.id)
        let categories = Self.categories
        let goal = GoalDefinition(name: "旅行基金", targetMinor: 3_000_000, currency: cny,
                                  deadline: nil, createdAt: reference.addingTimeInterval(-60 * 86_400))
        let goals = [(goal, GoalEngine.progress(goal: goal, transactions: txs, reference: reference))]
        let sheet = BalanceSheetEngine.sheet(accounts: [account], balances: [:],
                                             monthlyAverageExpenseMinor: 240_000, bufferMinor: nil)
        let profile = PersonalProfileEngine.build(
            transactions: txs, merchantNames: [:], recurring: [], incomeModel: nil,
            lookbackDays: 90, reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let timeline = CashFlowTimelineEngine.project(
            accounts: [account], transactions: txs, recurring: [],
            expectedIncomeMinor: nil, incomeDueDate: nil, bufferMinor: nil,
            days: 30, reference: reference, currency: cny, calendar: calendar
        )
        let budgets = withBudget
            ? BudgetEngine.statuses(
                transactions: txs, categories: categories,
                budgets: [CategoryBudget(categoryID: categories[0].id, monthlyMinor: 300_000)],
                reference: reference, currency: cny, calendar: calendar
              )
            : []
        return AgentSnapshot(
            transactions: txs, categories: categories, accounts: [account],
            goals: goals, recurring: [],
            incomeModel: nil,
            forecast: ExpenseForecast(p10Minor: 100_000, p50Minor: 120_000, p90Minor: 150_000,
                                      currency: cny, days: 30, basedOnDays: 10,
                                      seed: 42, modelVersion: "test-1",
                                      inputSnapshot: "test", simulations: 10_000),
            profile: profile,
            sheet: sheet,
            timeline: timeline,
            bufferMinor: nil,
            budgetStatuses: budgets,
            merchantNames: [:],
            reference: reference, timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            availableCashMinor: 0,
            dataCompleteness: .complete,
            verifiedView: VerifiedLedgerView(
                accounts: [account], transactions: txs, events: [],
                categories: categories, beneficiaryTags: [],
                ledgerVersion: 1, ledgerGeneration: 0, analysisVersion: 0,
                integrity: .clean
            )
        )
    }

    private static let categories = [
        CategoryRecord(name: "餐饮", kind: .expense),
        CategoryRecord(name: "交通", kind: .expense),
    ]

    private func tool(_ name: String, _ snapshot: AgentSnapshot? = nil) throws -> AgentTool {
        let registry = AgentTools.registry(for: snapshot ?? self.snapshot())
        return try XCTUnwrap(registry.first { $0.name == name }, "注册表里没有工具 \(name)")
    }

    /// 工具输出必须是**合法 JSON 对象**。这一条最基础，也最容易被插值错误破坏。
    @discardableResult
    private func assertValidJSON(_ output: String, _ name: String,
                                 file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let data = try XCTUnwrap(output.data(using: .utf8), "输出不是 UTF-8: \(name)", file: file, line: line)
        let object = try JSONSerialization.jsonObject(with: data)
        return try XCTUnwrap(object as? [String: Any],
                             "\(name) 的输出不是 JSON 对象：\(output)", file: file, line: line)
    }

    // MARK: 逐工具契约

    func testGetFinancialState() throws {
        let json = try assertValidJSON(try tool("get_financial_state").handler([:]), "get_financial_state")
        XCTAssertNotNil(json["net_worth_minor"])
        XCTAssertNotNil(json["liquid_minor"])
        XCTAssertNotNil(json["liabilities_minor"])
        XCTAssertNotNil(json["health"], "健康度必须给出，否则模型只能编")
    }

    func testGetCashflow() throws {
        let json = try assertValidJSON(try tool("get_cashflow").handler([:]), "get_cashflow")
        // 夹具里唯一一笔收入 15,000 元；10 天各 80 元支出 → 800 元
        XCTAssertEqual(json["month_income_minor"] as? Int, 1_500_000)
        XCTAssertEqual(json["month_expense_minor"] as? Int, 80_000)
        XCTAssertEqual(json["month_net_minor"] as? Int, 1_420_000)
    }

    func testGetSpending() throws {
        let json = try assertValidJSON(try tool("get_spending").handler([:]), "get_spending")
        XCTAssertNotNil(json["categories"], "分类结构必须存在（空也要是数组）")
        XCTAssertNotNil(json["top_merchants"])
    }

    func testGetGoals() throws {
        let json = try assertValidJSON(try tool("get_goals").handler([:]), "get_goals")
        XCTAssertEqual(json["count"] as? Int, 1)
        let goals = try XCTUnwrap(json["goals"] as? [[String: Any]])
        XCTAssertEqual(goals.first?["name"] as? String, "旅行基金")
        XCTAssertNotNil(goals.first?["progress_percent"])
        XCTAssertEqual(goals.first?["target_minor"] as? Int, 3_000_000)
    }

    func testGetForecast() throws {
        let json = try assertValidJSON(try tool("get_forecast").handler([:]), "get_forecast")
        XCTAssertEqual(json["p10_minor"] as? Int, 100_000)
        XCTAssertEqual(json["p50_minor"] as? Int, 120_000)
        XCTAssertEqual(json["p90_minor"] as? Int, 150_000)

        // 数据不足时必须**如实说不可用**，而不是给三个 0 让模型当成"预测为零"
        let unavailable = try assertValidJSON(
            try tool("get_forecast", snapshotWithoutForecast()).handler([:]), "get_forecast(空)"
        )
        XCTAssertEqual(unavailable["available"] as? Bool, false)
        XCTAssertNil(unavailable["p50_minor"])
    }

    func testGetCashTimeline() throws {
        let json = try assertValidJSON(try tool("get_cash_timeline").handler([:]), "get_cash_timeline")
        XCTAssertNotNil(json["minimum_minor"])
        XCTAssertNotNil(json["minimum_date"])
        XCTAssertNotNil(json["end_minor"])
        // 没有击穿就是 null，不能编一个日期
        XCTAssertTrue(json["breach_date"] is NSNull)
    }

    func testGetProfile() throws {
        let json = try assertValidJSON(try tool("get_profile").handler([:]), "get_profile")
        XCTAssertNotNil(json["monthly_avg_expense_minor"])
        XCTAssertNotNil(json["sufficiency"])
        // 画像必须能说清"数据够不够"，这是它敢不敢下结论的前提
        XCTAssertFalse((json["sufficiency"] as? String ?? "").isEmpty)
    }

    /// 回归：`get_budgets` 曾因源码里写成 `\\(json)`（转义反斜杠）而输出字面垃圾 JSON。
    /// 这条断言**同时**守住"是合法 JSON"和"真的带上了预算数字"。
    func testGetBudgetsCarriesRealNumbers() throws {
        let json = try assertValidJSON(try tool("get_budgets").handler([:]), "get_budgets")
        let budgets = try XCTUnwrap(json["budgets"] as? [[String: Any]], "budgets 必须是数组")
        XCTAssertEqual(budgets.count, 1)
        XCTAssertEqual(budgets.first?["category"] as? String, "餐饮")
        let budget = try XCTUnwrap(budgets.first?["budget_minor"] as? Int)
        let spent = try XCTUnwrap(budgets.first?["spent_minor"] as? Int)
        let remaining = try XCTUnwrap(budgets.first?["remaining_minor"] as? Int)
        XCTAssertEqual(budget, 300_000)
        XCTAssertEqual(remaining, max(0, budget - spent), "剩余必须等于 预算 − 已花（同口径）")

        let empty = try assertValidJSON(try tool("get_budgets", snapshot(withBudget: false)).handler([:]), "get_budgets(空)")
        XCTAssertEqual(empty["available"] as? Bool, false)
    }

    func testGetBudgetsPaceIsASingleJSONToken() throws {
        // pace 是枚举名，必须是一个合法的 JSON 字符串（曾经整段 JSON 都是坏的）
        let output = try tool("get_budgets").handler([:])
        XCTAssertTrue(output.contains("\"pace\":\""), "pace 必须是带引号的 JSON 字符串：\(output)")
    }

    // MARK: 带参数的工具：边界与拒绝

    func testCalculateScenarioAcceptsNumberAndRejectsGarbage() throws {
        let tool = try tool("calculate_scenario")
        let ok = try assertValidJSON(tool.handler(["amount_yuan": "-500"]), "calculate_scenario")
        XCTAssertNotNil(ok["after_end_minor"])

        for bad in ["", "abc", "0", "nan", "inf", "1e30"] {
            let json = try assertValidJSON(tool.handler(["amount_yuan": bad]), "calculate_scenario(\(bad))")
            XCTAssertNotNil(json["error"], "非法参数 \(bad) 必须返回 error，而不是崩或编造")
        }
    }

    func testCalculateDebtAcceptsNumberAndRejectsGarbage() throws {
        let tool = try tool("calculate_debt")
        let ok = try assertValidJSON(
            tool.handler(["principal_yuan": "1000000", "annual_rate_percent": "4.1", "months": "360"]),
            "calculate_debt"
        )
        XCTAssertNotNil(ok["monthly_payment_minor"])
        XCTAssertNotNil(ok["total_interest_minor"])

        // 提前还款可选参数
        let withPrepay = try assertValidJSON(
            tool.handler(["principal_yuan": "1000000", "annual_rate_percent": "4.1",
                          "months": "360", "prepay_yuan": "200000"]),
            "calculate_debt(prepay)"
        )
        XCTAssertNotNil(withPrepay["interest_saved_minor"])

        // 越界/畸形参数必须被拒绝而不是 trap（曾经 Int64(Double) 会崩）
        for bad in ["1e30", "nan", "inf", "-1", ""] {
            let json = try assertValidJSON(
                tool.handler(["principal_yuan": bad, "annual_rate_percent": "4.1", "months": "360"]),
                "calculate_debt(\(bad))"
            )
            XCTAssertNotNil(json["error"], "非法本金 \(bad) 必须返回 error")
        }
        for badRate in ["nan", "inf", "abc", ""] {
            let json = try assertValidJSON(
                tool.handler(["principal_yuan": "1000000", "annual_rate_percent": badRate, "months": "360"]),
                "calculate_debt(rate=\(badRate))"
            )
            XCTAssertNotNil(json["error"], "非法利率 \(badRate) 必须返回 error")
        }
    }

    // MARK: 结构性门禁

    /// 注册表里的**每一个**工具名都必须在本文件里出现过——防止新增工具时又漏测。
    func testEveryRegisteredToolHasAContractTest() throws {
        let registered = AgentTools.registry(for: snapshot()).map(\.name)
        XCTAssertFalse(registered.isEmpty, "注册表不该为空")
        let source = try String(contentsOfFile: #filePath, encoding: .utf8)
        let missing = registered.filter { !source.contains("\"\($0)\"") }
        XCTAssertTrue(missing.isEmpty,
                      "这些工具没有契约测试（工具输出是数字防火墙的允许集合来源，坏了会让回答被整条丢弃）：\(missing)")
    }

    /// 每个工具的输出都必须是合法 JSON 对象——一次性扫全部，避免逐个漏掉。
    func testAllToolsEmitValidJSONObjects() throws {
        for tool in AgentTools.registry(for: snapshot()) {
            let output = tool.handler([:])
            try assertValidJSON(output, tool.name)
        }
    }

    // MARK: 辅助

    private func snapshotWithoutForecast() -> AgentSnapshot {
        var s = snapshot()
        s.forecast = nil
        return s
    }
}
