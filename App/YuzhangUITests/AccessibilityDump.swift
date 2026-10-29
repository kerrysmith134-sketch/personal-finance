import XCTest

/// 调试辅助：把当前界面的可访问性树打出来，用来找**正确的选择器**。
/// 不是走查的一部分，用完可删；保留它是为了下次改了 UI 后能快速重查。
final class AccessibilityDumpTests: XCTestCase {
    func testDumpAccessibilityTree() {
        let app = XCUIApplication()
        app.launchArguments += ["-yuzhang.debugOnboardingPage", "3"]
        app.launch()
        Thread.sleep(forTimeInterval: 2)

        print("===== 可访问性树开始 =====")
        print(app.debugDescription)
        print("===== 可访问性树结束 =====")

        // 直接按标签找 Tab（SwiftUI 的 tabItem 会成为带 label 的按钮）
        for label in ["首页", "账本", "问语账", "我的"] {
            let byLabel = app.buttons.matching(NSPredicate(format: "label == %@", label))
            print("[查询] \(label)：\(byLabel.count) 个匹配")
        }
        print("[TabBar 数量] \(app.tabBars.count)")
        print("[其他容器] otherElements=\(app.otherElements.count) buttons=\(app.buttons.count)")
    }
}
