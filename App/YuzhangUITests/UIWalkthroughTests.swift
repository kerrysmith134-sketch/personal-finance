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
        // 引导/提示全部确定性跳过：首启 TipKit 气泡会盖住 Tab（实测所有 Tab hittable=false），
        // 引导是异步 sheet，靠"点下一屏"容易被慢模拟器的时序坑掉。
        app.launchArguments += [
            "-yuzhang.debugSkipOnboarding", "YES",
            "-yuzhang.debugSkipLegalNotice", "YES",
            "-yuzhang.debugHideTips", "YES",
        ]
        app.launch()
        skipOnboardingIfPresent()
    }

    override func tearDownWithError() throws {
        app = nil
    }

    // MARK: - 选择器

    /// 按 **label** 找元素。SwiftUI 的 Tab/按钮文字是 label，不是 identifier。
    ///
    /// 先精确匹配；找不到再退到 **包含匹配**——`NavigationLink` 里的按钮 label 是
    /// **所有子文字的拼接**（实测「关于、隐私与条款」的实际 label 是
    /// 「关于、隐私与条款 待阅读 v1.0.0」），精确匹配永远找不到。
    private func element(label: String) -> XCUIElement {
        let exact = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
        if exact.exists { return exact }
        return app.buttons.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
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
        "首页": "秘书简报",
        "账本": "分类预算",
        "财务": "趋势与目标",
        "我的": "危险区",   // 仅作记录用；判定不用它（见 goToTab 注释）
    ]

    // MARK: - 走查

    /// 四个主 Tab 逐个截图（首页 / 账本 / 财务 / 我的；AI 已是全局入口）
    func testWalkThroughMainTabs() throws {
        let steps: [(tab: String, file: String, leaving: String)] = [
            ("首页", "10-首页", ""),
            ("账本", "11-账本", "秘书简报"),
            ("财务", "12-财务", "分类预算"),
            ("我的", "13-我的", "趋势与目标"),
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

    /// 滚回列表顶部（SwiftUI List 保留滚动位置，从上一屏返回时可能停在底部，
    /// 而下面的入口在上方——只往下滚永远找不到）。
    private func scrollToTop() {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        for _ in 0..<8 {
            start.press(forDuration: 0.1, thenDragTo: end)
        }
        Thread.sleep(forTimeInterval: 0.5)
    }

    /// 滚动列表直到目标出现（SwiftUI List 的行是**懒渲染**的，
    /// 没滚到就不存在于可访问性树——`waitForExistence` 等多久都没用）。
    @discardableResult
    private func scrollUntil(label: String, maxScrolls: Int = 14) -> XCUIElement? {
        for _ in 0..<maxScrolls {
            let target = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
            if target.exists { return target }
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            start.press(forDuration: 0.1, thenDragTo: end)
            Thread.sleep(forTimeInterval: 0.5)
        }
        return nil
    }

    /// 当前导航标题（用来确认"跳转后到底在哪一屏"，而不是靠截图肉眼判断）。
    private func currentTitle() -> String {
        let bars = app.navigationBars
        for i in 0..<min(bars.count, 3) {
            let title = bars.element(boundBy: i).staticTexts.element(boundBy: 0)
            if title.exists, !title.label.isEmpty { return title.label }
        }
        return "(无标题)"
    }

    /// 「我的」页的关键子界面（审核与用户都会点进去看）。
    ///
    /// 每屏跳转后用**内容标记**校验再截图——导航标题不可靠（`navigationBars`
    /// 在 sheet/自定义导航下取不到，实测把「语账 Pro」误判成成功、
    /// 截图却是「关于、隐私与条款」）。不匹配就按实际内容命名，输出自我说明。
    func testWalkThroughMeSubScreens() throws {
        goToTab("我的")

        // marker 是数组：同一屏可能有多个合法状态
        //（付费墙在**没有 StoreKit 配置**的 UI 测试里会落到"获取中/不可用"而不是"Pro 包含"）
        let targets: [(label: String, file: String, markers: [String])] = [
            ("关于、隐私与条款", "20-关于与条款", ["用户协议"]),   // 详情屏才有；列表行不含此词
            ("云端 AI", "21-云端AI", ["开启云端 AI"]),
            ("自主授权", "22-自主授权", ["语账能自己做什么"]),
            // 付费墙**不走点击**：直接点「语账 Pro」行有点击时序抖动
            //（元素中心点有时落在列表刚滚动完的瞬间，实测三次点法都可能不响应）。
            // 用 App 自带的 QA 开关 `yuzhang.debugPaywall` 确定性打开。
            ("语账 Pro", "23-订阅页", ["Pro 包含"]),
        ]
        // 付费墙单独走 QA 开关（见上方注释）
        if let paywall = targets.last {
            app.terminate()
            app.launchArguments += ["-yuzhang.debugPaywall", "true"]
            app.launch()
            Thread.sleep(forTimeInterval: 3)
            let shown = paywall.markers.contains { app.staticTexts[$0].exists }
            print("[跳转] 「\(paywall.label)」(QA 开关) → \(shown ? "命中" : "未命中")")
            shoot(shown ? paywall.file : paywall.file + "-未命中")
            app.terminate()
            app.launchArguments.removeAll { $0 == "-yuzhang.debugPaywall" || $0 == "true" }
            app.launch()
            Thread.sleep(forTimeInterval: 2)
            // 重启后回到首页：循环假设停在「我的」，必须切回去
            goToTab("我的")
        }

        for target in targets.dropLast() {
            scrollToTop()   // List 保留滚动位置：不回顶就只会在底部继续往下找
            guard let entry = scrollUntil(label: target.label) else {
                print("[跳过] 「\(target.label)」滚到底也没出现")
                continue
            }
            // 定位用：确认拿到的是不是**那一行按钮**（firstMatch 可能挑错）
            print("[元素] 「\(target.label)」label=\(entry.label.prefix(40)) hittable=\(entry.isHittable) frame=\(entry.frame)")

            // 点击 + 校验，最多三次：刚滚动完元素可能还没稳定，
            // 而元素 `.tap()` 若偏出可视区会静默失效——所以用**坐标点击**兜底。
            var markerShown = false
            for attempt in 1...3 {
                guard entry.exists else { break }
                let window = app.windows.firstMatch.frame
                let frame = entry.frame
                app.coordinate(withNormalizedOffset: CGVector(
                    dx: frame.midX / window.width, dy: frame.midY / window.height
                )).tap()
                Thread.sleep(forTimeInterval: 1.5)
                if target.markers.contains(where: { app.staticTexts[$0].exists }) { markerShown = true; break }
                print("[重试] 「\(target.label)」第 \(attempt) 次未打开")
                // 没反应就再滚一点（可能刚被滚出可视区）
                let s0 = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                let e0 = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
                s0.press(forDuration: 0.1, thenDragTo: e0)
                Thread.sleep(forTimeInterval: 0.5)
            }

            let hitMarker = target.markers.first { app.staticTexts[$0].exists }
            print("[跳转] 「\(target.label)」→ 标记「\(hitMarker ?? target.markers[0])」\(markerShown ? "命中" : "未命中")")
            if markerShown {
                shoot(target.file)
            } else {
                // 未命中也截一张（带后缀）：否则"没截到"和"截错了"分不清
                let visible = app.staticTexts.allElementsBoundByAccessibilityElement
                    .compactMap { $0.label }.prefix(6).joined(separator: " / ")
                print("[未命中详情] 屏上文字=\(visible)")
                shoot(target.file + "-未命中")
            }

            // 回到「我的」根，为下一跳做准备。
            // **在当前 Tab 上再点自己**才会 pop 推入的子页（iOS 每个 Tab 独立保持导航栈，
            // 切走再切回会回到子页）。导航栏返回按钮在自定义导航下取不到，所以靠点当前 Tab。
            goToTab("我的")
            scrollToTop()
        }
    }

    /// 「我的」页往下滚，覆盖首屏之外的分组（此前这些完全没被走查到）
    func testWalkThroughMeLowerSections() throws {
        goToTab("我的")
        // 逐段滚动并截图；滚动到哪算哪
        let stops: [(Int, String)] = [(1, "25-我的-滚动1"), (2, "26-我的-滚动2"), (3, "27-我的-滚动3")]
        for (_, file) in stops {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            start.press(forDuration: 0.1, thenDragTo: end)
            Thread.sleep(forTimeInterval: 0.6)
            shoot(file)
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
