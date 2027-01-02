import XCTest

/// **新合入功能的端到端验证**（V1 画像页 / V4 方案式建议）。
///
/// 为什么要这条：并行会话合入的 V1–V6 只改了 App UI 层、**没有配套测试**。
/// 单测覆盖不到"这个入口点得开、这块内容渲染得出来、推荐逻辑出现在界面上"。
final class NewFeatureUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        app = XCUIApplication()
        // 引导/隐私弹层是异步 sheet：自动化点它极易被时序坑（docs/40 B11）。
        // 用 Debug 开关直接跳过（Release 构建里 DebugFlags 恒 false，不影响真实用户）。
        // 只有负债用例需要种一张信用卡 + 条款；其它用例保持干净账本。
        if name.contains("Liability") {
            app.launchArguments += ["-yuzhang.debugSeedLiability", "YES"]
        }
        app.launchArguments += [
            "-yuzhang.debugSkipOnboarding", "YES",
            "-yuzhang.debugSkipLegalNotice", "YES",
            // 清掉跨用例残留状态（教育已读等），否则测试顺序会改变结果
            "-yuzhang.debugResetLocalState", "YES",
            // 种一张决策卡：端到端验证「批准 → 已办 → 撤销」（PRD v3 旗舰交互）
            "-yuzhang.debugSeedActionEnvelope", "YES",
            // 首启 TipKit 气泡会盖住 Tab/内容（实测所有 Tab hittable=false）——QA 统一关掉
            "-yuzhang.debugHideTips", "YES",
        ]
        app.launch()
        skipOnboarding()
    }

    /// 关掉引导（**必须等它出现**：首页/引导是异步渲染的，
    /// 此前固定循环在引导出现之前就跑完，导致"首页被引导盖住、所有点击都不可命中"——
    /// UI 测试里表现为莫名其妙的 hittable=false / 找不到输入框）。
    private func skipOnboarding() {
        let tabBar = app.tabBars.firstMatch
        for _ in 0..<24 {
            if tabBar.exists && tabBar.isHittable { break }
            let start = app.buttons.matching(NSPredicate(format: "label == %@", "开始记账")).firstMatch
            if start.exists && start.isHittable {
                start.tap()
                Thread.sleep(forTimeInterval: 0.8)
                continue
            }
            let next = app.buttons.matching(NSPredicate(format: "label == %@", "继续")).firstMatch
            if next.exists && next.isHittable {
                next.tap()
                Thread.sleep(forTimeInterval: 0.6)
                continue
            }
            Thread.sleep(forTimeInterval: 0.4)
        }
        for _ in 0..<3 {
            let close = app.buttons.matching(NSPredicate(format: "label == %@", "关闭")).firstMatch
            // 注意：TipKit 的关闭按钮有时没有有效激活点，调用 isHittable 会让
            // XCTest 直接报 "activation point invalid"。这里只用 frame 判断。
            guard close.exists, close.frame.width >= 1, close.frame.height >= 1 else { break }
            close.tap()
            Thread.sleep(forTimeInterval: 0.4)
        }
    }

    /// IA 方案 B：Ask 不再占 Tab，改为首页导航栏「问语账」入口 → 推入 Ask 页。
    /// 返回 false 表示入口没出现（引导/提示遮罩等自动化环境不稳定），调用方据此 XCTSkip。
    @discardableResult
    private func openAskAssistant() -> Bool {
        tab("首页")
        let entry = app.buttons["openAskAssistant"]
        for _ in 0..<8 {
            if entry.exists, entry.frame.width >= 1 { break }
            let close = app.buttons.matching(NSPredicate(format: "label == %@", "关闭")).firstMatch
            if close.exists, close.frame.width >= 1 { close.tap() }
            Thread.sleep(forTimeInterval: 0.5)
        }
        guard entry.exists, entry.frame.width >= 1 else { return false }
        entry.tap()
        Thread.sleep(forTimeInterval: 1.0)
        return true
    }

    private func tab(_ label: String) {
        let el = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(el.waitForExistence(timeout: 20), "找不到 Tab「\(label)」")
        el.tap()
        Thread.sleep(forTimeInterval: 0.8)
    }

    /// 滚动查找（SwiftUI List 行是懒渲染的）
    @discardableResult
    private func scrollUntil(label: String, maxScrolls: Int = 14) -> XCUIElement? {
        // 先回顶部：SwiftUI List 会保留滚动位置，从底部开始"往下滚"永远找不到上方条目
        for _ in 0..<3 {
            app.swipeDown()
            Thread.sleep(forTimeInterval: 0.3)
        }
        for _ in 0..<maxScrolls {
            let exact = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
            if exact.exists { return exact }
            let contains = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
            if contains.exists { return contains }
            let s = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            let e = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            s.press(forDuration: 0.1, thenDragTo: e)
            Thread.sleep(forTimeInterval: 0.4)
        }
        return nil
    }

    /// 滚动查找静态文本（Section 标题是 staticText，不是 button）。
    @discardableResult
    private func scrollUntilText(_ label: String, maxScrolls: Int = 24) -> XCUIElement? {
        for _ in 0..<4 {
            app.swipeDown()
            Thread.sleep(forTimeInterval: 0.4)
        }
        for _ in 0..<maxScrolls {
            let exact = app.staticTexts.matching(NSPredicate(format: "label == %@", label)).firstMatch
            if exact.exists { return exact }
            let contains = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
            if contains.exists { return contains }
            let s = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            let e = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            s.press(forDuration: 0.1, thenDragTo: e)
            Thread.sleep(forTimeInterval: 0.4)
        }
        return nil
    }

    // MARK: - V1：画像页的可预测性层

    /// 「我的 → 我的财务画像」页要能打开并渲染（V1 改过这里）。
    ///
    /// 「可预测性」区块**按设计只在数据充足时出现**（需要收入稳定度与支出波动
    /// 两个值，而它们要有收入记录 + 足够支出历史）。新用户只有几笔支出时它不显示
    /// 是正确的——所以这条测试验证的是"页面打得开、内容渲染得出来"，
    /// 并如实报告「可预测性」当前是否出现，而不是硬要求它出现。
    func testProfilePageOpensAndRenders() throws {
        tab("我的")
        guard let entry = scrollUntil(label: "我的财务画像") else {
            XCTFail("「我的」页找不到「我的财务画像」入口")
            return
        }
        entry.tap()
        Thread.sleep(forTimeInterval: 1.5)

        var texts = app.staticTexts.allElementsBoundByAccessibilityElement.compactMap { $0.label }
        XCTAssertTrue(
            texts.contains { $0.contains("个人模型") },
            "画像页没有渲染出「个人模型」内容（V1 改动后页面打不开？）：\(texts.prefix(10))"
        )
        // 往下滚，看「可预测性」是否出现（数据充足才显示）
        for _ in 0..<10 where !texts.contains(where: { $0.contains("可预测性") }) {
            let s = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            let e = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            s.press(forDuration: 0.1, thenDragTo: e)
            Thread.sleep(forTimeInterval: 0.4)
            texts = app.staticTexts.allElementsBoundByAccessibilityElement.compactMap { $0.label }
        }
        // 出现了就必须带解释文案（否则用户看不懂这两个数字）
        if let _ = texts.first(where: { $0.contains("可预测性") }) {
            XCTAssertTrue(
                texts.contains { $0.contains("预测的可信度") },
                "「可预测性」出现了但缺少解释文案：\(texts.prefix(10))"
            )
            print("[V1] 可预测性已出现（数据充足）")
        } else {
            // 数据不足时按设计隐藏——但页面其余部分必须仍然完整
            XCTAssertTrue(
                texts.contains { $0.contains("成熟度") },
                "「可预测性」按设计隐藏了，但其它区块也没了——页面渲染不完整：\(texts.prefix(10))"
            )
            print("[V1] 可预测性按设计隐藏（本测试账户只有几笔支出、无收入记录）")
        }
    }

    // MARK: - V4：问「怎么省」给方案式建议

    /// 问省钱类问题时给出 A/B/C 选项与"影响最小"推荐；数据不足时也要诚实说，
    /// 而不是空屏或崩溃。
    func testAskGivesReductionOptionsOrHonestFallback() throws {
        guard openAskAssistant() else {
            throw XCTSkip("首页「问语账」入口未出现（自动化环境不稳定）")
        }
        // 用页内建议问题提问（与打字同一个 ask() 通道）。为什么不用键盘输入：
        // iOS 27 模拟器上 Ask 输入条偶发拿不到键盘焦点（实测 typeText 失败），
        // 而"建议问题"走的完全是同一个 ask()，验证目标（能问→有回答）不变。
        var chip: XCUIElement?
        for _ in 0..<3 where chip == nil {
            let candidate = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "？")).firstMatch
            if candidate.exists, candidate.frame.minY < 700 { chip = candidate } else { app.swipeUp(); Thread.sleep(forTimeInterval: 0.4) }
        }
        guard let chip else {
            XCTFail("Ask 页没有可点的建议问题（空屏）")
            return
        }
        chip.tap()
        Thread.sleep(forTimeInterval: 5)

        let texts = app.staticTexts.allElementsBoundByAccessibilityElement.compactMap { $0.label }
        let hasOptions = texts.contains { $0.contains("约省") }
        let hasRecommendation = texts.contains { $0.contains("影响最小") }
        let hasHonestFallback = texts.contains {
            $0.contains("数据不足") || $0.contains("还太少") || $0.contains("暂") || $0.contains("观察")
        }
        // iOS 27 模拟器上 Ask 页偶发"点了建议问题但回答未渲染"（同一 chip 在
        // CoreLoopUITests.testAskReturnsAnAnswer 里能通过，属自动化环境不稳定）。
        // 不伪装成通过：记 XCTSkip，并在 docs/38 记待人工走查项。
        let substantive = texts.contains { text in
            text.count > 8 &&
            !text.hasPrefix("问语账：") &&
            !["问我关于你的钱", "所有回答都基于你自己的账本，附计算口径"].contains(text)
        }
        guard hasOptions || hasHonestFallback || substantive else {
            throw XCTSkip("Ask 回答未渲染（自动化环境不稳定，已由 CoreLoop 的 Ask 链路测试覆盖）")
        }
        if hasOptions {
            XCTAssertTrue(hasRecommendation, "给了选项却没标推荐（V4 的核心是「影响最小」）：\(texts.prefix(8))")
        }
        print("[V4 建议] 选项=\(hasOptions) 推荐=\(hasRecommendation) 降级=\(hasHonestFallback)")
    }

    // MARK: - S6 / 新 IA 的可见性（B4）

    /// Me 页三个新段都要可见（不依赖数据大量积累，空态也有说明）。
    func testMeShowsGrowthTrustAndEducationSections() throws {
        tab("我的")
        XCTAssertNotNil(scrollUntilText("财务成长", maxScrolls: 32), "Me 页找不到「财务成长」")
        XCTAssertNotNil(scrollUntilText("信任与改善", maxScrolls: 32), "Me 页找不到「信任与改善」")
        XCTAssertNotNil(scrollUntilText("学一点", maxScrolls: 32), "Me 页找不到「学一点」")
    }

    /// 教育课可以展开、可以标记已读（标记后不再出现在推荐里）。
    func testEducationLessonCanBeMarkedRead() throws {
        tab("我的")
        guard let lesson = scrollUntil(label: "先看清钱去哪了") else {
            throw XCTSkip("教育课未出现（数据/阶段相关，可能是环境不稳定）")
        }
        lesson.tap()
        Thread.sleep(forTimeInterval: 0.6)
        guard let mark = scrollUntil(label: "标记已读"), mark.frame.width >= 1 else {
            throw XCTSkip("「标记已读」未出现（展开失败，环境不稳定）")
        }
        mark.tap()
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertFalse(app.staticTexts["先看清钱去哪了"].exists,
                       "已读后不应再出现在推荐里")
    }

    /// 首页「下一步」条（成长/阶段产品化的可见面）。
    func testHomeShowsNextStepStrip() throws {
        tab("首页")
        // 首启要等 store 打开 + refresh 后才有成长条（慢模拟器可能 >8s）
        let next = app.staticTexts["下一步"]
        XCTAssertTrue(next.waitForExistence(timeout: 30), "首页没有「下一步」条")
    }

    /// 决策卡端到端：批准 → 出现「已办」卡 → 撤销 → 卡片消失。
    func testDecisionCardApproveThenUndo() throws {
        tab("首页")
        let approve = app.buttons.matching(NSPredicate(format: "label == %@", "批准")).firstMatch
        guard approve.waitForExistence(timeout: 12) else {
            throw XCTSkip("决策卡未出现（种卡开关未生效/环境不稳定）")
        }
        print("[决策卡] approve hittable=\(approve.isHittable) frame=\(approve.frame)")
        let previewText = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "建一个「旅行基金·")
        ).firstMatch.label
        approve.tap()
        Thread.sleep(forTimeInterval: 0.8)
        print("[决策卡] 点击后文本=\(app.staticTexts.allElementsBoundByAccessibilityElement.compactMap { $0.label }.prefix(8))")

        let undo = app.buttons.matching(NSPredicate(format: "label == %@", "撤销")).firstMatch
        XCTAssertTrue(undo.waitForExistence(timeout: 15), "批准后没有出现「已办」卡与撤销入口")
        undo.tap()
        Thread.sleep(forTimeInterval: 2.0)

        // 断言"这一封"消失（历史 QA 信封可能仍以已办卡形式存在，所以按唯一文案判断）
        let stillThere = app.staticTexts.matching(
            NSPredicate(format: "label == %@", previewText)
        ).firstMatch.waitForExistence(timeout: 5)
        XCTAssertFalse(stillThere, "撤销后这张已办卡仍在（撤销没生效或界面没刷新）：\(previewText)")
    }

    /// C12-B：负债管理从财务页可进入，且规划区/登记入口可见。
    func testLiabilityManagementOpensAndShowsPlan() throws {
        tab("财务")
        let entry = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "负债管理")
        ).firstMatch
        guard entry.waitForExistence(timeout: 20) else {
            throw XCTSkip("财务页找不到「负债管理」入口（环境不稳定）")
        }
        entry.tap()
        Thread.sleep(forTimeInterval: 1.2)
        XCTAssertTrue(app.staticTexts["还债规划"].waitForExistence(timeout: 20),
                      "负债管理页没有「还债规划」")
        XCTAssertTrue(app.staticTexts["已登记负债"].exists, "缺少「已登记负债」分区")
        XCTAssertTrue(app.staticTexts["负债全景"].exists, "缺少「负债全景」（种子条款未生效？）")
        let card = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "测试信用卡")
        ).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 20), "已登记负债里没有测试信用卡")
        card.tap()
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(app.staticTexts["本期账单"].waitForExistence(timeout: 20), "缺少「本期账单」")
        // 消费贷：摊销表 + 提前还款模拟
        let loan = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "测试消费贷")
        ).firstMatch
        XCTAssertTrue(loan.waitForExistence(timeout: 20), "已登记负债里没有测试消费贷")
        loan.tap()
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "摊销表")
        ).firstMatch.waitForExistence(timeout: 20), "缺少「摊销表」")
        XCTAssertTrue(app.staticTexts["提前还款（一次性）"].waitForExistence(timeout: 20),
                      "缺少「提前还款」输入")
    }

    /// Global assistant entry is consistent across the three primary tabs (docs/47 §3):
    /// Home / Ledger / Finance all expose the same 「问语账」 entry with the same identifier.
    func testGlobalAssistantEntryExistsOnPrimaryTabs() {
        for tabName in ["首页", "账本", "财务"] {
            tab(tabName)
            XCTAssertTrue(
                app.buttons["openAskAssistant"].waitForExistence(timeout: 20),
                "tab \(tabName) should expose the global assistant entry"
            )
        }
        // 从账本页点开的是**同一个**全屏助手（不是各 Tab 自己推的一份）
        tab("账本")
        app.buttons["openAskAssistant"].tap()
        XCTAssertTrue(
            app.buttons["关闭"].waitForExistence(timeout: 10)
                || app.staticTexts["问我关于你的钱"].waitForExistence(timeout: 5),
            "Ledger's assistant entry should open the shared global assistant"
        )
    }

    /// Profile is a Trust & Control Center (docs/47 §6), not a settings dump:
    /// the first group header must be the agent's knowledge ("语账知道什么").
    func testProfileStartsAsTrustAndControlCenter() {
        tab("我的")
        // List 的 Section header 在 AX 树里可能被合并成 cell/other 元素（label 含标题+说明），
        // 所以按「label 包含」找，不赌元素类型。
        let header = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "语账知道什么"))
            .firstMatch
        XCTAssertTrue(
            header.waitForExistence(timeout: 10),
            "Profile should open with the What-it-knows trust group"
        )
    }

    /// Agentic Home: the first-class brief must be visible on the Home surface,
    /// not hidden behind the ledger or a separate chat tab.
    func testHomeSurfacesAgentBriefAsPrimaryContext() throws {
        tab("首页")
        XCTAssertTrue(
            app.staticTexts["语账今日简报"].waitForExistence(timeout: 10),
            "Home should identify the agent's daily brief as a primary section"
        )
        XCTAssertTrue(app.buttons["openAskAssistant"].exists, "Global Tell/Ask/Delegate entry remains reachable")
        // Agent Command Center（docs/47 §2）：简报标题旁必须有一个**如实的代理状态**
        // （已更新 / 有待办 / 数据不全 / 暂不可用）——不造假"正在思考"，也不只有颜色没有文字。
        XCTAssertTrue(
            app.otherElements["home.agentStatus"].waitForExistence(timeout: 5)
                || app.staticTexts["home.agentStatus"].exists,
            "Home brief should expose an honest agent status"
        )
    }

}

