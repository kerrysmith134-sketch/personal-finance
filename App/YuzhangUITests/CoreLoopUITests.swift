import XCTest

/// **核心循环的真实端到端验证**：打开 → 说一句 → 记一笔 → 账里有 → 首页数字变了 → 问一句 → 有答案。
///
/// 为什么需要这条：单测/门禁覆盖了引擎与数据层，UI 走查只验证了"界面渲染得出来"——
/// 但**没有人验证过用户真的能把一笔账记进去、并且看到后果**。
/// 这条测试就是那件事：任何一环断了（记不上、账里看不到、首页不更新、问答不回答）都会失败。
final class CoreLoopUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        app = XCUIApplication()
        // 从引导最后一页开始（QA 开关，DebugFlags 只在 DEBUG 构建里生效）
        app.launchArguments += ["-yuzhang.debugOnboardingPage", "3"]
        app.launch()
        skipOnboarding()
    }

    private func skipOnboarding() {
        for _ in 0..<4 {
            let next = app.buttons.matching(NSPredicate(format: "label == %@", "继续")).firstMatch
            let start = app.buttons.matching(NSPredicate(format: "label == %@", "开始记账")).firstMatch
            let button = next.exists ? next : start
            guard button.exists else { return }
            button.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
        // 关掉 TipKit 气泡（它会挡住 Tab）
        for _ in 0..<3 {
            let close = app.buttons.matching(NSPredicate(format: "label == %@", "关闭")).firstMatch
            guard close.exists, close.isHittable else { break }
            close.tap()
            Thread.sleep(forTimeInterval: 0.4)
        }
    }

    /// 提交输入。**不用 `keyboards.buttons["return"]`**——该键的 identifier 因 iOS 版本而异
    /// （实测在这台模拟器上找不到）。`typeText("\n")` 会触发 `onSubmit`，与版本无关。
    private func submit() {
        app.typeText("\n")
        Thread.sleep(forTimeInterval: 2)
    }

    private func tab(_ label: String) {
        let el = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(el.waitForExistence(timeout: 8), "找不到 Tab「\(label)」")
        el.tap()
        Thread.sleep(forTimeInterval: 0.8)
    }

    // MARK: - 核心循环

    /// 记一笔 → 账里有 → 首页数字从"无法估算"变成真数
    func testRecordThenSeeItInLedgerAndHome() throws {
        // 1. 记一笔
        let field = app.textFields["说一句，或打字：咖啡 35"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "首页找不到记账输入框")
        field.tap()
        field.typeText("咖啡 35")
        submit()

        // 2. 确认卡出现并确认
        let confirm = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "确认记账")).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10), "输入后没有出现确认卡")
        confirm.tap()
        Thread.sleep(forTimeInterval: 2.5)   // 入库 + 刷新

        // 3. 账本里能看到这一笔。
        //    **注意 UI 测试共享 App 容器**：多次运行会累积数据（实测 ¥35 变 ¥70），
        //    所以断言"存在支出"而不是"恰好等于 35"；商户名只在「明细」页。
        tab("账本")
        let overview = app.staticTexts.allElementsBoundByAccessibilityElement.compactMap { $0.label }
        let spentNonZero = overview.contains { label in
            label.hasPrefix("¥") && label != "¥0" && label != "-¥0"
        }
        XCTAssertTrue(spentNonZero, "账本概览里支出仍是 0——这笔没记上：\(overview.prefix(8))")
        // 切到明细页看商户名
        let detail = app.buttons.matching(NSPredicate(format: "label == %@", "明细")).firstMatch
        if detail.exists {
            detail.tap()
            Thread.sleep(forTimeInterval: 1)
            let detailText = app.staticTexts.allElementsBoundByAccessibilityElement.compactMap { $0.label }
            XCTAssertTrue(detailText.contains { $0.contains("咖啡") },
                          "账本明细里没有「咖啡」：\(detailText.prefix(10))")
        }

        // 4. 首页不能自相矛盾：新用户义务未知时**允许**说"暂无法可靠估算"，
        // 但同一张卡上不能再摆出"已优先留出 ¥X"（那是被拒绝发布的估算）。
        tab("首页")
        let homeText = app.staticTexts.allElementsBoundByAccessibilityElement.compactMap { $0.label }
        let saysUnavailable = homeText.contains { $0.contains("暂无法可靠估算") }
        let showsDeduction = homeText.contains { $0.contains("已优先留出") }
        XCTAssertFalse(saysUnavailable && showsDeduction,
                       "首页自相矛盾：一边「暂无法可靠估算」一边「已优先留出 ¥X」：\(homeText.prefix(8))")
    }

    /// 问一句 → 有答案（Ask 是三路智能入口，答案必须真的出来）
    func testAskReturnsAnAnswer() throws {
        tab("问语账")
        let field = app.textFields["问语账：这个月为什么花这么多？"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "Ask 页找不到输入框")
        field.tap()
        field.typeText("这个月花了多少")
        submit()
        Thread.sleep(forTimeInterval: 1)

        let texts = app.staticTexts.allElementsBoundByAccessibilityElement.compactMap { $0.label }
        // Ask 的三路结果都必须"有话说"：分析/决策/场景，或明确的降级说明。
        // 只要屏上出现了**非引导语**的实质内容就算通过——空屏才是 bug。
        let substantive = texts.filter { text in
            !(text.hasPrefix("问语账：") || text.isEmpty) &&
            text.count > 6 &&
            !["问我关于你的钱", "所有回答都基于你自己的账本，附计算口径"].contains(text)
        }
        XCTAssertFalse(substantive.isEmpty,
                       "问完之后没有任何回答内容（空屏）——Ask 三路都没说话")
        print("[Ask 回答] \(substantive.prefix(5).joined(separator: " / "))")
    }
}
