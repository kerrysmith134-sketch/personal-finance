import XCTest

/// **UI 逐屏走查**：导航到每个主界面并截图，供人工核对。
///
/// 为什么不并入 `gate.sh`：它需要一台已启动的模拟器、比单测慢一个量级，
/// 每次提交都跑会把等待拉长一个数量级。单独跑（见 `yuzhangUITests` scheme）：
///
/// ```bash
/// xcodebuild test -project App/yuzhang.xcodeproj -scheme yuzhangUITests \
///   -destination 'id=<模拟器 UDID>'
/// ```
///
/// 截图落在 `/tmp/yz-ui-screenshots/`（测试进程跑在宿主机上，可直接写文件系统）。
///
/// ## 两个坑（都实测过）
///
/// 1. **不能用 `app.tabBars`**：iOS 27 上这个 TabView 的可访问性类型不是 `TabBar`
///    （dump 出来 `tabBars.count == 0`），但 Tab 项本身按 label 找得到——
///    所以全部用 `NSPredicate(label:)` 选择器。
/// 2. **容器跨测试保留**：UI 测试默认不清空 App 数据，引导只在第一次出现。
///    所以走查前先尝试过引导（找不到就跳过），不要假设每次都是首启。
final class UIWalkthroughTests: XCTestCase {

    private var app: XCUIApplication!
    private var shotDir: URL!

    override func setUpWithError() throws {
        continueAfterFailure = true   // 一屏出问题不阻断后面几屏，一次走查看全

        // **只创建、不删除**：`setUp` 每个测试都会跑，若在这里删目录，
        // 前一个测试截的图会被后一个测试的 setUp 清空（实测踩过：
        // 四张 Tab 截图全被 Onboarding 测试的 setUp 抹掉，目录最终是空的）。
        // 同名文件直接覆盖，跨测试累积才是想要的。
        shotDir = URL(fileURLWithPath: "/tmp/yz-ui-screenshots", isDirectory: true)
        try FileManager.default.createDirectory(at: shotDir, withIntermediateDirectories: true)

        app = XCUIApplication()
        // 从引导最后一页开始：QA/截图专用开关（DebugFlags 只在 DEBUG 构建里生效）。
        app.launchArguments += ["-yuzhang.debugOnboardingPage", "3"]
        app.launch()
        skipOnboardingIfPresent()
    }

    override func tearDownWithError() throws {
        app = nil
    }

    // MARK: - 选择器