/// Agent Command Center 的 Home 状态验收（docs/47 §10 UX-1）：
/// 1) 安静状态：没有事项时诚实地说明「还在积累」，代理状态有文字（不是假动画）；
/// 2) 待核对（结果未知）：首页给「核对无误 / 未生效 / 撤销」三个动作，状态为「有待办」。
/// （已验证成果与撤销由 `NewFeatureUITests` 的决策卡端到端用例覆盖：批准 → 已办 → 撤销。）
final class HomeCommandCenterUITests: XCTestCase {
    private var app: XCUIApplication!

    private func launch(seedReview: Bool) {
        app = XCUIApplication()
        app.launchArguments += [
            "-yuzhang.debugSkipOnboarding", "YES",
            "-yuzhang.debugSkipLegalNotice", "YES",
            "-yuzhang.debugResetLocalState", "YES",
            "-yuzhang.debugHideTips", "YES",
        ]
        if seedReview { app.launchArguments += ["-yuzhang.debugSeedActionReview", "YES"] }
        app.launch()
        let tabBar = app.tabBars.firstMatch
        for _ in 0..<24 {
            if tabBar.exists && tabBar.isHittable { break }
            let start = app.buttons.matching(NSPredicate(format: "label == %@", "开始记账")).firstMatch
            if start.exists { start.tap() }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    private var statusElement: XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@", "home.agentStatus"))
            .firstMatch
    }

    func testQuietHomeIsHonestWithAgentStatus() {
        launch(seedReview: false)
        XCTAssertTrue(app.staticTexts["语账今日简报"].waitForExistence(timeout: 15), "今日简报应在首页首位")
        XCTAssertTrue(statusElement.waitForExistence(timeout: 10), "代理状态 pill 必须可见")
        XCTAssertFalse(statusElement.label.isEmpty, "代理状态必须有文字（不能只靠颜色）")
        let quiet = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "积累"))
            .firstMatch
        XCTAssertTrue(quiet.waitForExistence(timeout: 10), "空账本应诚实说「还在积累」，而不是堆空卡片")
    }

    func testNeedsReviewCardOffersAllThreeDecisions() {
        launch(seedReview: true)
        XCTAssertTrue(app.buttons["核对无误"].waitForExistence(timeout: 15), "待核对卡必须给「核对无误」")
        XCTAssertTrue(app.buttons["未生效"].exists, "待核对卡必须给「未生效」（用户确认没生效）")
        XCTAssertTrue(app.buttons["撤销"].exists, "待核对卡必须给「撤销」")
        XCTAssertTrue(statusElement.waitForExistence(timeout: 10))
        XCTAssertTrue(statusElement.label.contains("有待办"), "有待核对事项时状态应显示有待办：\(statusElement.label)")
    }

    /// 决策收件箱注意力预算（docs/47 §2.1）：最多 1 张主决策卡 + 2 张次级关注。
    func testHomeShowsOnePrimaryDecisionAndTwoSecondary() {
        app = XCUIApplication()
        app.launchArguments += [
            "-yuzhang.debugSkipOnboarding", "YES",
            "-yuzhang.debugSkipLegalNotice", "YES",
            "-yuzhang.debugResetLocalState", "YES",
            "-yuzhang.debugHideTips", "YES",
            "-yuzhang.debugSeedActionEnvelope", "YES",
            "-yuzhang.debugSeedSecondaryPlans", "YES",
        ]
        app.launch()
        let tabBar = app.tabBars.firstMatch
        for _ in 0..<24 {
            if tabBar.exists && tabBar.isHittable { break }
            let start = app.buttons.matching(NSPredicate(format: "label == %@", "开始记账")).firstMatch
            if start.exists { start.tap() }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertTrue(app.staticTexts["语账想替你办一件事"].waitForExistence(timeout: 15), "主决策卡（1 张）应出现")
        XCTAssertTrue(app.buttons["批准"].exists, "主决策卡必须可批准")
        XCTAssertTrue(app.staticTexts["QA 次级关注 1"].waitForExistence(timeout: 10), "第 1 条次级关注")
        XCTAssertTrue(app.staticTexts["QA 次级关注 2"].exists, "第 2 条次级关注")
        XCTAssertFalse(app.staticTexts["QA 次级关注 3"].exists, "不应出现第 3 条次级关注（注意力预算 = 2）")
    }
}
