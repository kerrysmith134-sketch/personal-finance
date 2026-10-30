import XCTest

/// **新合入功能的端到端验证**（V1 画像页 / V4 方案式建议）。
///
/// 为什么要这条：并行会话合入的 V1–V6 只改了 App UI 层、**没有配套测试**。
/// 单测覆盖不到"这个入口点得开、这块内容渲染得出来、推荐逻辑出现在界面上"。
final class NewFeatureUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        app = XCUIApplication()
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
        for _ in 0..<3 {
            let close = app.buttons.matching(NSPredicate(format: "label == %@", "关闭")).firstMatch
            guard close.exists, close.isHittable else { break }
            close.tap()
            Thread.sleep(forTimeInterval: 0.4)
        }
    }

    private func tab(_ label: String) {
        let el = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(el.waitForExistence(timeout: 8), "找不到 Tab「\(label)」")
        el.tap()
        Thread.sleep(forTimeInterval: 0.8)
    }

    /// 滚动查找（SwiftUI List 行是懒渲染的）
    @discardableResult
    private func scrollUntil(label: String, maxScrolls: Int = 14) -> XCUIElement? {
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
        tab("问语账")
        let field = app.textFields["问语账：这个月为什么花这么多？"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "Ask 页找不到输入框")
        field.tap()
        field.typeText("怎么省钱")
        app.typeText("\n")
        Thread.sleep(forTimeInterval: 4)

        let texts = app.staticTexts.allElementsBoundByAccessibilityElement.compactMap { $0.label }
        let hasOptions = texts.contains { $0.contains("约省") }
        let hasRecommendation = texts.contains { $0.contains("影响最小") }
        let hasHonestFallback = texts.contains {
            $0.contains("数据不足") || $0.contains("还太少") || $0.contains("暂") || $0.contains("观察")
        }
        XCTAssertTrue(hasOptions || hasHonestFallback,
                      "问「怎么省钱」既没有方案选项、也没有诚实的降级说明（空屏）：\(texts.prefix(8))")
        if hasOptions {
            XCTAssertTrue(hasRecommendation, "给了选项却没标推荐（V4 的核心是「影响最小」）：\(texts.prefix(8))")
        }
        print("[V4 建议] 选项=\(hasOptions) 推荐=\(hasRecommendation) 降级=\(hasHonestFallback)")
    }
}