    /// 按 **label** 找元素。SwiftUI 的 Tab/按钮文字是 label，不是 identifier。
    private func element(label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    private func tap(label: String, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let el = element(label: label)
        guard el.waitForExistence(timeout: timeout) else {
            print("[找不到] 「\(label)」")
            return false
        }
        el.tap()
        Thread.sleep(forTimeInterval: 0.5)
        return true
    }

    /// 引导只在首启出现；容器跨测试保留，所以"找不到就跳过"。
    private func skipOnboardingIfPresent() {
        for _ in 0..<4 {
            let next = element(label: "继续").exists ? element(label: "继续") : element(label: "开始记账")
            guard next.exists else { return }
            next.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    // MARK: - 截图

    /// 截一屏并存成 PNG。
    ///
    /// **不抛错**：截图失败不该让整条走查停在这一屏——后面几屏才是重点。
    @discardableResult
    private func shoot(_ name: String) -> String? {
        Thread.sleep(forTimeInterval: 0.7)   // 等首帧 + 转场动画稳定
        let data = XCUIScreen.main.screenshot().pngRepresentation
        let url = shotDir.appendingPathComponent("\(name).png")
        do {
            try data.write(to: url)
            print("[截图] \(url.path)（\(data.count / 1024) KB）")
            return name
        } catch {
            print("[截图失败] \(name)：\(error)")
            return nil
        }
    }

    /// 切 Tab 并**自校验真的切过去了**。
    ///
    /// 判据用「上一屏的标记必须消失」而不是「本屏标记出现」——
    /// 后者依赖目标内容在首屏内（"危险区"在 Me 页底部，要滚动才渲染，
    /// 实测会误报"切屏失败"）；而"上一屏的内容不再存在"与滚动无关。
    /// 关掉所有 TipKit 气泡。
    ///
    /// **为什么必须先关**：实测在气泡可见时，**四个 Tab 全部 `hittable=false`**
    /// （坐标实测：气泡浮层压在 Tab 栏上方）。不关的话，第一次点 Tab 只会关掉气泡、
    /// 不切屏——表现就是"点了没反应"，而截图看起来像"这一屏长那样"。
    /// 对真实用户同样成立：首启看到气泡的人，想换 Tab 得先点一下关掉。
    private func dismissTips() {
        for _ in 0..<3 {
            let close = app.buttons.matching(NSPredicate(format: "label == %@", "关闭")).firstMatch
            guard close.exists, close.isHittable else { break }
            close.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    private func goToTab(_ label: String, leaving previous: String? = nil) {
        dismissTips()
        XCTAssertTrue(tap(label: label, timeout: 10), "切不到 Tab「\(label)」")
        guard let previousMarker = previous else { return }
        let gone = !app.staticTexts[previousMarker].exists
        XCTAssertTrue(gone, "切到「\(label)」后上一屏标记「\(previousMarker)」还在——切屏失败")
        if !gone { print("[切屏失败] Tab「\(label)」，上一屏标记「\(previousMarker)」仍存在") }
    }

    /// 每个主屏的**独有标记文本**（切屏自校验用）。
    /// 选的是**首屏可见、无需滚动**的内容。
    static let screenMarkers: [String: String] = [
        "首页": "趋势与目标",
        "账本": "分类预算",
        "问语账": "问我关于你的钱",
        "我的": "危险区",   // 仅作记录用；判定不用它（见 goToTab 注释）
    ]

    // MARK: - 走查

    /// 四个主 Tab 逐个截图（首页 / 账本 / 问语账 / 我的）
    func testWalkThroughMainTabs() throws {
        let steps: [(tab: String, file: String, leaving: String)] = [
            ("首页", "10-首页", ""),
            ("账本", "11-账本", "趋势与目标"),
            ("问语账", "12-问语账", "分类预算"),
            ("我的", "13-我的", "问我关于你的钱"),
        ]
        for step in steps {
            goToTab(step.tab, leaving: step.leaving.isEmpty ? nil : step.leaving)
            shoot(step.file)
        }
    }

    /// 首启引导四页（只在首次启动时能看到）
    func testWalkThroughOnboarding() throws {
        // 容器里已完成引导就直接返回——这条测试的价值在于**首次**启动的四页
        guard element(label: "继续").exists || element(label: "开始记账").exists else {
            print("[跳过] 引导已完成（容器保留了上次的状态），本测试只在首启时有意义")
            return
        }
        for (index, name) in ["01-引导-欢迎", "02-引导-怎么用", "03-引导-隐私告知", "04-引导-开始之前"].enumerated() {
            let next = index < 3 ? element(label: "继续") : element(label: "开始记账")
            guard next.waitForExistence(timeout: 8) else { break }
            shoot(name)
            next.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    /// 「我的」页的关键子界面（审核与用户都会点进去看）
    func testWalkThroughMeSubScreens() throws {
        goToTab("我的")

        // 逐个找可点入口；找不到的跳过（不阻断其它屏）
        for (label, file) in [("隐私政策", "20-隐私政策"), ("用户协议", "21-用户协议"),
                              ("预算", "23-预算"), ("小组件", "24-小组件状态")] {
            guard tap(label: label, timeout: 3) else {
                print("[跳过] 「\(label)」在这台模拟器上不可见")
                continue
            }
            Thread.sleep(forTimeInterval: 0.8)
            shoot(file)
            // 返回（优先返回按钮，其次回 Tab）
            let back = app.navigationBars.buttons.firstMatch
            if back.exists {
                back.tap()
                Thread.sleep(forTimeInterval: 0.5)
            } else {
                goToTab("我的")
            }
        }
    }

    /// 首页的输入与快捷入口（第一眼看到的东西）
    func testWalkThroughHomeEntries() throws {
        goToTab("首页")
        shoot("10-首页")
        // 快捷词：点一下看确认卡
        if tap(label: "咖啡 35", timeout: 4) {
            shoot("15-记账确认卡")
            // 关掉确认卡（找取消/删除，找不到就回首页）
            for close in ["取消", "删除这笔", "完成"] {
                if tap(label: close, timeout: 2) { break }
            }
        }
        goToTab("首页")
        shoot("16-首页-复位")
    }
}
