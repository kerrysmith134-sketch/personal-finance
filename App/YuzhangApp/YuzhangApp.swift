import SwiftUI
import os
#if os(iOS)
import UIKit
#endif
import Charts
import CoreSpotlight
import PhotosUI
import TipKit
import YuzhangShared
import YuzhangDomain
import YuzhangFinance
import YuzhangAI
import YuzhangData
import YuzhangTrust
import YuzhangProduct

// 语账 App 壳：组装依赖图（组合根）并承载根视图。
// 业务逻辑全部在包内；这里只做构造与注入（Product 层经 FinancialAPI 访问内核，INV-04）。

/// 启动性能观测（PRD §13.2 冷启动 <1.5s 的可测点；os.Logger 可被 Instruments 与 log show 读取）。
enum LaunchMetrics {
    static let processStart = Date()
    private static let logger = Logger(subsystem: "app.yuzhang", category: "launch")
    /// 最近一次冷启动各阶段耗时（ms）。Strict Concurrency 下用锁保护（启动路径可能跨线程）。
    private static let stagesBox = OSAllocatedUnfairLock(initialState: [String: Int]())

    static func mark(_ label: String) {
        let ms = Int(Date().timeIntervalSince(processStart) * 1000)
        let snapshot = stagesBox.withLock { stages -> [String: Int] in
            stages[label] = ms
            return stages
        }
        logger.info("[launch] \(label, privacy: .public) +\(ms, privacy: .public)ms")
        // 关键里程碑落盘：便于在设备上无 Xcode 时也能量化冷启动（首帧 = 用户真正看到内容）
        if label == "home-first-frame" {
            UserDefaults.standard.set(ms, forKey: "yuzhang.lastLaunchMs")
            UserDefaults.standard.set(snapshot, forKey: "yuzhang.lastLaunchStages")
        } else if label == "refresh-done", UserDefaults.standard.object(forKey: "yuzhang.lastLaunchMs") == nil {
            UserDefaults.standard.set(ms, forKey: "yuzhang.lastRefreshMs")
        }
    }

    /// 展示用的启动耗时文案。
    ///
    /// 优先"冷启动到首帧"；首次启动可能没打上首帧点，这时**退回刷新耗时**——
    /// 此前 `lastRefreshMs` 一直在写、却没人读，于是关于页只能显示"未记录"，
    /// 把一个已经测到的数字藏了起来（回落值本来就该被用上）。
    static var displayText: String {
        if let ms = lastLaunchMs { return "\(ms) ms" }
        if let ms = lastRefreshMs { return "约 \(ms) ms（首次启动）" }
        return "未记录"
    }

    /// 首次启动时的回落值（首屏未打点）。
    static var lastRefreshMs: Int? {
        UserDefaults.standard.object(forKey: "yuzhang.lastRefreshMs") as? Int
    }

    /// 冷启动总时长（到首页首帧），未记录时为 nil。
    static var lastLaunchMs: Int? {
        UserDefaults.standard.object(forKey: "yuzhang.lastLaunchMs") as? Int
    }

    /// 各阶段耗时摘要（供「我的 → 关于」展示；真机验证时不用翻容器）。
    static var lastStagesSummary: String? {
        guard let stages = UserDefaults.standard.dictionary(forKey: "yuzhang.lastLaunchStages") as? [String: Int],
              !stages.isEmpty else { return nil }
        let order = ["store-open", "categories-seeded", "refresh-done", "home-first-frame"]
        let parts = order.compactMap { key in stages[key].map { "\(label(key)) \($0)ms" } }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func label(_ key: String) -> String {
        switch key {
        case "store-open": return "打开账本"
        case "categories-seeded": return "预置分类"
        case "refresh-done": return "数据就绪"
        case "home-first-frame": return "首帧"
        default: return key
        }
    }
}

@main
struct YuzhangApp: App {
    @State private var model = AppModel()

    init() {
        LaunchMetrics.mark("app-init")
        // TipKit：渐进引导（每条 tip 默认只显示一次；用户看过即消失，不骚扰）
        try? Tips.configure([
            .displayFrequency(.immediate),
            .datastoreLocation(.applicationDefault),
        ])
        // QA/截图：隐藏全部引导气泡（TipKit 官方测试接口），避免遮挡被截内容
        if UserDefaults.standard.bool(forKey: "yuzhang.debugHideTips") {
            Tips.hideAllTipsForTesting()
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .task { await model.bootstrap() }
        }
    }
}

@Observable
final class AppModel {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone.current
        return c
    }()
    private var store: LedgerStore?
    private var api: FinancialAPI?
    private var pipeline: RecordPipeline?
    /// 提醒调度端口（ActionKernel 的真实执行器；此前被创建后丢弃）
    private(set) var reminders: UserNotificationReminderPort?
    private let clock = SystemClock()
    private let timeZone = TimeZone.current

    // 云端 AI 设置（「不冻结」层：Provider 可换；Key 存 UserDefaults 属骨架级，正式版迁移 Keychain）
    var cloudAIEnabled: Bool = UserDefaults.standard.bool(forKey: "yuzhang.cloudAI.enabled")
    /// 密钥存取：Keychain 优先，并做一次性搬迁（旧版本存在 UserDefaults 里）。
    nonisolated static let secrets: any SecretStoring = KeychainSecretStore()
    static let legacyCloudKeyDefaultsKey = "yuzhang.cloudAI.key"

    var cloudAPIKey: String = AppModel.loadCloudAPIKey()
    var cloudBaseURL: String = UserDefaults.standard.string(forKey: "yuzhang.cloudAI.baseURL") ?? "https://api.deepseek.com/v1"
    var cloudModel: String = UserDefaults.standard.string(forKey: "yuzhang.cloudAI.model") ?? "deepseek-chat"

    // 云端小票识别（百度 OCR）：**默认关闭**。
    // 它与云端 AI 是两件不同的事：开启后**小票图片本身会离开设备**，
    // 而产品默认承诺是"数据只存本机、图片不上传"，所以必须是用户显式打开的可选项。
    var cloudOCREnabled: Bool = UserDefaults.standard.bool(forKey: "yuzhang.cloudOCR.enabled")
    var baiduAppID: String = UserDefaults.standard.string(forKey: "yuzhang.baidu.appID") ?? ""
    var baiduAPIKey: String = AppModel.loadBaiduSecret(AppModel.baiduAPIKeySecret)
    var baiduSecretKey: String = AppModel.loadBaiduSecret(AppModel.baiduSecretKeySecret)
    nonisolated static let baiduAPIKeySecret = "yuzhang.baidu.apiKey"
    nonisolated static let baiduSecretKeySecret = "yuzhang.baidu.secretKey"


    var session = RecordSession()
    private(set) var homeState: HomeState?
    private(set) var accounts: [Account] = []
    private(set) var transactions: [YuzhangDomain.Transaction] = []
    private(set) var categories: [CategoryRecord] = []
    var askInput: String = ""
    enum AskResult {
        case analysis(FinancialAnswer)
        case decision(DecisionAnswer)
        case scenario(ScenarioResult, ScenarioQuestion)
    }
    private(set) var lastAskResult: AskResult?

    /// 一轮问答（对话历史：Ask 是对话，不是一次性查询）。
    struct AskExchange: Identifiable {
        let id = UUID()
        let question: String
        let result: AskResult
        let grounded: GroundedAnswer?
        let at: Date
    }
    private(set) var askHistory: [AskExchange] = []

    /// 追问建议：基于上一轮的问题类型给出下一步最可能想问的。
    /// **只给真能答的**（见 AskSuggestions：答不了的问题宁可不提出，也别让用户点出死胡同）。
    var followUps: [String] {
        guard let last = askHistory.last else { return [] }
        switch last.result {
        case .analysis(let answer):
            return AskSuggestions.followUps(after: answer.intent)
        case .decision, .scenario:
            return AskSuggestions.followUpsAfterDecisionOrScenario
        }
    }

    /// 兼容旧引用
    var lastAnswer: FinancialAnswer? {
        if case let .analysis(answer) = lastAskResult { return answer }
        return nil
    }
    private(set) var bootstrapError: String?
    private(set) var ledgerVersion: Int64 = 0
    /// 首次数据读取是否完成。
    /// 用途：数据还没读出来时列表不能显示成"空"——那会让用户以为账户/账目没了。
    private(set) var didCompleteFirstRefresh = false
    /// 导出产物（文件 URL）。分享**文件**而不是字符串：字符串在分享面板里只能复制文本，
    /// 存不成 .csv，也打不开 Numbers/Excel。
    var exportFileURL: URL?
    var importMessage: String?
    private(set) var recentAIRuns: [AIRun] = []
    private(set) var onboardingDone: Bool = UserDefaults.standard.bool(forKey: "yuzhang.onboarding.done")
    private(set) var weeklyPushEnabled: Bool = UserDefaults.standard.bool(forKey: "yuzhang.weeklyPush.enabled")
    /// 系统通知权限是否被拒（界面据此如实说明，而不是让用户以为开着就会响）。
    private(set) var notificationPermissionDenied: Bool = false
    private(set) var evidenceTransactions: [YuzhangDomain.Transaction] = []
    var evidenceTitle: String?

    @MainActor
    /// 已接受的隐私政策版本（只存版本号，不存任何个人信息）。
    var acceptedPolicyVersion: String? {
        UserDefaults.standard.string(forKey: LegalConsent.acceptedPolicyVersionKey)
    }

    /// 记住用户已阅读当前版本的政策（政策更新后会再次告知）。
    func recordLegalConsent() {
        UserDefaults.standard.set(LegalText.privacyPolicyVersion, forKey: LegalConsent.acceptedPolicyVersionKey)
        needsPrivacyNotice = false
    }

    /// 政策有实质性变更时，回到 App 也再告知一次。
    ///
    /// 用**存储属性**而不是计算属性：计算属性读 UserDefaults，@Observable 追踪不到，
    /// 界面在用户点"我已阅读"之后不会重绘。
    /// 此前 `needsPrivacyNotice` 是个没人调用的计算属性——政策改版时用户永远不会被告知。
    private(set) var needsPrivacyNotice: Bool = LegalConsent.needsNotice(
        acceptedVersion: UserDefaults.standard.string(forKey: LegalConsent.acceptedPolicyVersionKey)
    )

    func completeOnboarding() {
        UserDefaults.standard.set(true, forKey: "yuzhang.onboarding.done")
        onboardingDone = true
    }

    /// 同步系统通知权限状态（进入「我的」页时调用）。
    @MainActor
    func refreshNotificationPermission() async {
        notificationPermissionDenied = await UserNotificationReminderPort().notificationAuthorizationDenied()
    }

    /// 每周摘要开关（用户可开可关）。此前只有 onboarding 那一个"开启"写入点，
    /// 用户一旦开了就再也关不掉——通知这种打扰型设置不能只能开不能关。
    @MainActor
    func setWeeklyPush(_ enabled: Bool) async {
        UserDefaults.standard.set(enabled, forKey: "yuzhang.weeklyPush.enabled")
        weeklyPushEnabled = enabled
        if enabled {
            await enableWeeklyPushFromOnboarding()
        } else {
            UserNotificationReminderPort().cancelWeeklySummary()
            notice("已关闭每周摘要")
        }
    }

    /// 开启每周摘要推送（首次前弹权限；CocoaPods 无）。每周日 20:00。
    @MainActor
    func enableWeeklyPushFromOnboarding() async {
        let port = UserNotificationReminderPort()
        // 每周重复（此前排的是"下一次周日"且只响一次，与「每周摘要」这个名字不符）
        do {
            try await port.scheduleWeekySummary()
            UserDefaults.standard.set(true, forKey: "yuzhang.weeklyPush.enabled")
            weeklyPushEnabled = true
        } catch {
            notice("开启每周摘要失败：\(error.localizedDescription)", isError: true)
        }
    }

    static func nextWeekday(_ weekday: Int, hour: Int) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        var comps = DateComponents()
        comps.weekday = weekday
        comps.hour = hour
        comps.minute = 0
        return cal.nextDate(after: Date(), matching: comps, matchingPolicy: .nextTime) ?? Date().addingTimeInterval(7 * 86_400)
    }

    /// Evidence 下钻：加载分类交易 + sheet 标题。
    @MainActor
    func loadEvidence(categoryName: String) async {
        evidenceTitle = categoryName
        evidenceTransactions = transactions(categoryName: categoryName)
    }
    /// Evidence 下钻：按分类名过滤的交易（Ask 页点击证据行触发）。
    /// 用户主动改的东西一律要让结果可见：成功给一行确认，失败说明原因。
    /// 静默 try? 会造成"我明明改了啊"——这是被用户实际投诉过的一类问题。
    @MainActor
    func deleteCategory(_ category: CategoryRecord) async {
        guard let store else { return }
        let report: LedgerStore.CategoryDeletionReport
        do { report = try await store.deleteCategory(category.id) }
        catch { notice("删除分类失败：\(error.localizedDescription)", isError: true); return }
        // 连带清理要**说出来**：用户会关心"我那笔预算去哪了"
        var message = "已删除「\(category.name)」"
        if report.transactionsMoved > 0 { message += "，\(report.transactionsMoved) 笔账目归入「其他」" }
        if report.budgetRemoved { message += "，该分类的月度预算一并取消" }
        notice(message)
        await refresh()
    }

    @MainActor
    func setDefaultAccount(_ account: Account) async {
        guard let store else { return }
        do { try await store.setDefaultAccount(account.id) }
        catch { notice("设置默认账户失败：\(error.localizedDescription)", isError: true); return }
        notice("默认账户已改为「\(account.name)」")
        await refresh()
    }

    @MainActor
    func renameCategory(_ category: CategoryRecord, to newName: String) async {
        guard let store else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != category.name else { return }
        do { try await store.renameCategory(category.id, to: trimmed) }
        catch { notice("重命名失败：\(error.localizedDescription)", isError: true); return }
        notice("已改名为「\(trimmed)」")
        await refresh()
    }

    @MainActor
    func renameAccount(_ account: Account, to newName: String) async {
        guard let store else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != account.name else { return }
        do { try await store.renameAccount(account.id, to: trimmed) }
        catch { notice("重命名失败：\(error.localizedDescription)", isError: true); return }
        notice("已改名为「\(trimmed)」")
        await refresh()
    }

    @MainActor
    func loadAIRuns() async {
        guard let store else { return }
        recentAIRuns = (try? await store.fetchRecentAIRuns(limit: 10)) ?? []
    }

    /// 分类名查表（refresh 时重建一次）。
    /// 列表/搜索原先给每笔交易做一次线性扫描（O(笔数 × 分类数)），2 万笔时会明显卡。
    private(set) var categoryNameByID: [CategoryID: String] = [:]

    var detailTransaction: YuzhangDomain.Transaction?

    // MARK: - 订阅（Pro）

    /// 订阅通道：生产用 StoreKit，QA/预览可用 Mock（由 bootstrap 注入）。
    var subscriptions: (any SubscriptionPort)?
    private(set) var entitlement: Entitlement = .free
    private(set) var proProducts: [SubscriptionProduct] = []
    var showPaywall = false
    private(set) var purchaseInFlight = false

    /// 门控的**唯一入口**：界面一律问它，不自己判断 isPro。
    func allows(_ feature: ProFeature) -> Bool {
        FeatureGate.allows(feature, entitlement: effectiveEntitlement)
    }

    /// QA/截图：`yuzhang.debugPro=true` 直接按 Pro 呈现（正常用户走不到）。
    var effectiveEntitlement: Entitlement {
        if UserDefaults.standard.bool(forKey: "yuzhang.debugPro") {
            return .pro(expiresAt: nil, isInGracePeriod: false)
        }
        return entitlement
    }

    @MainActor
    func refreshEntitlement() async {
        guard let subscriptions else { return }
        entitlement = await subscriptions.currentEntitlement()
    }

    @MainActor
    func loadProProducts() async {
        guard let subscriptions else { return }
        proProducts = await subscriptions.products()
    }

    @MainActor
    func purchase(_ productID: String) async {
        guard let subscriptions, !purchaseInFlight else { return }
        purchaseInFlight = true
        defer { purchaseInFlight = false }
        do {
            entitlement = try await subscriptions.purchase(productID: productID)
            showPaywall = false
            notice("已开通 Pro，谢谢支持")
        } catch let error as SubscriptionError {
            // 用户取消不该弹错误（那是他的选择）；其余如实说明
            switch error {
            case .cancelled: break
            case .pending: notice("购买待确认（可能需要家长批准）", isError: true)
            case .unavailable: notice("暂时没有可订阅的商品，请稍后再试", isError: true)
            case .failed(let reason): notice("购买未完成：\(reason)", isError: true)
            }
        } catch {
            notice("购买未完成：\(error.localizedDescription)", isError: true)
        }
    }

    @MainActor
    func restorePurchases() async {
        guard let subscriptions else { return }
        do {
            entitlement = try await subscriptions.restore()
            if entitlement.isPro {
                showPaywall = false
                notice("已恢复 Pro")
            } else {
                notice("没有找到可恢复的订阅", isError: true)
            }
        } catch {
            notice("恢复失败：\(error.localizedDescription)", isError: true)
        }
    }

    /// 订阅状态（「我的」页展示）。
    var subscriptionStatusText: String {
        if effectiveEntitlement.isPro {
            return effectiveEntitlement.renewalDescription ?? "已开通"
        }
        return "免费版（记账永久免费）"
    }

    /// 当前会不会联网、为什么——把事实摊开，而不是让用户去读政策。
    var networkUsageSummary: String {
        if cloudAIEnabled, !cloudAPIKey.isEmpty {
            return "云端 AI 已开启（提问时会发送口径摘要）"
        }
        return "当前不联网（记录外币时才查一次汇率）"
    }

    /// 清空**全部**本地数据：账本 + 小票图片 + 云端 AI 密钥。
    ///
    /// 为什么必须有这个入口：隐私政策要写"你怎么删除数据"，而在此之前 App 里
    /// **没有任何删除路径**——只能卸载重装。承诺与能力对不上。
    /// 清空后立刻重建最小可用状态（默认分类 + 一个现金账户），不让用户面对一个坏掉的空壳。
    @MainActor
    func wipeAllData() async {
        guard let store else { return }
        do {
            _ = try await store.wipeAllData()
        } catch {
            notice("清空失败：\(error.localizedDescription)", isError: true)
            return
        }
        // 账本之外的副本一并清掉（小票图片 / 搜索索引 / 小组件快照 / 设置里的金额）。
        // 走 LocalDataPurger：有端口、有报告、有测试——隐私承诺才不是一句散文。
        let purgeReport = await LocalDataPurger.purge(
            sideChannels: [ReceiptImagePurger(), SpotlightPurger(), WidgetSnapshotPurger()]
        )
        // 云端 AI 密钥也清掉（它属于"我的数据"）
        Self.secrets.delete(Self.legacyCloudKeyDefaultsKey)
        UserDefaults.standard.removeObject(forKey: Self.legacyCloudKeyDefaultsKey)
        cloudAPIKey = ""

        // 重建最小可用状态：默认分类 + 一个现金账户（否则首页空得没法用）
        do {
            try await store.seedDefaultCategories()
            if try await store.fetchAccounts().isEmpty {
                _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0)
            }
        } catch {
            notice("清空后重建基础数据失败：\(error.localizedDescription)", isError: true)
        }
        pendingDrafts = []
        detailTransaction = nil
        receiptRawText = nil
        receiptAmountCandidates = []
        receiptRows = []
        receiptScanNote = nil
        await refresh()
        await reloadRecurringPlans()
        // 如实说明清掉了什么（报告来自 purger，不是手写文案）
        var summary = "已清空全部本地数据"
        if purgeReport.receiptImagesRemoved > 0 { summary += "（小票 \(purgeReport.receiptImagesRemoved) 张" }
        else { summary += "（" }
        summary += "、搜索索引、快照"
        if !purgeReport.preferenceKeysCleared.isEmpty { summary += "、设置里的金额" }
        summary += "）"
        notice(summary)
    }

    /// 清空流程的三个"账本之外的副本"渠道。
    private struct ReceiptImagePurger: LocalDataPurging {
        func clearReceiptImages() async -> Int {
            guard let directory = AppModel.receiptsDirectory() else { return 0 }
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            var removed = 0
            for file in files where (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
            return removed
        }
        func clearSearchIndex() async {}
        func clearWidgetSnapshot() async {}
    }

    private struct SpotlightPurger: LocalDataPurging {
        func clearReceiptImages() async -> Int { 0 }
        func clearSearchIndex() async { await SpotlightIndex.clear() }
        func clearWidgetSnapshot() async {}
    }

    private struct WidgetSnapshotPurger: LocalDataPurging {
        func clearReceiptImages() async -> Int { 0 }
        func clearSearchIndex() async {}
        func clearWidgetSnapshot() async { WidgetSnapshotStore.clear() }
    }

    /// 小票图片目录：Documents/receipts。
    static func receiptsDirectory() -> URL? {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let directory = documents.appendingPathComponent("receipts", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory
    }

    /// 保存小票图片，返回**文件名**（不是绝对路径——App 更新会换容器目录，
    /// 存绝对路径下次就打不开了）。
    static func saveReceiptImage(_ data: Data) -> String? {
        guard let directory = receiptsDirectory() else { return nil }
        let name = UUID().uuidString + ".jpg"
        do {
            try data.write(to: directory.appendingPathComponent(name), options: .atomic)
            return name
        } catch {
            return nil
        }
    }

    /// 读取小票图片（详情页展示用）。读不到就返回 nil，界面如实降级。
    static func receiptImageURL(named name: String) -> URL? {
        guard let directory = receiptsDirectory() else { return nil }
        let url = directory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 全局一次性提示（成功/失败）。改分类、改账户名这类动作发生在「我的」页，
    /// 而 RecordSession 的错误只渲染在首页输入条——在那儿报错等于没报。
    struct UserNotice: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let isError: Bool
    }
    var userNotice: UserNotice?

    @MainActor
    func notice(_ text: String, isError: Bool = false) {
        withAnimation(.snappy) { userNotice = UserNotice(text: text, isError: isError) }
    }

    /// 单笔编辑（分类/备注）：金额不可改（改金额 = 删除重记，保不变量）。
    @MainActor
    /// 只改分类/备注（不动金额与时间）：走元数据更新，不冲销重记，账本更干净。
    /// 写失败必须让用户看见——静默吞掉会导致"我明明改了啊"。（交付清单：不许 try? 吞写失败）
    func updateTransactionMetadata(_ tx: YuzhangDomain.Transaction, categoryID: CategoryID?, note: String?) async {
        guard let store else { return }
        do {
            try await store.updateTransactionMetadata(tx.id, categoryID: categoryID, note: note)
        } catch {
            session.fail("保存失败：\(error.localizedDescription)")
            return
        }
        detailTransaction = nil
        await refresh()
    }

    /// 证据下钻：某分类的交易。
    /// 性能：原先对每笔交易各发一次 findCategoryName（O(n) 次数据库往返），
    /// 改为用已缓存的 categories 建一次 id→name 映射（O(1) 查表）。
    @MainActor
    func transactions(categoryName: String) -> [YuzhangDomain.Transaction] {
        let nameByID = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })
        return transactions.filter { tx in
            guard let cid = tx.categoryID else { return false }
            return nameByID[cid] == categoryName
        }
    }
    /// 自主授权矩阵（AutonomyPolicy 的冻结默认表，逐能力可解释）。
    /// 自主授权的用户选择（覆盖冻结默认）。`autonomyRevision` 用来让 @Observable 感知内部写入。
    let autonomy = AutonomySettings()
    private(set) var autonomyRevision = 0

    @MainActor
    func setAutonomy(_ level: AutonomyLevel, for capability: Capability) {
        autonomy.set(level, for: capability)
        autonomyRevision += 1
    }

    @MainActor
    func resetAutonomy() {
        autonomy.resetToFrozenDefaults()
        autonomyRevision += 1
        notice("自主授权已恢复默认档位")
    }

    @MainActor
    func createCategory(name: String, kind: CategoryKind) async {
        guard let store else { return }
        do {
            let record = try await store.createCategory(name: name, kind: kind)
            notice("已新增分类「\(record.name)」")
            await refresh()
        } catch {
            notice("新建分类失败：\(error.localizedDescription)", isError: true)
        }
    }

    /// 自主授权摘要（读**用户设置**，不再是写死的冻结默认）。
    var autonomySummary: [(String, String)] {
        let policy = AutonomyPolicy()
        let settings = AutonomySettings(defaults: .standard, frozenDefaults: policy)
        func label(_ capability: Capability) -> String {
            switch settings.level(for: capability) {
            case .observe: return "仅观察"
            case .explain: return "仅解释"
            case .suggest: return "建议"
            case .prepare: return "备好待确认"
            case .confirm: return "需确认"
            case .auto: return "自动"
            case .delegate: return "可委托"
            }
        }
        return [
            ("分类", label(.categorization)),
            ("提醒", label(.reminder)),
            ("洞察", label(.insight)),
            ("目标建议", label(.goalSuggestion)),
            ("预算调整", label(.budgetChange)),
            ("记账确认", label(.transaction)),
            ("转账", label(.transfer)),
        ]
    }

    @MainActor
    func bootstrap() async {
        guard store == nil else { return }
        do {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let store = try LedgerStore(path: docs.appending(path: "yuzhang.sqlite").path)
            self.store = store
            LaunchMetrics.mark("store-open")
            try await store.seedDefaultCategories()
            LaunchMetrics.mark("categories-seeded")

            // 冷启动只问主币种一个问题的第一版：若无账户，自动建默认账户（人民币现金）
            if try await store.fetchAccounts().isEmpty {
                _ = try await store.createAccount(
                    name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
                )
            }
            let clock = self.clock
            let timeZone = self.timeZone
            let fx = CachedFXProvider()
            fx.setFetcher { from, to in
                // frankfurter.app（欧洲央行免费汇率，无 Key）：/latest?from=JPY&to=CNY
                guard var comps = URLComponents(string: "https://api.frankfurter.app/latest") else { return nil }
                comps.queryItems = [URLQueryItem(name: "from", value: from.rawValue), URLQueryItem(name: "to", value: to.rawValue)]
                guard let url = comps.url,
                      let (data, resp) = try? await URLSession.shared.data(from: url),
                      (resp as? HTTPURLResponse)?.statusCode == 200,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rates = json["rates"] as? [String: Double],
                      let rate = rates[to.rawValue] else { return nil }
                return Decimal(rate)
            }
            let pipeline = RecordPipeline(
                ledger: store, merchants: store, categories: store,
                clock: clock, timeZone: timeZone, fx: fx,
                // 把用户在「自主授权」里的选择真正接到执行路径上；
                // 不注入的话闸门会退回冻结档位，那个设置就还是假的。
                autonomy: AutonomyGate(levels: UserChosenAutonomyLevels(settings: autonomy))
            )
            self.pipeline = pipeline
            LaunchMetrics.mark("pipeline-ready")
            self.api = FinancialAPI(
                pipeline: pipeline,
                agent: TransactionAgent(gateway: buildCloudGateway(), onDeviceGateway: FoundationModelsProvider()),
                clock: clock, timeZone: timeZone
            )
            reminders = UserNotificationReminderPort()
            // 订阅通道：StoreKit（未配置商品时会返回空列表，付费墙如实说明）
            subscriptions = StoreKitSubscriptionStore()
            entitlement = await subscriptions?.currentEntitlement() ?? .free
            _ = try? await store.abandonStaleAIRuns()   // 审计收尾：清掉进程被杀留下的孤儿 running
            LaunchMetrics.mark("bootstrap-done")
            await refresh()
            // 重复计划到期 → 生成待确认草稿（只生成草稿，不动账本；幂等靠 period_key 唯一约束）
            await materializeRecurringPlans()
            // QA/演示直通：预设问题自动执行（验证 Ask 三路结果用）
            if let debugAsk = UserDefaults.standard.string(forKey: "yuzhang.debugAsk"), !debugAsk.isEmpty {
                UserDefaults.standard.removeObject(forKey: "yuzhang.debugAsk")
                await ask(debugAsk)
            }
            // QA/截图钩子（仅调试构建使用；正常用户不会设置这些 key）。
            // 每个钩子各自独立判断，**不要嵌套**——上一次就是因为插入时落进了
            // 上一个钩子的花括号里，导致"设了开关却没反应"。
            await runDebugHooks()
            LaunchMetrics.mark("refresh-done")
        } catch {
            bootstrapError = String(describing: error)
        }
    }

    /// QA/截图钩子集合。集中在一处、彼此独立，避免再次出现"钩子被嵌套进另一分支"的问题。
    @MainActor
    private func runDebugHooks() async {
        let defaults = UserDefaults.standard

        // QA/截图：yuzhang.debugRecord="房贷还款 4823 每个月15号都还" 直接走一次记账
        if let text = defaults.string(forKey: "yuzhang.debugRecord"), !text.isEmpty {
            await submitRecord(text)
        }

        if let count = defaults.object(forKey: "yuzhang.debugDrafts") as? Int, count > 0 {
            injectDebugDrafts(count)
            if defaults.bool(forKey: "yuzhang.debugDraftEdit") {
                editingDraftID = pendingDrafts.first?.id
            }
        }

        // QA/截图：走真实入账路径全确认（顺带回归确认链路与重复计划建立）
        if defaults.bool(forKey: "yuzhang.debugConfirmDrafts") {
            await confirmAll()
        }

        // 直接跑完整小票流程（识别 → 抽取 → 确认队列），用于回归金额是否取对
        if let path = defaults.string(forKey: "yuzhang.debugReceiptImage"), !path.isEmpty {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                await submitReceipt(imageData: data)
            } else {
                notice("读不到 QA 小票图片：\(path)", isError: true)
            }
        }

        // QA/截图：yuzhang.debugPaywall=true 直接打开付费墙
        if defaults.bool(forKey: "yuzhang.debugPaywall") {
            showPaywall = true
        }

        // 打开第一笔交易详情（验证从二级页也能弹出 sheet）
        if defaults.bool(forKey: "yuzhang.debugOpenDetail") {
            detailTransaction = transactions.first { $0.financialStatus == .active }
        }
    }

    /// QA/截图专用：预置待确认草稿（仅 debugDrafts 打开时调用，正常用户永远走不到）。
    @MainActor
    func injectDebugDrafts(_ count: Int) {
        let samples: [(merchant: String, category: String, minor: Int64)] = [
            ("川味小馆", "餐饮", 8_800), ("全家便利店", "日常", 2_350),
            ("滴滴出行", "交通", 1_260), ("星巴克", "餐饮", 4_500),
        ]
        for index in 0..<count {
            let sample = samples[index % samples.count]
            let extraction = TransactionExtraction(
                amount: MoneyCandidate(minorUnits: sample.minor, currency: .cny, confidence: FieldConfidence(0.9)),
                merchant: sample.merchant,
                category: sample.category,
                type: .expense
            )
            let draft = TransactionDraft(
                extraction: extraction,
                resolvedAmount: Money(unchecked: sample.minor, currency: .cny),
                resolvedDate: clock.now(),
                resolvedAccountID: accounts.first?.id,
                // 与真实管线一致：按名字反查分类 ID（否则编辑器里显示"未分类"）
                resolvedCategoryID: categories.first { $0.name == sample.category }?.id,
                type: .expense
            )
            pendingDrafts.append(PendingDraft(draft: draft, raw: "\(sample.merchant) 合计 \(Double(sample.minor) / 100)"))
        }
    }

    /// 云端 AI（用户开启后）：RecordingGateway 装饰器把每次调用落 ai_runs 审计链。
    private func buildCloudGateway() -> (any LLMGateway)? {
        guard cloudAIEnabled, !cloudAPIKey.isEmpty, let url = URL(string: cloudBaseURL), let store else { return nil }
        let provider = OpenAICompatibleProvider(config: OpenAICompatibleConfig(
            baseURL: url, apiKey: cloudAPIKey, model: cloudModel
        ))
        return RecordingLLMGateway(inner: provider, recorder: store)
    }

    /// 读取云端 API Key：先看安全存储，再把历史遗留的 UserDefaults 明文搬迁过来。
    /// 搬迁失败（例如 Keychain 不可用）时**保留旧值**——宁可暂时还在明文里，
    /// 也不能让用户"密钥丢了"。
    nonisolated static func loadCloudAPIKey() -> String {
        if let existing = secrets.read(legacyCloudKeyDefaultsKey) {
            YuzhangLog.info("cloud key: 从安全存储读取")
            return existing
        }
        let migrated = SecretMigration.migrateToSecureStore(
            key: legacyCloudKeyDefaultsKey, secureStore: secrets
        )
        let value = secrets.read(legacyCloudKeyDefaultsKey) ?? ""
        // 搬迁结果要说清楚：Keychain 不可用时会保留明文（宁可这样也不能让密钥"丢了"），
        // 但这件事不能悄悄发生——运维/排查时需要看得到。
        YuzhangLog.info("cloud key: 搬迁=\(migrated) 读取到=\(value.isEmpty ? "空" : "有值")")
        return value
    }

    /// 百度 OCR 的两个密钥：只进 Keychain，不进 UserDefaults（与云端 AI Key 同一纪律）。
    nonisolated static func loadBaiduSecret(_ key: String) -> String {
        secrets.read(key) ?? ""
    }

    /// 保存云端小票识别设置。密钥写 Keychain；写失败要**如实告知**，不能假装存好了。
    @MainActor
    func saveCloudOCRSettings() {
        UserDefaults.standard.set(cloudOCREnabled, forKey: "yuzhang.cloudOCR.enabled")
        UserDefaults.standard.set(
            baiduAppID.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "yuzhang.baidu.appID"
        )
        var failed = false
        for (value, key) in [(baiduAPIKey, Self.baiduAPIKeySecret), (baiduSecretKey, Self.baiduSecretKeySecret)] {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                Self.secrets.delete(key)
            } else if !Self.secrets.save(trimmed, for: key) {
                failed = true
            }
        }
        if failed, cloudOCREnabled {
            notice("系统钥匙串暂不可用，百度密钥没能保存。请稍后再试一次。", isError: true)
        }
    }

    /// 本次小票识别要用哪些来源（本机始终参与；云端仅在用户开启且密钥齐全时加入）。
    nonisolated var receiptTextSources: [any ReceiptTextRecognizing] {
        var sources: [any ReceiptTextRecognizing] = [OnDeviceReceiptText()]
        // QA/截图：密钥从沙盒里的 JSON 读，避免为了验收把密钥写进 UserDefaults。
        if let qa = Self.debugBaiduCredentials() {
            sources.append(BaiduOCRText(credentials: qa))
        } else if cloudOCREnabled {
            let credentials = BaiduOCRText.Credentials(apiKey: baiduAPIKey, secretKey: baiduSecretKey)
            if credentials.isComplete { sources.append(BaiduOCRText(credentials: credentials)) }
        }
        return sources
    }

    /// QA/截图专用：`yuzhang.debugBaiduCredentialsPath` 指向一个 JSON（{"apiKey":…,"secretKey":…}）。
    nonisolated static func debugBaiduCredentials() -> BaiduOCRText.Credentials? {
        guard let path = UserDefaults.standard.string(forKey: "yuzhang.debugBaiduCredentialsPath"),
              !path.isEmpty,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let apiKey = object["apiKey"], let secretKey = object["secretKey"] else { return nil }
        return BaiduOCRText.Credentials(apiKey: apiKey, secretKey: secretKey)
    }

    /// 保存云端 AI 设置并热重建 agent（无需重启）。
    @MainActor
    func saveCloudSettings() async {
        UserDefaults.standard.set(cloudAIEnabled, forKey: "yuzhang.cloudAI.enabled")
        // 密钥只进 Keychain；旧位置若还残留则一并抹掉（不留明文副本）
        let trimmedKey = cloudAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.isEmpty {
            Self.secrets.delete(Self.legacyCloudKeyDefaultsKey)
            UserDefaults.standard.removeObject(forKey: Self.legacyCloudKeyDefaultsKey)
        } else if Self.secrets.save(trimmedKey, for: Self.legacyCloudKeyDefaultsKey) {
            // 写进安全存储成功 → 抹掉可能存在的明文副本
            UserDefaults.standard.removeObject(forKey: Self.legacyCloudKeyDefaultsKey)
        } else {
            // 安全存储不可用时**不能假装存好了**：保留一份本机明文保证 AI 仍能用，
            // 但必须明确告诉用户"密钥存在本机、不是系统钥匙串"。
            UserDefaults.standard.set(trimmedKey, forKey: Self.legacyCloudKeyDefaultsKey)
            notice("系统钥匙串暂不可用，密钥已存在本机（仅此设备）。建议稍后在「我的」里重新保存一次。", isError: true)
        }
        UserDefaults.standard.set(cloudBaseURL, forKey: "yuzhang.cloudAI.baseURL")
        UserDefaults.standard.set(cloudModel, forKey: "yuzhang.cloudAI.model")
        guard let pipeline else { return }
        api = FinancialAPI(
            pipeline: pipeline,
            agent: TransactionAgent(gateway: buildCloudGateway(), onDeviceGateway: FoundationModelsProvider()),
            clock: clock, timeZone: timeZone
        )
    }

    @MainActor
    func refresh() async {
        guard let store, let api else { return }
        accounts = (try? await store.fetchAccounts()) ?? []
        transactions = (try? await store.fetchTransactions()) ?? []
        categories = (try? await store.fetchCategories()) ?? []
        categoryNameByID = TransactionListBuilder.categoryNames(categories)
        let version = (try? await store.currentLedgerVersion()) ?? 0
        ledgerVersion = version
        await buildIntelligenceSnapshot()
        homeState = makeHomeState(version: version)
        // 小组件共享快照：**每次刷新后写一次**（此前这份写入从未被调用过，
        // 于是即使小组件存在也只会显示"无数据"）。失败不影响主链路。
        writeWidgetSnapshot()
        if eventsLoaded { sheet = balanceSheet() }   // 已加载过事件表时同步刷新资产负债表
        await maybeNotifyPrimaryInsight()
    }

    /// 引擎层 → 可见层：一次计算，供首页多卡片复用。
    /// 顺序有依赖：画像/现金流 → 控制塔候选 → 仲裁留档 → Learning Runtime → 记忆与模型。
    /// （此前这段被增量编辑破坏过：一段 if 少了大括号，导致 workQueue/画像/曲线
    ///   全被关进 if 里，只在极少数情况下执行——症状是画像与曲线时有时无。）
    @MainActor
    private func buildIntelligenceSnapshot() async {
        guard let store else { return }
        let goals = (try? await store.fetchGoals()) ?? []
        recurring = RecurringEngine.detect(transactions: transactions, categories: categories, currency: .cny, reference: Date())
        incomeModel = IncomeModelEngine.model(transactions: transactions, currency: .cny, reference: Date())
        goalProgress = goals.map { ($0, GoalEngine.progress(goal: $0, transactions: transactions, reference: Date())) }
        forecast = ForecastEngine.expenseForecast(transactions: transactions, reference: Date(), lookbackDays: 30, days: 30, currency: .cny)

        let cal = calendar
        let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: Date())) ?? Date()
        let lastMonthStart = cal.date(byAdding: .month, value: -1, to: monthStart) ?? monthStart
        hasComparableBaseline = transactions.contains { $0.occurredAt < monthStart }
        brief = BriefEngine.brief(
            transactions: transactions, goals: goals, recurring: recurring,
            current: currentMonthToDateInterval(reference: Date(), calendar: cal),
            baseline: DateInterval(start: lastMonthStart, duration: 30 * 86_400),
            currency: .cny, timeZone: timeZone, reference: Date()
        )

        // 目标计划（里程碑与预计完成）
        goalPlans = [:]
        for goal in goals {
            if let plan = PlanningEngine.plan(for: goal, transactions: transactions, reference: Date(), timeZone: timeZone) {
                goalPlans[goal.id] = plan
            }
        }

        // 分类预算（账本页进度 + 控制塔候选 + Ask 的 get_budgets 工具共用一份输出）
        let budgetRecords = (try? await store.fetchCategoryBudgets()) ?? []
        categoryBudgets = budgetRecords
        budgetStatuses = BudgetEngine.statuses(
            transactions: transactions, categories: categories, budgets: budgetRecords,
            reference: Date(), currency: .cny, calendar: calendar
        )

        // 个人财务画像（收入结构/固定支出/储蓄率/行为特征）——后续多个环节依赖它
        let merchantNames = (try? await store.fetchMerchantNames()) ?? [:]
        self.merchantNames = merchantNames
        profile = PersonalProfileEngine.build(
            transactions: transactions, merchantNames: merchantNames, recurring: recurring,
            incomeModel: incomeModel, lookbackDays: 90, reference: Date(),
            currency: .cny, timeZone: timeZone
        )

        // 30 天现金流轨迹（确定性推演：最低点 / 缓冲击穿日）
        let expectedIncomeDue: Date? = incomeModel.flatMap { model in
            let days = model.nextExpectedAt.timeIntervalSince(Date()) / 86_400
            return (days >= -7 && days <= 30) ? model.nextExpectedAt : nil
        }
        cashTimeline = CashFlowTimelineEngine.project(
            accounts: accounts, transactions: transactions, recurring: recurring,
            expectedIncomeMinor: expectedIncome30d(), incomeDueDate: expectedIncomeDue,
            bufferMinor: bufferMinor, days: 30, reference: Date(), currency: .cny, calendar: calendar
        )

        // 控制塔候选（全部来自确定性产物，按优先级分级；P0 只在真危险时出现）
        var candidates: [IntelligenceCandidate] = []
        // 预算偏快/超支 → P2（刻意不碰 O2/O3 硬约束：不该把"餐饮超了"喊成"现金要击穿"）
        candidates.append(contentsOf: BudgetEngine.candidates(from: budgetStatuses))
        for (goal, _) in goalProgress {
            if let plan = goalPlans[goal.id], plan.driftLevel == .severe || plan.driftLevel == .constraintBreach {
                let isBreach = plan.driftLevel == .constraintBreach
                candidates.append(IntelligenceCandidate(
                    source: "planning", title: "「\(goal.name)」计划偏离",
                    detail: plan.driftDays.map { "按当前速度预计晚约 \($0) 天" } ?? "按当前速度将错过计划节点",
                    priority: isBreach ? .p0 : .p1,
                    materiality: isBreach ? 0.9 : 0.65,
                    interventionValue: 0.7, requiresAction: true, evidenceCount: 3,
                    episodeKey: "plan-drift-\(goal.id.rawValue.uuidString)"
                ))
            }
        }
        let lifeEvents = LifeEventDetector.detect(transactions: transactions, income: incomeModel, reference: Date(), currency: .cny, timeZone: timeZone)
        for event in lifeEvents where event.kind == .incomeGap {
            candidates.append(IntelligenceCandidate(
                source: "lifeEvent", title: "预期收入未到账", detail: event.headline,
                priority: .p1, materiality: 0.75, interventionValue: 0.6,
                requiresAction: true, evidenceCount: 2, episodeKey: "income-gap"
            ))
        }
        for series in recurring where series.kind == .subscription {
            let days = Int(series.nextExpectedAt.timeIntervalSince(Date()) / 86_400)
            if days >= 0 && days <= 7 {
                candidates.append(IntelligenceCandidate(
                    source: "recurring", title: "订阅即将扣费",
                    detail: "约 \(YZMoney.format(minor: series.medianAmountMinor)) \(days == 0 ? "今天" : "\(days) 天后")扣费",
                    priority: .p2, materiality: 0.4, interventionValue: 0.5,
                    requiresAction: false, evidenceCount: 3,
                    episodeKey: "sub-\(series.merchantID.rawValue.uuidString)"
                ))
            }
        }
        if let timeline = cashTimeline, let breach = timeline.breachDate {
            candidates.append(IntelligenceCandidate(
                source: "cashFlowTimeline", title: "现金可能击穿安全底线",
                detail: "预计 \(Self.shortLabel(breach)) 触底至 \(YZMoney.format(minor: timeline.minimum.balanceMinor))",
                priority: .p0, materiality: 0.9, interventionValue: 0.8,
                requiresAction: true, evidenceCount: 3, episodeKey: "buffer-breach"
            ))
        }

        // 仲裁（优先级 + 注意力预算 + 通知门槛）+ 留档
        let pastInterventions = (try? await store.fetchInterventions(limit: 50)) ?? []
        let history = pastInterventions.map { (episodeKey: $0.episodeKey, at: $0.createdAt) }
        let tower = ControlTower.evaluate(
            trigger: .appLaunch, candidates: candidates,
            budget: AttentionBudget(
                dailyLimit: PolicyRegistry.default.int(.attentionDailyBudget), highPriorityLimit: 2,
                consumed: Self.consumedToday(history)
            ),
            notificationHistory: history,
            notificationPolicy: NotificationPolicy.from(.default),
            now: Date(), calendar: calendar
        )
        controlTower = tower
        for plan in tower.plans {
            let decision = tower.decisions.first { $0.candidateID == plan.candidate.id }
            let seenRecently = history.contains {
                $0.episodeKey == plan.candidate.episodeKey
                    && Date().timeIntervalSince($0.at) < Double(PolicyRegistry.default.int(.notificationCooldownHours)) * 3_600
            }
            if let decision, !seenRecently {
                try? await store.recordPriorityDecision(
                    candidateID: plan.candidate.id, episodeKey: plan.candidate.episodeKey,
                    rank: decision.rank, score: decision.score,
                    competingCount: decision.competingCandidates.count,
                    reason: decision.selectedReason, policyVersion: decision.policyVersion, at: Date()
                )
                let id = try? await store.recordIntervention(
                    episodeKey: plan.candidate.episodeKey, title: plan.candidate.title,
                    channel: plan.channel.rawValue, priority: plan.priority.rawValue,
                    reason: plan.reason, at: Date()
                )
                interventionIDs[plan.candidate.episodeKey] = id
            }
        }
        for record in pastInterventions where interventionIDs[record.episodeKey] == nil {
            interventionIDs[record.episodeKey] = record.id
        }
        workQueue = tower.plans.filter { $0.channel != .silent }.map { plan in
            WorkItem(
                id: plan.candidate.id,
                icon: Self.icon(for: plan.candidate.source),
                tint: Self.tint(for: plan.priority),
                title: plan.candidate.title,
                detail: plan.candidate.detail,
                priority: plan.priority.rawValue,
                channel: plan.channel.rawValue,
                episodeKey: plan.candidate.episodeKey
            )
        }
        noActionHeadline = tower.noActionHeadline

        // 长期记忆与个人模型
        memories = (try? await store.fetchMemoryItems()) ?? []
        let personalModelValue = PersonalModelEngine.build(
            transactions: transactions, accounts: accounts, goals: goals, recurring: recurring,
            incomeModel: incomeModel, forecast: forecast, profile: profile,
            memories: memories, ledgerVersion: ledgerVersion, reference: Date(),
            currency: .cny, timeZone: timeZone
        )
        personalModel = personalModelValue
        if lastSavedMaturity != personalModelValue.maturityStage {
            try? await store.savePersonalModelSnapshot(
                modelVersion: personalModelValue.predictive.modelVersion, ledgerVersion: ledgerVersion,
                maturityStage: personalModelValue.maturityStage,
                summaryJSON: "{\"patterns\":\(personalModelValue.patterns.count),\"preferences\":\(personalModelValue.preferences.count)}",
                at: Date()
            )
            lastSavedMaturity = personalModelValue.maturityStage
        }

        // Learning Runtime：挖掘候选 → Learning Firewall → 记忆/拒绝留档（幂等：已有 key 不重复评估）
        let learningInput = PersonalModelModulesBuilder.Input(
            transactions: transactions, categories: categories, accounts: accounts,
            balances: [:], goals: goalProgress, recurring: recurring,
            monthlyIncomeMinor: incomeModel?.medianAmountMinor,
            bufferTargetMinor: bufferMinor, sheet: sheet, profile: profile,
            memories: memories,
            interventionOutcomes: pastInterventions.map { (outcome: $0.outcome ?? "", at: $0.createdAt) },
            forecastBacktest: nil, reference: Date(), timeZone: timeZone
        )
        _ = PersonalModelModulesBuilder.build(learningInput)   // 模块口径（供 get_profile 工具与画像页）
        let learningEvaluations = LearningRuntime.evaluate(
            candidates: LearningRuntime.mineCandidates(profile: profile, incomeModel: incomeModel, reference: Date()),
            existingActiveKeys: Set(memories.filter(\.isActive).map(\.key)),
            // 用户收回过的 key 不再自动学回来（撤销要"粘住"，否则"能收回"是空话）
            revokedKeys: Set(memories.filter(\.isRevoked).map(\.key)),
            reference: Date(), now: Date()
        )
        for evaluation in learningEvaluations {
            if let memory = evaluation.memory {
                try? await store.saveMemoryItem(memory)
            }
            try? await store.logLearningVerdict(
                key: evaluation.key, value: evaluation.candidate.value,
                accepted: evaluation.accepted,
                gates: evaluation.decision.results.map { ($0.gate.rawValue, $0.passed, $0.reason) },
                confidence: evaluation.decision.confidence, at: Date()
            )
        }
        if !learningEvaluations.isEmpty {
            memories = (try? await store.fetchMemoryItems()) ?? []
        }

        // 学习防火墙日志（信任面）+ 账面刷新 + Spotlight 索引 + 学习映射
        learningLog = (try? await store.fetchLearningLog(limit: 12)) ?? []
        if eventsLoaded { sheet = balanceSheet() }
        let categoryNames = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })
        await SpotlightIndex.reindex(
            transactions: transactions, merchantNames: merchantNames, categoryNames: categoryNames
        )
        learnedMappings = (try? await store.fetchLearnedMappings()) ?? []
        didCompleteFirstRefresh = true
    }

    /// 30 天内的可靠预期收入（Safe-to-Spend 与时间轴共用同一口径）。
    @MainActor
    private func expectedIncome30d() -> Int64? {
        guard let income = incomeModel, income.reliability != .irregular else { return nil }
        let days = income.nextExpectedAt.timeIntervalSince(Date()) / 86_400
        guard days >= -7 && days <= 30 else { return nil }
        return income.medianAmountMinor
    }

    private var bufferMinor: Int64? {
        guard let v = UserDefaults.standard.object(forKey: "yuzhang.cashBufferMinor") as? Int else { return nil }
        return Int64(v)
    }

    /// 全公式 Safe-to-Spend（docs/01 §4 唯一公式）：
    /// Available Cash + Reliable Expected Income − Expected Obligations
    /// − Required Goal Contribution − Minimum Cash Buffer − Risk Adjustment
    @MainActor
    private func makeHomeState(version: Int64) -> HomeState {
        // 本月区间走**唯一实现**（此前这里用 now - monthStart，"此刻"那一刻记的账会落在界外，
        // 于是首页与 Ask / 可放心使用口径不一致）
        let period = currentMonthToDateInterval(reference: Date(), calendar: calendar)
        let flow = CashflowEngine.cashflow(transactions: transactions, period: period, currency: .cny)

        // Safe-to-Spend 输入装配走共享构建器（全项目唯一口径；首页/Siri/Agent 三处共用）
        let input = SafeToSpendInputBuilder.build(
            transactions: transactions, accounts: accounts, categories: categories,
            recurring: recurring, incomeModel: incomeModel, goals: goalProgress.map(\.goal),
            bufferMinor: bufferMinor, reference: Date(), currency: .cny, calendar: calendar
        )
        let estimate = SafeToSpendEngine.compute(input)
        let display: HomeState.EstimateDisplay
        switch estimate {
        case .exact(let value): display = .exact(max(0, value))
        case .approximate(let value): display = .approximate(max(0, value))
        case .insufficientData: display = .unavailable
        }

        let primaryHeadline = brief?.items.first(where: { $0.tier == .primary })?.headline
        return HomeState(
            monthSpentMinor: flow.expenseMinor,
            monthIncomeMinor: flow.incomeMinor,
            safeToSpend: display,
            headline: primaryHeadline,
            ledgerVersion: version,
            explanation: SafeToSpendEngine.explain(input)
        )
    }

    /// 票据识别用：向管线要草稿（商户/分类/日期来自文本），金额随后由 OCR 结果覆盖。
    @MainActor
    private func apiDraft(from text: String) async throws -> TransactionDraft {
        guard let api else { throw RecordPipelineError.missingAmount }
        return try await api.draft(from: text)
    }

    private func yuan(_ minorUnits: Int64) -> String {
        String(format: "%.2f", Double(minorUnits) / 100)
    }

    /// 票据识别记账：图片 → 识别（本机 Vision，可选叠加云端 OCR 交叉验证）→ 解析 → 草稿（等用户确认）。
    @MainActor
    func submitReceipt(imageData: Data) async {
        isScanningReceipt = true
        receiptScanNote = nil
        receiptValueSource = nil
        receiptAmountCandidates = []
        receiptRows = []
        receiptMerchantNote = nil
        receiptVerificationNote = nil
        defer { isScanningReceipt = false }

        // 多个来源**各自独立**识别同一张图，再交叉验证。
        // 本机 Vision 始终参与（离线、免费、图片不出设备）；云端（百度 OCR）只在
        // 用户显式开启后加入——它对形近字明显更准，代价是图片要上传。
        let sources = receiptTextSources
        var recognized: [(source: String, result: ReceiptOCR.Result)] = []
        var failures: [String] = []
        for source in sources {
            do {
                let result = try await source.recognize(imageData: imageData)
                if result.text.isEmpty {
                    failures.append("\(source.sourceName)：没读到文字")
                } else {
                    recognized.append((source.sourceName, result))
                }
            } catch {
                failures.append("\(source.sourceName)：\(error.localizedDescription)")
            }
        }
        // 本机识别是底线：连它都没成，就别继续了（云端来源本就不该是唯一依赖）。
        guard let ocr = recognized.first(where: { $0.source == "本机识别" })?.result
                ?? recognized.first?.result else {
            session.fail(failures.first ?? "没读到文字。可以换一张更清晰的照片，或者直接说一句「咖啡 35」。")
            return
        }
        // 交叉验证：两个来源一致才给高置信；不一致就如实说出来，不替用户拍板。
        let verification = ReceiptVerification.reconcile(findings: recognized)
        let extracted = verification.total
        receiptVerificationNote = verification.note
        receiptValueSource = recognized.count > 1
            ? recognized.map(\.source).joined(separator: " + ")
            : "票面关键字"
        if !failures.isEmpty {
            // 有来源失败必须说出来，否则用户会以为"两个来源都验过了"
            receiptVerificationNote = (receiptVerificationNote ?? "") + "；" + failures.joined(separator: "；")
        }
        // QA：把小票识别原文落盘（`yuzhang.debugDumpReceiptText`）。
        // 为什么需要：设备端的 Vision 与 macOS 测试进程的识别结果**并不一致**
        // （实测同一张照片：模拟器读出 37 行含汇总标签，macOS 测试进程只有 32 行且标签全丢），
        // 所以"这张票在设备上到底读成了什么"只能从设备里取，不能靠桌面上猜。
        if let dumpPath = UserDefaults.standard.string(forKey: "yuzhang.debugDumpReceiptText"), !dumpPath.isEmpty {
            var dump = "===== OCR text =====\n\(ocr.text)\n"
            dump += "===== lines (\(ocr.lines.count)) =====\n"
            for (index, line) in ocr.lines.enumerated() {
                let height = index < ocr.lineHeights.count ? ocr.lineHeights[index] : 0
                let amountHeight = index < ocr.lineAmountHeights.count ? ocr.lineAmountHeights[index] : 0
                dump += String(format: "%3d | h=%.4f aH=%.4f | %@\n", index + 1, height, amountHeight, line)
            }
            let note = extracted.map { "金额=\($0.amountMinor) 关键词=\($0.keyword) 置信=\($0.confidence.rawValue) 依据=\($0.line)" } ?? "未抽出金额"
            dump += "===== extraction =====\n\(note)\n"
            try? dump.write(toFile: dumpPath, atomically: true, encoding: .utf8)
        }
        // 文本解析负责商户/分类/日期；金额由上面的抽取结果覆盖（数字以票据为准）。
        // 注意：解析失败不该否掉已经抽到的金额——所以这里是 else 分支，而不是 guard。
        var draft: TransactionDraft
        if let parsed = try? await apiDraft(from: ocr.text) {
            draft = parsed
        } else {
            // 文本解析没成功（小票文字被 OCR 读花是常态）——仍然把抽到的金额交给用户确认，
            // 而不是整张票丢掉。商户名可由用户在确认卡上改。
            draft = TransactionDraft(extraction: TransactionExtraction(), type: .expense)
        }
        // 商户名只认**票头**，不认整段文本解析的结果。
        // 真实踩过两次：整段解析把一道菜「红烧薄魚」当成商户名、把碎片「紅」当商户并猜出「服饰」分类。
        // 餐厅小票的中部全是"菜品名 + 单价"，那些永远不是店名。
        let kind = ReceiptOCR.receiptKind(in: ocr.lines)
        let headerMerchant = ReceiptOCR.merchantCandidate(in: ocr.lines, heights: ocr.lineHeights)
        // 读不出店名就回退成票面类型名（餐厅/商店/商户）——**绝不用菜名充数**
        let receiptMerchant = headerMerchant ?? kind.fallbackMerchantName
        var extraction = draft.extraction
        extraction.merchant = receiptMerchant
        // 餐饮小票的分类直接定为餐饮，不再让关键词分类器在菜单文字上乱猜
        var resolvedCategoryID = draft.resolvedCategoryID
        if kind == .dining, let dining = categories.first(where: { $0.name == "餐饮" }) {
            resolvedCategoryID = dining.id
            extraction.category = dining.name
        }
        draft = TransactionDraft(
            extraction: extraction,
            resolvedAmount: draft.resolvedAmount,
            resolvedDate: draft.resolvedDate,
            resolvedAccountID: draft.resolvedAccountID,
            resolvedDestinationAccountID: draft.resolvedDestinationAccountID,
            resolvedCategoryID: resolvedCategoryID,
            resolvedMerchantID: nil,
            type: draft.type
        )
        // 让用户知道店名没读出来（诚实标注，而不是默默给个假名字）
        if headerMerchant == nil {
            receiptMerchantNote = "店名没读清，已按票面类型记为「\(receiptMerchant)」，可直接改。"
        }
        // LLM 判读层（可选）：确定性抽取弱时才升上去。LLM 只允许**从票面文本里挑数**，
        // 挑出的数必须能在 OCR 原文里逐字找到，否则整条拒绝（ReceiptNumberFirewall）。
        // 只有用户开启了云端 AI 才会走这一步；不可用/失败一律退回确定性结果（INV-18）。
        let interpreter = ReceiptInterpreter(gateway: cloudAIEnabled ? buildCloudGateway() : nil)
        let interpretation = await interpreter.interpret(
            lines: ocr.lines,
            deterministicTotalMinor: extracted?.amountMinor,
            deterministicEvidenceLine: extracted?.line,
            deterministicIsHighConfidence: extracted?.confidence == .high,
            deterministicKeyword: extracted?.keyword
        )
        if interpretation.source == .llm {
            // LLM 判读是另一条独立证据链（它只能从票面数字里挑，且要过数字防火墙），
            // 覆盖说明文字，但保留上面那句交叉验证的结论在 receiptVerificationNote 里。
            receiptScanNote = interpretation.note
            receiptValueSource = "AI 判读"
        } else {
            receiptScanNote = extracted.map { "识别依据：\($0.keyword)" } ?? receiptScanNote
        }
        if let totalMinor = interpretation.totalMinor {
            draft.resolvedAmount = Money(unchecked: totalMinor, currency: draft.resolvedAmount?.currency ?? .cny)
        }
        // extraction 是 let（AI 原始抽取结果不该被就地改写）→ 重建草稿
        if let merchant = interpretation.merchant, !merchant.isEmpty, draft.extraction.merchant == nil {
            var extraction = draft.extraction
            extraction.merchant = merchant
            draft = TransactionDraft(
                extraction: extraction,
                resolvedAmount: draft.resolvedAmount,
                resolvedDate: draft.resolvedDate,
                resolvedAccountID: draft.resolvedAccountID,
                resolvedDestinationAccountID: draft.resolvedDestinationAccountID,
                resolvedCategoryID: draft.resolvedCategoryID,
                resolvedMerchantID: draft.resolvedMerchantID,
                type: draft.type
            )
        }
        // 行项（票面每一笔）：让用户能核对我们读到了什么，而不是只给一个总数
        receiptAmountCandidates = ReceiptOCR.amountCandidates(in: ocr.lines)
        receiptRows = zip(ocr.lines, 0..<ocr.lines.count).map { line, index in
            ReceiptRowView(
                text: line,
                height: index < ocr.lineHeights.count ? ocr.lineHeights[index] : 0,
                amountHeight: index < ocr.lineAmountHeights.count ? ocr.lineAmountHeights[index] : 0
            )
        }
        session.showDraft(draft)
        receiptRawText = ocr.text
        // 小票图片落盘：只存文件不存库（库要保持小而快）。
        // 存下来是为了"事后能追溯"——用户核对金额时要能重新看到那张原图。
        let imageName = Self.saveReceiptImage(imageData)
        if !pendingDrafts.contains(where: { $0.draft == draft }) {   // 防重复：同一张票只入队一次
            pendingDrafts.append(PendingDraft(
                draft: draft, raw: ocr.text, source: .receipt, receiptPath: imageName
            ))
        }
        // 极端情况：连金额都没有 → 明确告诉用户怎么办
        if draft.resolvedAmount == nil {
            session.fail("这张小票没解析出金额。可以说一句「小票 128」补上，或换更清楚的照片。")
        }
    }

    /// 自然语言建目标（复用解析器 + ActionKernel 授权链）。
    @MainActor
    func createGoal(from text: String) async -> String {
        let parsed = ChineseRuleParser.parse(text)
        guard let amount = parsed.extraction.amount else { return "没识别到金额，试试「存 3 万旅行基金」" }
        let name = parsed.extraction.merchant ?? "新目标"
        guard let store else { return "存储未就绪" }
        let kernel = ActionKernel(goals: store, reminders: reminders, clock: clock)
        let action = CreateGoalAction(
            idempotencyKey: IdempotencyKey("goal-\(UUID().uuidString)"),
            name: name, targetMinor: amount.minorUnits, currency: amount.currency ?? .cny, deadline: nil
        )
        let outcome = await kernel.perform(action, proof: .approved(actionID: action.actionID))
        await refresh()
        switch outcome.status {
        case .completed: return "已创建目标「\(name)」"
        default: return "创建失败：\(outcome.reason)"
        }
    }

    /// 主动通知（Sprint 91 冻结门槛：仅 Primary 级洞察、每天最多 1 条、需用户已授权通知）。
    @MainActor
    private func maybeNotifyPrimaryInsight() async {
        guard weeklyPushEnabled, accounts.isEmpty == false else { return }
        let key = "yuzhang.lastNotify.day"
        let today = Int(Date().timeIntervalSince1970 / 86_400)
        guard UserDefaults.standard.integer(forKey: key) != today else { return }

        let recurring = RecurringEngine.detect(transactions: transactions, categories: categories, currency: .cny, reference: Date())
        let goals = (try? await store?.fetchGoals()) ?? []
        let brief = BriefEngine.brief(
            transactions: transactions, goals: goals, recurring: recurring,
            // 每日简报的"本月"同样走唯一实现（手写会漏掉此刻，与首页/Ask 不一致）
            current: currentMonthToDateInterval(reference: Date(), calendar: calendar),
            baseline: DateInterval(start: calendar.date(byAdding: .month, value: -1, to: calendar.date(from: calendar.dateComponents([.year, .month], from: Date())) ?? Date()) ?? Date(), duration: 30 * 86_400),
            currency: .cny, timeZone: timeZone, reference: Date()
        )
        guard let primary = brief.items.first(where: { $0.tier == .primary }) else { return }
        let port = UserNotificationReminderPort()
        do {
            // 推在下一次 9:00，而不是"用户打开 App 后 60 秒"——
            // 后者会在用户正看着屏幕时打扰他（首页同一张卡上已经有这条内容），
            // 深夜打开也会立刻弹。固定时点 + 固定标识符（同一天只留一条，重开覆盖）。
            let fireDate = DailyBriefSchedule.nextFireDate(from: Date(), calendar: calendar)
            try await port.scheduleDailyBrief(
                title: primary.headline, at: fireDate, identifier: "yuzhang.daily-brief"
            )
            UserDefaults.standard.set(today, forKey: key)
            notificationPermissionDenied = false
        } catch {
            // 权限被拒要说出来（此前 try? 静默吞掉，用户以为开着就会响）
            notificationPermissionDenied = await port.notificationAuthorizationDenied()
        }
    }

    /// 周期现金流（收入/支出/结余分开统计，PRD §9.4）。
    @MainActor
    func cashflow(for period: ReportPeriod) -> CashflowSummary {
        CashflowEngine.cashflow(transactions: transactions, period: period.interval, currency: .cny)
    }

    /// 周期分类分布（下钻用，金额降序）。
    @MainActor
    func distribution(for period: ReportPeriod) -> [(name: String, yuan: Double)] {
        SpendingEngine.byCategory(
            transactions: transactions, categories: categories,
            period: period.interval, currency: .cny
        ).prefix(8).map { ($0.categoryName, Double($0.totalMinor) / 100) }
    }

    /// 随周期变化的支出趋势（短期按日、长期按月）——图表必须跟随周期，
    /// 否则会出现"选了今年却只看到 7 天"的逻辑矛盾。
    @MainActor
    func spendingTrend(for period: ReportPeriod) -> [(date: Date, yuan: Double)] {
        LedgerAnalytics.spendingTrend(
            transactions: transactions, period: period.interval,
            granularity: period == .year ? .month : .day,
            currency: .cny, reference: Date(), calendar: calendar
        ).map { ($0.date, Double($0.amountMinor) / 100) }
    }

    /// 近 7 天每日支出（趋势图）。
    @MainActor
    func last7DayExpenses() -> [(day: Date, yuan: Double)] {
        let cal = calendar
        let today = cal.startOfDay(for: Date())
        return (0..<7).reversed().map { offset in
            let dayStart = cal.date(byAdding: .day, value: -offset, to: today)!
            let interval = DateInterval(start: dayStart, duration: 86_400)
            let total = transactions.reduce(Int64(0)) { sum, t in
                // 与账本/分析算同一个"每日支出"，判定必须同源（原先只判了 financialStatus）
                guard t.type == .expense, t.countsTowardTotals,
                      interval.contains(t.occurredAt) else { return sum }
                return sum + t.amount.minorUnits
            }
            return (dayStart, Double(total) / 100)
        }
    }

    private(set) var cachedEvents: [EconomicEvent] = []
    /// 事件表是否已加载（空表也要记，避免反复重查）。
    private var eventsLoaded = false

    // MARK: - 智能快照（引擎 → 产品的可见层）

    /// 首页 AI 发现（BriefEngine）
    private(set) var brief: Brief?
    /// 基线是否充足（上月无可比数据 → 显示"积累中"而非"一切正常"）
    private(set) var hasComparableBaseline = false
    /// 待关注队列（Control Tower 仲裁后的干预计划：带优先级与通道）
    struct WorkItem: Identifiable, Hashable {
        let id: String
        let icon: String
        let tint: String   // 语义色名，视图层映射
        let title: String
        let detail: String
        let priority: String
        let channel: String
        let episodeKey: String
    }
    private(set) var workQueue: [WorkItem] = []
    /// 本轮 Control Tower 结果（候选/判决/注意力消耗/Negative Assurance）
    private(set) var controlTower: ControlTowerResult?
    /// 无值得打扰之事时的明确结论
    private(set) var noActionHeadline: String?
    /// Episode → 干预记录 ID（结果回流用）
    private var interventionIDs: [String: String] = [:]

    /// 今日已消耗的注意力（排除 Silent：静默不算打扰）。
    static func consumedToday(_ history: [(episodeKey: String, at: Date)]) -> Int {
        let cal = Calendar.current
        return history.filter { cal.isDate($0.at, inSameDayAs: Date()) }.count
    }

    static func icon(for source: String) -> String {
        switch source {
        case "planning": return "flag.badge.ellipsis"
        case "lifeEvent": return "exclamationmark.triangle.fill"
        case "recurring": return "repeat.circle.fill"
        case "cashFlowTimeline": return "chart.line.downtrend.xyaxis"
        default: return "sparkle"
        }
    }

    static func tint(for priority: PriorityLevel) -> String {
        switch priority {
        case .p0: return "red"
        case .p1: return "orange"
        case .p2: return "indigo"
        case .p3: return "teal"
        case .p4: return "gray"
        }
    }

    static func shortLabel(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f.string(from: date)
    }

    /// 改目标（名称/金额/截止日）。此前目标**只能创建**——写错金额就永远卡住，
    /// 而错误的目标会持续参与决策硬门槛与"每月需存"。
    @MainActor
    func updateGoal(_ goal: GoalDefinition, name: String, targetYuan: Int64, deadline: Date?) async {
        guard let store else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            notice("目标名不能为空", isError: true)
            return
        }
        guard targetYuan > 0 else {
            notice("目标金额要大于 0", isError: true)
            return
        }
        do {
            _ = try await store.updateGoal(
                id: goal.id, name: trimmed, targetMinor: targetYuan * 100, deadline: deadline
            )
        } catch {
            notice("保存目标失败：\(error.localizedDescription)", isError: true)
            return
        }
        notice("已更新「\(trimmed)」")
        await refresh()
    }

    /// 删除目标。
    @MainActor
    func deleteGoal(_ goal: GoalDefinition) async {
        guard let store else { return }
        do { try await store.deleteGoal(id: goal.id) }
        catch {
            notice("删除目标失败：\(error.localizedDescription)", isError: true)
            return
        }
        notice("已删除目标「\(goal.name)」")
        await refresh()
    }

    /// 用户对一条干预的回应（记录结果回流：Intervention Precision 的度量基础）。
    @MainActor
    func respond(to item: WorkItem, outcome: InterventionOutcome) async {
        guard let store, let id = interventionIDs[item.episodeKey] else { return }
        // 这是用户亲自表达的反馈（"知道了/不用了"）——失败必须说话，
        // 否则"我点过了它又来问"（回流数据缺失会让精确度指标失真）
        do {
            try await store.recordInterventionOutcome(id: id, outcome: outcome.rawValue, at: Date())
        } catch {
            notice("这条反馈没记上：\(error.localizedDescription)", isError: true)
            return
        }
        if outcome == .dismissed || outcome == .acted {
            workQueue.removeAll { $0.id == item.id }
        }
    }
    /// 目标及其计划（里程碑/预计完成）
    private(set) var goalPlans: [GoalID: FinancialPlan] = [:]
    /// 已学习的商户→分类映射（「语账如何理解我」）
    private(set) var learnedMappings: [(merchant: String, category: String)] = []
    /// 30 天支出预测（ForecastEngine）
    private(set) var forecast: ExpenseForecast?
    /// 30 天现金流轨迹（CashFlowTimelineEngine：最低点 / 缓冲击穿日）
    private(set) var cashTimeline: CashFlowTimeline?
    /// 个人财务画像（PersonalProfileEngine：收入结构 / 固定支出 / 储蓄率 / 行为特征）
    private(set) var profile: PersonalProfile?
    /// 个人财务模型（六层：事实/行为模式/偏好/决策模型/预测模型）
    private(set) var personalModel: PersonalModel?
    /// 商户名查表（账本页「消费去向」排行用）
    private(set) var merchantNames: [MerchantID: String] = [:]
    /// 分类预算（记录 + 执行状态）
    private(set) var categoryBudgets: [CategoryBudget] = []
    private(set) var budgetStatuses: [CategoryBudgetStatus] = []

    /// 设置/清除某分类的月预算（账本页交互入口）。
    @MainActor
    func setCategoryBudget(_ categoryID: CategoryID, monthlyYuan: Int64?) async {
        guard let store else { return }
        // 用户发起的写入**不许 try? 吞失败**：失败要说话（曾因静默吞掉，出现"我明明设了预算"的投诉）
        do {
            try await store.setCategoryBudget(categoryID: categoryID, monthlyMinor: monthlyYuan.map { $0 * 100 })
        } catch {
            notice("保存预算失败：\(error.localizedDescription)", isError: true)
            return
        }
        notice(monthlyYuan.map { "已把预算设为 ¥\($0)/月" } ?? "已取消该分类的预算")
        await refresh()
    }

    /// 长期记忆条目（含历史版本；UI 只看 isActive）
    private(set) var memories: [MemoryItem] = []
    /// 学习防火墙日志（最近判决与拒绝理由）
    private(set) var learningLog: [(key: String, value: String, accepted: Bool, reasons: [String])] = []
    /// 上次留档的成熟阶段（仅变化时写快照）
    private var lastSavedMaturity: String?
    /// 目标与进度（GoalEngine）
    private(set) var goalProgress: [(goal: GoalDefinition, progress: GoalProgress)] = []
    /// 周期义务（RecurringEngine）
    private(set) var recurring: [RecurringSeries] = []
    /// 收入建模（IncomeModelEngine）
    private(set) var incomeModel: IncomeModel?
    /// 本周回顾（WeeklyReviewEngine，按需拉取）
    func weeklyReview() -> WeeklyReview {
        WeeklyReviewEngine.weekly(
            transactions: transactions, goals: goalProgress.map(\.goal),
            recurring: recurring, reference: Date(), currency: .cny, timeZone: timeZone
        )
    }

    /// 现金缓冲（用户宪法；Me 页可配置，默认 nil → 估算档）
    var cashBufferYuan: Int64 {
        get { Int64(UserDefaults.standard.integer(forKey: "yuzhang.cashBufferMinor")) }
        set { UserDefaults.standard.set(Int(newValue), forKey: "yuzhang.cashBufferMinor") }
    }

    /// 从 JSON 备份恢复（换手机 / 重装）。返回可读的结果说明，不谎报"全部恢复"。
    @MainActor
    func restoreBackupFile(_ data: Data) async -> String {
        guard let store else { return "存储未就绪" }
        do {
            let backup = try LedgerExporter.decodeBackup(data)
            let report = try await store.restoreBackup(
                accounts: backup.accounts, transactions: backup.transactions, events: backup.events,
                categoryNames: backup.categoryNames ?? [:],
                merchantNames: backup.merchantNames ?? [:]
            )
            await refresh()
            var message = "恢复完成：新增 \(report.insertedTotal) 条，已存在跳过 \(report.skippedTotal) 条"
            if report.transactionsInserted + report.transactionsExisting != backup.transactions.count {
                message += "；备份中共 \(backup.transactions.count) 笔交易"
            }
            if !report.inconsistencies.isEmpty {
                message += "。有 \(report.inconsistencies.count) 处不一致已跳过：\(report.inconsistencies.first ?? "")"
            }
            return message
        } catch {
            return "恢复失败：\(error)"
        }
    }

    /// 编辑一笔交易（金额/类型/分类/账户/日期/备注）。
    /// 语义：原子地「冲销原记录 + 按新值重记一笔」——用户看到一次编辑，
    /// 账本历史保持可追溯（不是原地改写）。
    @MainActor
    func amendTransaction(_ transactionID: TransactionID, to amendment: TransactionAmendment) async {
        guard let store else { return }
        do {
            _ = try await store.amend(transactionID: transactionID, to: amendment, reason: "编辑更正")
            detailTransaction = nil
            cachedEvents = []
            eventsLoaded = false
            await refresh()
            await ensureFinancialStateLoaded()
        } catch {
            session.fail("保存失败：\(error)")
        }
    }

    /// 更正一笔记录（删除/冲销）。更正会推进 LedgerVersion → 触发全量刷新
    /// （统计、曲线、预算、控制塔全部随之更新）。
    @MainActor
    func correct(transactionID: TransactionID, mode: CorrectionMode, reason: String) async {
        guard let store else { return }
        do {
            _ = try await store.correct(
                transactionID: transactionID, mode: mode,
                reason: reason.trimmingCharacters(in: .whitespaces).isEmpty ? nil : reason
            )
            detailTransaction = nil
            cachedEvents = []          // 事件表变化（作废标记），强制重新加载
            eventsLoaded = false
            await refresh()
            await ensureFinancialStateLoaded()
        } catch {
            session.fail("更正失败：\(error)")
        }
    }

    /// 退到后台时落盘：合并并截断 WAL。既缩短下次冷启动（免去重放整个 WAL），
    /// 也把强杀/崩溃后的恢复成本控制在小范围内。
    @MainActor
    func persistOnBackground() async {
        guard let store else { return }
        // 退后台是写快照的最佳时机（用户刚记完账就切走的情况最常见）
        writeWidgetSnapshot()
        await store.checkpoint()
    }

    /// 把当前"可放心使用"等摘要写给小组件。
    /// 只写展示文本，不写账本本体——这是隐私承诺下的最小暴露面。
    @MainActor
    func writeWidgetSnapshot() {
        guard let state = homeState else { return }
        let safeText: String
        switch state.safeToSpend {
        case .exact(let minor), .approximate(let minor):
            safeText = YZMoney.format(minor: minor, approximate: true)
        case .unavailable:
            safeText = "—"
        }
        // 预算预警：超支优先于偏快（小组件上最有行动价值的一句话）
        let alert: String? = {
            if let over = budgetStatuses.first(where: { $0.pace == .over }) {
                return "「\(over.categoryName)」已超预算"
            }
            if let watch = budgetStatuses.first(where: { $0.pace == .watch }) {
                return "「\(watch.categoryName)」花得偏快"
            }
            return nil
        }()
        // 月内进度按日历算（此前写成恒 0 的占位，等于没写）
        let day = appCalendar.component(.day, from: clock.now())
        let daysInMonth = appCalendar.range(of: .day, in: .month, for: clock.now())?.count ?? 30
        let progress = Int((Double(day) / Double(daysInMonth) * 100).rounded())
        let snapshot = WidgetSnapshot(
            safeToSpendText: safeText,
            monthSpentText: YZMoney.format(minor: state.monthSpentMinor),
            monthProgressPercent: progress,
            healthText: sheet == nil ? "数据不足" : "净值 " + YZMoney.format(minor: sheet!.netWorthMinor),
            updatedAt: clock.now(),
            budgetAlert: alert
        )
        WidgetSnapshotStore.write(snapshot)
    }

    /// 存储占用（诊断/隐私页可展示）。
    @MainActor
    func storageFootprint() async -> (main: Int64, wal: Int64)? {
        guard let store else { return nil }
        let footprint = await store.storageFootprint()
        return (footprint.main, footprint.wal)
    }

    /// 账本 Tab 专用的重活：事件表延迟加载（不阻塞首页首帧）。
    @MainActor
    func loadEventsIfNeeded() async {
        guard let store, !eventsLoaded else { return }
        cachedEvents = (try? await store.fetchEvents()) ?? []
        eventsLoaded = true
    }

    /// 资产负债表就绪后计算（首页/我的页共用；事件表是重活，只在需要时加载）。
    private(set) var sheet: BalanceSheet?
    /// 近 12 周净值历史（随事件表一起，只在需要时计算）。
    private(set) var netWorthHistory: [NetWorthPoint] = []

    @MainActor
    func ensureFinancialStateLoaded() async {
        await loadEventsIfNeeded()
        // 财务状态卡依赖画像（流动性天数/健康度）；首帧可能早于快照完成 → 就地补齐，
        // 否则会短暂显示"数据不足"（真实设备上也观察到过）。
        if profile == nil {
            await refresh()
        }
        sheet = balanceSheet()
        netWorthHistory = NetWorthHistoryEngine.history(
            accounts: accounts, events: cachedEvents, weeks: 12,
            reference: Date(), currency: .cny
        )
    }

    /// 订阅与周期义务（订阅发现：月度成本 + 下次扣费）。
    @MainActor
    var subscriptionSummary: [(name: String, monthlyMinor: Int64, nextCharge: Date)] {
        recurring.filter { $0.kind == .subscription }.map { series in
            let monthly = Double(series.medianAmountMinor) * 30.0 / Double(max(1, series.intervalDays))
            return (name: merchantNames[series.merchantID] ?? "订阅",
                    monthlyMinor: Int64(monthly.rounded()),
                    nextCharge: series.nextExpectedAt)
        }
        .sorted { $0.nextCharge < $1.nextCharge }
    }

    /// 收回一条**长期记忆**（偏好/行为模式）。撤销标注 revoked 而不是物理删除——
    /// 审计要能回答"曾学到过什么、何时被收回"；同时它会进 revokedKeys，避免被重新学回来。
    @MainActor
    func revokeMemory(_ item: MemoryItem) async {
        guard let store else { return }
        do { try await store.revokeMemoryItem(key: item.key) }
        catch { notice("收回失败：\(error.localizedDescription)", isError: true); return }
        notice("已收回「\(item.value)」，以后不会再自动学它")
        await refresh()
    }

    /// 撤销一条学习（Trust：用户可收回 AI 学到的东西）。
    @MainActor
    func forgetMapping(_ merchant: String) async {
        guard let store else { return }
        try? await store.clearMerchantMapping(named: merchant)
        await refresh()
    }

    /// 单账户当前余额（重放派生；无事件数据时退回期初）。
    @MainActor
    func balanceYuan(for account: Account) -> Double {
        guard let state = try? FinancialStateEngine.replay(accounts: accounts, events: cachedEvents, ledgerVersion: ledgerVersion),
              let balance = state.balance(of: account.id) else {
            return Double(account.initialBalanceMinor) / 100
        }
        return Double(balance.minorUnits) / 100
    }

    /// 账户余额分布（Ledger 重放派生，刷新时缓存）。
    @MainActor
    func accountBalances() -> [(name: String, yuan: Double)] {
        guard let state = try? FinancialStateEngine.replay(accounts: accounts, events: cachedEvents, ledgerVersion: ledgerVersion) else {
            return []
        }
        return accounts.compactMap { account in
            guard let balance = state.balance(of: account.id) else { return nil }
            return (account.name, Double(balance.minorUnits) / 100)
        }
    }

    /// 资产负债表（净值 / 流动性 / 负债 / 健康度）。Ledger 重放派生，纯只读。
    @MainActor
    func balanceSheet() -> BalanceSheet? {
        guard let state = try? FinancialStateEngine.replay(
            accounts: accounts, events: cachedEvents, ledgerVersion: ledgerVersion
        ) else { return nil }
        var balances: [AccountID: SignedAmount] = [:]
        for account in accounts {
            if let balance = state.balance(of: account.id) { balances[account.id] = balance }
        }
        return BalanceSheetEngine.sheet(
            accounts: accounts, balances: balances,
            monthlyAverageExpenseMinor: profile?.monthlyAverageExpenseMinor,
            bufferMinor: bufferMinor
        )
    }

    // MARK: - 账本分析（统计层 → 账本页；也是 AI 洞见的输入）

    /// 近 N 个月收支趋势。
    @MainActor
    func monthlySeries(months: Int = 6) -> [MonthlyPoint] {
        LedgerAnalytics.monthlySeries(
            transactions: transactions, months: months, reference: Date(),
            currency: .cny, calendar: calendar
        )
    }

    /// 分类环比（当期 vs 上一期同长度区间）。
    @MainActor
    func categoryTrends(for period: ReportPeriod) -> [CategoryTrend] {
        let interval = period.interval
        let previous = DateInterval(
            start: interval.start.addingTimeInterval(-interval.duration),
            end: interval.start
        )
        return LedgerAnalytics.categoryTrends(
            transactions: transactions, categories: categories,
            current: interval, previous: previous, currency: .cny
        )
    }

    /// 消费去向排行。
    @MainActor
    func topMerchants(for period: ReportPeriod) -> [MerchantRank] {
        LedgerAnalytics.topMerchants(
            transactions: transactions, merchantNames: merchantNames,
            period: period.interval, currency: .cny
        )
    }

    /// 消费节奏（工作日 vs 周末日均）。
    @MainActor
    func weekdayProfile(for period: ReportPeriod) -> WeekdayProfile {
        LedgerAnalytics.weekdayProfile(
            transactions: transactions, period: period.interval,
            currency: .cny, timeZone: timeZone
        )
    }

    /// 异常支出日（冷启动不出强异常）。
    @MainActor
    func anomalousDays(for period: ReportPeriod) -> [DayAnomaly] {
        LedgerAnalytics.anomalousDays(
            transactions: transactions, period: period.interval,
            currency: .cny, timeZone: timeZone
        )
    }

    /// 累计结余曲线。
    @MainActor
    func savingsCurve(for period: ReportPeriod) -> [SavingsCurvePoint] {
        LedgerAnalytics.savingsCurve(
            transactions: transactions, period: period.interval,
            currency: .cny, timeZone: timeZone
        )
    }

    /// 本月储蓄（独立状态量，与 Spending 并列）。
    @MainActor
    func savings() -> SavingsSummary {
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: Date())) ?? Date()
        return SavingsEngine.summary(
            transactions: transactions,
            period: currentMonthToDateInterval(reference: Date(), calendar: calendar),
            currency: .cny
        )
    }

    /// Ledger Tab：本月分类分布（金额降序前 8）。
    var categoryDistribution: [(name: String, yuan: Double)] {
        guard let api else { return [] }
        let slices = SpendingEngine.byCategory(
            transactions: transactions, categories: categories,
            period: currentMonthToDateInterval(reference: Date(), calendar: calendar),
            currency: .cny
        )
        return slices.prefix(8).map { ($0.categoryName, Double($0.totalMinor) / 100) }
    }

    private var monthStart: Date {
        calendar.date(from: calendar.dateComponents([.year, .month], from: Date())) ?? Date()
    }

    @MainActor
    func addAccount(name: String) async {
        guard let store else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let account = try await store.createAccount(name: trimmed, type: .bank, currency: .cny)
            notice("已添加账户「\(account.name)」")
        } catch {
            // 用户手输的写入：失败要说清（此前 try? 静默，出现"点了添加没反应"）
            notice("添加账户失败：\(error.localizedDescription)", isError: true)
            return
        }
        await refresh()
    }

    /// CSV 导出。性能：原实现逐笔查商户（O(n) 次往返），改用已缓存的 merchantNames 一次完成。
    ///
    /// 修掉的缺陷：这个函数原先**从未被调用**——按钮只把 sheet 打开，
    /// 而 sheet 里读的是始终为 nil 的 `csvExport`，于是「导出 CSV」点了什么都不发生。
    @MainActor
    func exportCSV() {
        let csv = LedgerExporter.csv(
            transactions: transactions,
            merchantNames: merchantNames,
            categoryNames: categoryNamesForExport
        )
        guard !csv.isEmpty else {
            notice("还没有账目可以导出", isError: true)
            return
        }
        do {
            exportFileURL = try ExportNaming.write(Data(csv.utf8), kind: .transactionsCSV, date: clock.now())
        } catch {
            notice("导出失败：\(error.localizedDescription)", isError: true)
        }
    }

    /// 分类 id→名（导出用；复用刷新时建好的表，避免每次重算）
    @MainActor
    var categoryNamesForExport: [CategoryID: String] { categoryNameByID }

    /// 账单文件导入（升级 2：支付宝/微信账单自动探测解析）。
    @MainActor
    func importBillFile(_ data: Data) async -> String {
        guard let store else { return "存储未就绪" }
        guard let text = BillTextDecoder.decode(data) else { return "文件编码无法识别（需 UTF-8 或 GBK）" }
        let (rows, errors, platform) = BillImporter.parse(text: text)
        guard platform != nil, !rows.isEmpty else {
            let sample = errors.prefix(2).map { "第 \($0.line) 行 \($0.reason)" }.joined(separator: "；")
            return errors.isEmpty ? "未识别的账单格式"
                : "没解析出可导入的记录：\(sample)（共 \(errors.count) 行被跳过）"
        }
        do {
            let result = try await CSVImporter.confirm(rows: rows, ledger: store, merchants: store, categories: store)
            await refresh()
            // 如实说明：跳过多少、失败多少、以及**新建了几个分类**
            // （账单文件里的分类名会被建进你的分类表，这件事用户有权知道）
            var parts = ["已从\(platform ?? "")导入 \(result.imported) 笔"]
            if result.duplicatesSkipped > 0 { parts.append("跳过重复 \(result.duplicatesSkipped) 笔") }
            if result.categoriesCreated > 0 { parts.append("新建了 \(result.categoriesCreated) 个分类（来自文件里的分类列，可在「管理分类」里整理）") }
            if !result.failed.isEmpty { parts.append("失败 \(result.failed.count) 笔") }
            // 账单解析阶段跳过的行也要报（不计收支/交易关闭/字段异常）——
            // 静默丢行等于"少了几笔钱，用户还不知道"
            if !errors.isEmpty {
                let sample = errors.prefix(2).map { $0.reason }.joined(separator: "；")
                parts.append("跳过 \(errors.count) 行（\(sample)）")
            }
            return parts.joined(separator: "，")
        } catch {
            return "导入失败：\(error)"
        }
    }

    /// JSON 备份导出。
    ///
    /// 修掉的缺陷：原先它把文件写进临时目录就结束了——**界面上没有任何反馈**，
    /// 用户点完不知道发生了没有、文件在哪；而且文件名固定，导出两次互相覆盖。
    /// 现在：写日期化文件名 → 直接弹出分享面板（可存到「文件」/AirDrop）→ 失败要说清。
    @MainActor
    func exportBackup() {
        guard let store else { return }
        Task { @MainActor in
            do {
                // 三次抓取要尽量落在**同一版账本**上：抓完比对版本，变了就重抓一次。
                // 否则备份里会出现"事件指向不在备份里的交易"这种撕裂（恢复后余额与事实不符）。
                var attempt = 0
                var accounts: [Account] = []
                var transactionRows: [YuzhangDomain.Transaction] = []
                var events: [EconomicEvent] = []
                var version: Int64 = 0
                while true {
                    attempt += 1
                    let before = try await store.currentLedgerVersion()
                    accounts = try await store.fetchAccounts()
                    transactionRows = try await store.fetchTransactions()
                    events = try await store.fetchEvents()
                    let after = try await store.currentLedgerVersion()
                    version = after
                    if before == after || attempt >= 3 { break }
                }
                // 自洽性校验：宁可不产出文件，也不给用户一个"看起来完整、恢复后不对"的备份
                let problems = LedgerExporter.validateBackup(
                    accounts: accounts, transactions: transactionRows, events: events
                )
                guard problems.isEmpty else {
                    notice("备份未生成：账本在导出过程中发生了变化（\(problems.first ?? "")）。请稍后重试。", isError: true)
                    return
                }
                let data = try LedgerExporter.jsonBackup(
                    accounts: accounts, transactions: transactionRows, events: events, exportedAt: clock.now(),
                    // 带上"分类 ID→名字"：换机后据此重建分类并重连引用，
                    // 否则恢复出来的账目分类会全部悬空（用户看到"分类全乱了"）
                    categoryNames: categoryNameByID,
                    merchantNames: merchantNames,
                    ledgerVersion: version
                )
                exportFileURL = try ExportNaming.write(data, kind: .fullBackup, date: clock.now())
            } catch {
                notice("备份导出失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    @MainActor
    func submitRecord(_ text: String) async {
        guard let api else { return }
        session.beginDrafting(input: text)
        do {
            let draft = try await api.draft(from: text)
            session.showDraft(draft)
            pendingDrafts.append(PendingDraft(draft: draft, raw: text))
        } catch {
            // 记账失败是高频路径，必须翻译成"能据此行动"的一句话
            // （此前这里直接把枚举名甩给用户：accountNotFound、missingAmount…）
            session.fail(RecordErrorCopy.message(for: error, input: text))
        }
    }

    var pendingDraftCount: Int { pendingDrafts.count }

    /// 待确认队列里某一笔（编辑器用）。
    func pendingDraft(_ id: UUID) -> PendingDraft? {
        pendingDrafts.first { $0.id == id }
    }

    /// 修改队列里某一笔（金额/分类/账户/日期/备注）——不确认就不进账本。
    @MainActor
    func updatePendingDraft(_ id: UUID, amountMinor: Int64?, categoryID: CategoryID?, accountID: AccountID?) {
        guard let index = pendingDrafts.firstIndex(where: { $0.id == id }) else { return }
        var draft = pendingDrafts[index].draft
        if let amountMinor, amountMinor > 0 {
            draft.resolvedAmount = Money(unchecked: amountMinor, currency: draft.resolvedAmount?.currency ?? .cny)
        }
        // 注意：extraction 是 let（AI 原始抽取结果，不该被改写）。
        // 展示名由 resolvedCategoryID 反查，见 draftCategoryName。
        if let categoryID { draft.resolvedCategoryID = categoryID }
        if let accountID { draft.resolvedAccountID = accountID }
        pendingDrafts[index].draft = draft
    }

    /// 丢弃队列里某一笔。
    @MainActor
    func discardDraft(_ id: UUID) {
        pendingDrafts.removeAll { $0.id == id }
        if pendingDrafts.isEmpty {
            session.reset()
            receiptRawText = nil
        }
    }

    /// 确认队列里某一笔（其余保留）。
    @MainActor
    func confirmPendingDraft(_ id: UUID) async {
        guard let api, let entry = pendingDrafts.first(where: { $0.id == id }) else { return }
        do {
            _ = try await api.confirm(entry.draft, rawInput: entry.raw, source: entry.source, receiptPath: entry.receiptPath)
            pendingDrafts.removeAll { $0.id == id }
            // 用户说过"每个月15号都还"→ 确认这一笔的同时把重复计划建起来，
            // 下个月就不用再打一遍。**只有用户显式表达过**才自动建（猜测的要手动开）。
            await establishRecurringPlanIfNeeded(for: entry)
            if pendingDrafts.isEmpty {
                session.markRecorded()
                receiptRawText = nil
            }
            await refresh()
        } catch {
            session.fail(RecordErrorCopy.message(for: error, input: entry.raw))
        }
    }

    /// 批量确认（PRD §9.2：连续多笔语音输入堆叠，可批量确认）。
    /// 批量确认。稳定性：逐笔收集失败原因，绝不「吞掉失败还报成功」——
    /// 未写进账本的草稿保留在队列里，用户可以重试。
    @MainActor
    func confirmAll() async {
        guard let api else { return }
        var failed: [PendingDraft] = []
        var reasons: [String] = []
        for entry in pendingDrafts {
            do {
                _ = try await api.confirm(entry.draft, rawInput: entry.raw, source: entry.source, receiptPath: entry.receiptPath)
                // 与逐笔确认走同一条逻辑：否则"全部确认"会漏掉重复计划的建立
                await establishRecurringPlanIfNeeded(for: entry)
            } catch {
                failed.append(entry)
                reasons.append(RecordErrorCopy.message(for: error, input: entry.raw))
            }
        }
        pendingDrafts = failed
        if failed.isEmpty {
            session.markRecorded()
            receiptRawText = nil
        } else {
            session.fail("有 \(failed.count) 笔没记上：" + RecordErrorCopy.message(forDescription: reasons.first ?? ""))
        }
        await refresh()
    }
    /// 确认入账成功后：用户若显式说过"每月X号"这类话，就把重复计划建起来。
    ///
    /// 只在**显式**表达时才自动建（"订阅"这种推测不建，避免凭空多出计划）。
    /// 逐笔确认与"全部确认"都调用它——两条路径漏一条就会出现"确认了但下个月不提醒"。
    @MainActor
    func establishRecurringPlanIfNeeded(for entry: PendingDraft) async {
        guard !recurrenceOptOut.contains(entry.id), !entry.isFromPlan,
              let detected = detectedRecurrence(for: entry.draft, raw: entry.raw),
              detected.isExplicit else { return }
        await createRecurringPlan(
            from: entry.draft,
            name: entry.draft.extraction.merchant ?? entry.draft.extraction.category ?? "固定支出",
            cadence: detected.cadence
        )
    }

    /// 待确认草稿（带稳定 id：TransactionDraft 本身没有 id，队列的增删需要身份）。
    struct PendingDraft: Identifiable {
        let id = UUID()
        var draft: TransactionDraft
        /// 原始输入（文本或 OCR 全文）：确认时作为幂等键与学习信号。
        var raw: String
        /// 来自重复计划的那一期（用户手输时为 nil）。带着它才知道确认后要把
        /// `recurring_occurrences.transaction_id` 补上，以及界面上标注「按计划生成」。
        var recurringPlanID: RecurringPlanID?
        var periodKey: String?
        /// 这笔的来源（语音/文本/小票/按计划生成）——详情页据此说明"怎么来的"。
        var source: TransactionSource = .text
        /// 小票图片在沙盒 Documents 下的文件名（相对路径，避免容器路径变化失效）。
        var receiptPath: String?

        var isFromPlan: Bool { recurringPlanID != nil }
    }
    private(set) var pendingDrafts: [PendingDraft] = []
    /// 票据识别的原文（可展开自查，识别不准时用户能立刻看到读到了什么）
    private(set) var receiptRawText: String?
    /// 正在编辑的草稿（点队列任一笔打开）
    var editingDraftID: UUID?
    /// 用户声明的重复计划（订阅/房贷/房租…）。
    private(set) var recurringPlans: [RecurringPlan] = []
    /// 用户在这次输入里关掉了"以后自动重复"的草稿 id（显式识别出来的默认开启）。
    var recurrenceOptOut: Set<UUID> = []

    /// 草稿对应的重复识别结果（显式识别 or 猜测），供确认卡与编辑器展示。
    func detectedRecurrence(for draft: TransactionDraft, raw: String) -> DetectedRecurrence? {
        RecurringPlanEngine.detectRecurrence(in: raw, reference: draft.resolvedDate ?? clock.now(), calendar: appCalendar)
    }

    var appCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    /// 从草稿建立重复计划。
    ///
    /// **当期算进来**：刚记的这笔就是本期的记录，会被写进计划的期次表，
    /// 下期从**本期之后**开始自动生成。判"这笔算哪一期"用"离交易日最近的账期"——
    /// 人是提前几天交或拖几天才记都不会正好落在账期当天，
    /// 只看最近的账期，两种情况都自然归到本期（不需要额外的宽限参数）。
    @MainActor
    @discardableResult
    func createRecurringPlan(from draft: TransactionDraft, name: String, cadence: RecurrenceCadence) async -> Bool {
        guard let store, let amount = draft.resolvedAmount, amount.minorUnits > 0 else { return false }
        let anchor = draft.resolvedDate ?? clock.now()
        let currentPeriod = RecurringPlanEngine.closestPeriod(cadence: cadence, near: anchor, calendar: appCalendar)
        let nextDue = RecurringPlanEngine.nextDue(after: currentPeriod, cadence: cadence, calendar: appCalendar)
        let plan = RecurringPlan(
            name: name,
            amountMinor: amount.minorUnits,
            currency: amount.currency,
            categoryID: draft.resolvedCategoryID,
            accountID: draft.resolvedAccountID ?? accounts.first?.id,
            cadence: cadence,
            nextDueAt: nextDue,
            note: nil,
            createdAt: clock.now(),
            generatedCount: 1
        )
        do {
            try await store.upsertRecurringPlan(plan)
            // 把"本期已记"写进期次表：这样即便交易被更正/删除，也不会因为重算而把本期
            // 再生成一次草稿；同时计划的期数统计包含本期。
            let occurrence = RecurringOccurrence(
                planID: plan.id, name: plan.name, amountMinor: plan.amountMinor, currency: plan.currency,
                categoryID: plan.categoryID, accountID: plan.accountID,
                dueDate: currentPeriod,
                periodKey: RecurringPlanEngine.periodKey(planID: plan.id, dueDate: currentPeriod, calendar: appCalendar),
                nextDueAfter: nextDue
            )
            try await store.recordRecurringOccurrence(occurrence, planNextDueAt: nextDue, generatedCount: 1)
        } catch {
            notice("保存重复计划失败：\(error.localizedDescription)", isError: true)
            return false
        }
        await reloadRecurringPlans()
        notice("已设为\(cadence.summary)自动记账（这一笔算本期，下期起自动生成）")
        return true
    }

    @MainActor
    func setRecurringPlanPaused(_ plan: RecurringPlan, paused: Bool) async {
        guard let store else { return }
        do { try await store.setRecurringPlanPaused(id: plan.id, paused: paused) }
        catch { notice("操作失败：\(error.localizedDescription)", isError: true); return }
        await reloadRecurringPlans()
        notice(paused ? "已暂停「\(plan.name)」" : "已恢复「\(plan.name)」")
    }

    @MainActor
    func deleteRecurringPlan(_ plan: RecurringPlan) async {
        guard let store else { return }
        do { try await store.deleteRecurringPlan(id: plan.id) }
        catch { notice("删除失败：\(error.localizedDescription)", isError: true); return }
        await reloadRecurringPlans()
        notice("已删除「\(plan.name)」")
    }

    @MainActor
    func reloadRecurringPlans() async {
        guard let store else { return }
        recurringPlans = (try? await store.fetchRecurringPlans()) ?? []
    }

    /// 到期生成待确认草稿。**只生成草稿，不动账本**（Draft ≠ Transaction）。
    /// 幂等靠 `recurring_occurrences.period_key` 唯一约束，不靠"记得别重复跑"。
    @MainActor
    func materializeRecurringPlans() async {
        guard let store else { return }
        let plans = (try? await store.fetchRecurringPlans()) ?? []
        recurringPlans = plans
        guard !plans.isEmpty else { return }
        let existing = (try? await store.generatedPeriodKeys()) ?? []
        let materialization = RecurringPlanEngine.materialize(
            plans: plans, now: clock.now(), existingPeriodKeys: existing, calendar: appCalendar,
            periodKeyFor: { RecurringPlanEngine.periodKey(planID: $0, dueDate: $1, calendar: self.appCalendar) }
        )

        for occurrence in materialization.occurrences {
            // 已经在这个队列里（同一期）就跳过，避免界面重复
            if pendingDrafts.contains(where: { $0.periodKey == occurrence.periodKey }) { continue }
            var extraction = TransactionExtraction()
            extraction.merchant = occurrence.name
            extraction.amount = MoneyCandidate(minorUnits: occurrence.amountMinor,
                                              currency: occurrence.currency, confidence: FieldConfidence(1))
            var draft = TransactionDraft(
                extraction: extraction,
                resolvedAmount: Money(unchecked: occurrence.amountMinor, currency: occurrence.currency),
                resolvedDate: occurrence.dueDate,
                resolvedAccountID: occurrence.accountID,
                resolvedCategoryID: occurrence.categoryID,
                type: .expense
            )
            draft.resolvedDestinationAccountID = nil
            pendingDrafts.append(PendingDraft(
                draft: draft,
                raw: "\(occurrence.name) \(Double(occurrence.amountMinor) / 100)（按\(plans.first { $0.id == occurrence.planID }?.cadence.summary ?? "计划")自动生成）",
                recurringPlanID: occurrence.planID,
                periodKey: occurrence.periodKey,
                source: .recurring
            ))
        }
        // **逐期**落库并推进（每期一个事务）。即使草稿被用户丢弃，这一期也算"已生成"，
        // 不会在下次启动时又冒出来——丢弃是用户的明确决定。
        for occurrence in materialization.occurrences {
            let final = materialization.updatedPlans.first { $0.id == occurrence.planID }
            do {
                try await store.recordRecurringOccurrence(
                    occurrence,
                    planNextDueAt: occurrence.nextDueAfter,
                    generatedCount: final?.generatedCount ?? 1
                )
            } catch {
                // 这一期没记上，下次启动会**又生成一次**草稿（用户会以为它反复出现）→ 必须说话
                notice("重复计划「\(occurrence.planID.rawValue.prefix(8))…」这一期没记上，下次可能再提示一次：\(error.localizedDescription)", isError: true)
            }
        }
        await reloadRecurringPlans()
        let generated = materialization.occurrences.count
        if generated > 0 {
            notice("按计划生成了 \(generated) 笔待确认")
        }
    }

    @MainActor
    func confirmDraft() async {
        guard let api, let draft = session.draft else { return }
        do {
            _ = try await api.confirm(draft, rawInput: session.lastInput, source: .text)
            session.markRecorded()
            await refresh()
        } catch {
            session.fail(RecordErrorCopy.message(for: error, input: session.lastInput))
        }
    }

    /// Ask = 三路智能入口（冻结设计：Ask 是「我想知道/决定什么」）：
    /// 决策问题 → DecisionEngine；假设问题（如果…）→ ScenarioEngine；其余 → AskEngine 分析。
    @MainActor
    func ask(_ questionOverride: String? = nil) async {
        let question = (questionOverride ?? askInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        askInput = ""

        if DecisionEngine.isDecisionQuestion(question) {
            let answer = DecisionEngine.evaluate(
                question: question, transactions: transactions, accounts: accounts,
                recurring: recurring, constitutionBufferMinor: bufferMinorValue(),
                reference: Date(), currency: .cny, timeZone: timeZone
            )
            lastAskResult = .decision(answer)
            askHistory.append(AskExchange(question: question, result: .decision(answer), grounded: nil, at: Date()))
            return
        }
        if let (delta, horizon) = Self.parseWhatIf(question) {
            let questionModel = ScenarioQuestion(monthlyExpenseDeltaMinor: delta, horizonDays: horizon)
            let result = ScenarioEngine.simulate(
                question: questionModel, transactions: transactions, accounts: accounts,
                goals: goalProgress.map(\.goal), bufferMinor: bufferMinorValue() ?? 0,
                reference: Date(), currency: .cny
            )
            if let result {
                lastAskResult = .scenario(result, questionModel)
                askHistory.append(AskExchange(question: question, result: .scenario(result, questionModel), grounded: nil, at: Date()))
                return
            }
        }
        // 贷款/债务问题：确定性引擎直接答（离线可用；云端开启时 Agent 还会用 calculate_debt 工具复核）
        if let debtAnswer = AskEngine.debtAnswer(question: question) {
            lastGrounded = AnswerGrounding.ground(
                debtAnswer, ledgerVersion: ledgerVersion, transactions: transactions, reference: Date(),
                engine: "DebtEngine"
            )
            lastAskResult = .analysis(debtAnswer)
            askHistory.append(AskExchange(question: question, result: .analysis(debtAnswer), grounded: lastGrounded, at: Date()))
            await explainIfCloudEnabled(debtAnswer, question: question)
            return
        }

        if let api {
            let answer = api.ask(
                question, transactions: transactions, categories: categories,
                // 与首页卡片同一个数（口径一致）
                safeToSpendMinor: homeState?.safeToSpend.minorValue
            )
            // Trust Plane：答案必须变成「主张 + 证据链」才允许离开引擎（INV-16，coverage 100%）
            lastGrounded = AnswerGrounding.ground(
                answer, ledgerVersion: ledgerVersion, transactions: transactions, reference: Date()
            )
            lastAskResult = .analysis(answer)
            askHistory.append(AskExchange(question: question, result: .analysis(answer), grounded: lastGrounded, at: Date()))
            await explainIfCloudEnabled(answer, question: question)
        }
    }

    /// 云端解释/Agentic 编排（确定性答案已产出后调用；未开启云端则不做任何事，INV-18）。
    @MainActor
    private func explainIfCloudEnabled(_ answer: FinancialAnswer, question: String) async {
        do {
            // 解释层：确定性答案先出。开启云端 AI 时升级为 **Agentic 编排**——
            // LLM 决定查哪些确定性工具 → 工具执行（唯一数字来源）→ LLM 综合作答 →
            // 数字防火墙（工具结果之外的数字 = 整体拒绝）。任何失败都退回纯确定性路径（INV-18）。
            lastExplanation = nil
            lastExplanationIsAI = false
            lastAgentTools = []
            lastAgentDegradedReason = nil
            if cloudAIEnabled, let gateway = buildCloudGateway() {
                let snapshot = AgentSnapshot(
                    transactions: transactions, categories: categories, accounts: accounts,
                    goals: goalProgress, recurring: recurring,
                    incomeModel: incomeModel, forecast: forecast, profile: profile,
                    sheet: sheet, timeline: cashTimeline, bufferMinor: bufferMinorValue(),
                    budgetStatuses: budgetStatuses, merchantNames: merchantNames,
                    reference: Date(), timeZone: timeZone
                )
                // 用 AgentRuntime（带租期/断点/重试）而不是裸 AgentLoop：
                // 规划+作答是两次推理模型调用，可能很慢——租期到了就快速降级，
                // 让用户拿到确定性答案，而不是长时间干等（此前正是这个问题）。
                let outcome = await AgentRuntime.run(
                    question: question,
                    availableTools: AgentTools.registry(for: snapshot),
                    planner: LLMAgentPlanner(gateway: gateway),
                    config: AgentRuntimeConfig(maxTotalSeconds: 12, maxPlanningRetries: 1),
                    checkpointKey: "ask-\(question.hashValue)",
                    checkpointStore: agentCheckpoints
                )
                let turn = outcome.turn
                if turn.usedAI {
                    lastExplanation = turn.answer
                    lastExplanationIsAI = true
                    lastAgentTools = turn.toolCalls.map(\.tool)
                } else if turn.toolCalls.isEmpty == false {
                    // 走了编排但被防火墙拦下：如实告知，证据链仍在
                    lastAgentTools = turn.toolCalls.map(\.tool)
                } else {
                    // Agentic 没答上来：如实记录原因（区分"连不上/超时"与"问法没学会"），
                    // 再退回措辞层（同样受数值防火墙约束）
                    lastAgentDegradedReason = outcome.trace.degradedReason
                    let explained = await ExplanationAgent(gateway: gateway).explain(answer)
                    if explained != answer.headline {
                        lastExplanation = explained
                        lastExplanationIsAI = true
                    }
                }
            }
        }
    }

    /// 当前答案的可信度标注与证据链（Ask 结果卡展示「来源」与「为什么」）。
    private(set) var lastGrounded: GroundedAnswer?
    /// 解释层文本（LLM 组织语言，数字仍来自引擎）。为 nil 时 UI 用确定性 headline。
    private(set) var lastExplanation: String?
    private(set) var lastExplanationIsAI = false
    /// 本次回答 Agent 实际调用的工具名（让「AI 在做什么」看得见）。
    private(set) var lastAgentTools: [String] = []
    /// Agentic 降级原因（nil = 正常）。用于把"连不上/超时"与"问法没学会"区分开。
    private(set) var lastAgentDegradedReason: String?
    /// Agent 运行断点（进程内；落盘实现留给后续）
    private let agentCheckpoints = InMemoryCheckpointStore()
    /// 票据识别：进行中（用于输入条的进度与禁用）
    var isScanningReceipt = false
    /// 票据识别：给用户的单行说明（识别依据，例如「读到合计行：合计 128.00」）
    private(set) var receiptScanNote: String?
    /// 金额是谁定的：票面关键字，还是 AI 判读（用户据此判断可信度）。
    private(set) var receiptValueSource: String?
    /// 双源交叉验证的结论（"两个来源都识别为 ¥609" / "两个来源不一致…"）。
    /// 为什么要单独一行：单看金额看不出来它是"一个来源给的"还是"两个独立来源都确认过的"，
    /// 而这正是用户判断敢不敢直接确认的关键。
    private(set) var receiptVerificationNote: String?
    /// 票面候选行项（可展开核对）。
    private(set) var receiptAmountCandidates: [ReceiptOCR.ReceiptAmountCandidate] = []
    /// 店名没读出来时的说明（诚实告知，而不是默默填个假名字）。
    private(set) var receiptMerchantNote: String?
    /// 识别到的视觉行（文本 + 字高 + 金额字高）。
    /// 为什么要给用户看这个：金额取错时，只有看到"我们把这行读成了什么、字有多大"，
    /// 才能判断是识别问题还是抽取问题——这也是我自己定位真实小票问题的唯一有效手段。
    struct ReceiptRowView: Identifiable {
        let id = UUID()
        let text: String
        let height: Double
        let amountHeight: Double
    }
    private(set) var receiptRows: [ReceiptRowView] = []

    /// 「如果每月少花 500」「每月多存 1000 会怎样」→（月度支出变化, 30 天）
    static func parseWhatIf(_ question: String) -> (Int64, Int)? {
        guard question.contains("如果") || question.contains("假如") || question.contains("少花")
                || question.contains("多存") || question.contains("省下") || question.contains("少存") else { return nil }
        let parsed = ChineseRuleParser.parse(question)
        guard let amount = parsed.extraction.amount else { return nil }
        let isSaving = !(question.contains("多花") || question.contains("多消费"))
        return (isSaving ? -amount.minorUnits : amount.minorUnits, 30)
    }

    @MainActor
    func bufferMinorValue() -> Int64? {
        let stored = UserDefaults.standard.object(forKey: "yuzhang.cashBufferMinor") as? Int
        return stored.map(Int64.init)
    }

    /// 安全底线（现金缓冲宪法）配置
    @MainActor
    func setCashBuffer(yuan: Int64?) async {
        if let yuan {
            UserDefaults.standard.set(Int(yuan * 100), forKey: "yuzhang.cashBufferMinor")
        } else {
            UserDefaults.standard.removeObject(forKey: "yuzhang.cashBufferMinor")
        }
        await refresh()
    }
}

// MARK: - 根视图（Home = State，首卡 Safe-to-Spend）

/// sheet(item:) 需要 Identifiable：包一层。
struct GoalBox: Identifiable {
    let value: GoalDefinition
    var id: UUID { value.id.rawValue }
}

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppModel.self) private var model

    /// 符号可用性兜底：确保任何系统版本上 Tab 图标不空显。
    static func tabSymbol(_ preferred: String, fallback: String) -> String {
        #if os(iOS)
        if UIImage(systemName: preferred) != nil { return preferred }
        #endif
        return fallback
    }

    /// QA/演示：默认打开哪个 Tab（UserDefaults "yuzhang.debugTab"：home/ledger/ask/me）。
    private static var initialTab: Int {
        guard let raw = UserDefaults.standard.string(forKey: "yuzhang.debugTab") else { return -1 }
        switch raw {
        case "home": return 0
        case "ledger": return 1
        case "ask": return 2
        case "me": return 3
        default: return -1
        }
    }
    /// -1 表示未指定：交给系统状态恢复（正常用户行为）。
    private static var debugTabOverride: Int? {
        let tab = initialTab
        return tab >= 0 ? tab : nil
    }
    @State private var selectedTab: Int = RootView.debugTabOverride ?? 0
    /// QA/截图：语音自动开始聆听（`yuzhang.debugVoice`，直接读沙盒 plist）。由输入条消费后置回 false。
    @State private var voiceAutoStartRequested = UserDefaults.standard.bool(forKey: "yuzhang.debugVoice")
    /// 正在编辑的目标（点目标卡进入；此前目标只能创建）
    @State private var editingGoal: GoalDefinition?
    @State private var goalNameInput = ""
    @State private var goalAmountInput = ""
    @State private var goalDeadlineInput: Date?

    /// QA/截图：把证据链默认展开（`yuzhang.debugExpandEvidence`）。
    /// 证据链藏在折叠里是刻意的，但要核验它渲染成什么样，就得先能看到它。
    @State private var evidenceChainExpanded = UserDefaults.standard.bool(forKey: "yuzhang.debugExpandEvidence")

    /// 选择绑定：debugTab 存在时 getter 恒返回目标 Tab。
    /// 这样即便系统在首帧后恢复了上次的 Tab，视图也不会跟随（QA/截图专用；正常用户走系统恢复）。
    private var tabSelection: Binding<Int> {
        Binding(
            get: { RootView.debugTabOverride ?? selectedTab },
            set: { selectedTab = $0 }
        )
    }
    @State private var showWeeklyReview = false
    @State private var showGoalCreator = false
    @State private var goalInput = ""

    var body: some View {
        @Bindable var model = model
        return TabView(selection: tabSelection) {
            homeTab
                .tabItem { Label { Text("首页") } icon: { BrandTabIcon(kind: .home) } }
                .tag(0)
            LedgerScreen()
                // 账本 = 手绘小票（与 App 图标同源，品牌化识别）
                .tabItem { Label { Text("账本") } icon: { BrandTabIcon(kind: .ledger) } }
                .tag(1)
            askTab
                .tabItem { Label { Text("问语账") } icon: { BrandTabIcon(kind: .ask) } }
                .tag(2)
            MeScreen()
                .tabItem { Label { Text("我的") } icon: { BrandTabIcon(kind: .me) } }
                .tag(3)
        }
        // 全局提示条：处处可见，2.6 秒自动消失；失败用琥珀色而不是红色（不制造恐慌）
        .overlay(alignment: .top) {
            if let notice = model.userNotice {
                Label(notice.text, systemImage: notice.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(YZTypography.meta.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(notice.isError ? AnyShapeStyle(Color.orange.gradient) : AnyShapeStyle(Color.accentColor.gradient),
                                in: Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                    .padding(.horizontal, YZSpacing.large)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .accessibilityAddTraits(.isStaticText)
                    .task(id: notice.id) {
                        try? await Task.sleep(for: .seconds(2.6))
                        withAnimation(.snappy) { model.userNotice = nil }
                    }
            }
        }
        .onChange(of: selectedTab) { _, _ in
            Haptics.selection() // 切换触觉（iOS 原生手感）
        }
        .onChange(of: scenePhase) { _, phase in
            // 退到后台即落盘（WAL checkpoint）：下次启动更快，崩溃恢复成本更小
            if phase != .active {
                Task { await model.persistOnBackground() }
            }
        }
        .sheet(isPresented: Binding(
            get: { !model.onboardingDone },
            set: { _ in }
        )) {
            OnboardingView()
                .environment(model)
                .interactiveDismissDisabled()
        }
        // 目标编辑：改金额/名称/截止日（此前目标**只能创建**，写错就永远卡住）
        .sheet(item: Binding(
            get: { editingGoal.map(GoalBox.init) },
            set: { if $0 == nil { editingGoal = nil } }
        )) { box in
            NavigationStack {
                Form {
                    Section {
                        TextField("目标名（例如：旅行基金）", text: $goalNameInput)
                        TextField("目标金额（元）", text: $goalAmountInput)
                            .keyboardType(.numberPad)
                    } footer: {
                        Text("金额是「要存到多少」，不是每月要存多少。")
                    }
                    Section {
                        if goalDeadlineInput == nil {
                            Button("设置截止日") { goalDeadlineInput = Date().addingTimeInterval(90 * 86_400) }
                        } else {
                            DatePicker("截止日", selection: Binding(
                                get: { goalDeadlineInput ?? Date() },
                                set: { goalDeadlineInput = $0 }
                            ), displayedComponents: .date)
                            Button("清除截止日") { goalDeadlineInput = nil }
                        }
                    }
                    Section {
                        Button(role: .destructive) {
                            let goal = box.value
                            editingGoal = nil
                            Task { await model.deleteGoal(goal) }
                        } label: { Label("删除这个目标", systemImage: "trash") }
                    }
                }
                .navigationTitle("编辑目标")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { editingGoal = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            let goal = box.value
                            let name = goalNameInput
                            let yuan = Int64(goalAmountInput.trimmingCharacters(in: .whitespaces)) ?? 0
                            let deadline = goalDeadlineInput
                            editingGoal = nil
                            Task { await model.updateGoal(goal, name: name, targetYuan: yuan, deadline: deadline) }
                        }
                    }
                }
            }
        }
        .sheet(item: Binding(
            get: { model.evidenceTitle.map(EvidenceTitle.init) },
            set: { if $0 == nil { model.evidenceTitle = nil } }
        )) { title in
            EvidenceSheet(title: title.value, transactions: model.evidenceTransactions)
        }
        .sheet(item: Binding(
            get: { model.editingDraftID.flatMap { model.pendingDraft($0) } },
            set: { if $0 == nil { model.editingDraftID = nil } }
        )) { entry in
            DraftEditorSheet(entry: entry)
                .environment(model)
        }
        .sheet(isPresented: $model.showPaywall) {
            PaywallScreen().environment(model)
        }
        .sheet(isPresented: $showWeeklyReview) {
            WeeklyReviewSheet(review: model.weeklyReview())
        }
        // 交易详情挂根层：首页/账本/全部交易任一入口点开都在此弹出并可就地编辑。
        // （此前只挂在 LedgerScreen，从二级页点开会静默无反应）
        .sheet(item: Binding(
            get: { model.detailTransaction.map(TransactionBox.init) },
            set: { if $0 == nil { model.detailTransaction = nil } }
        )) { box in
            TransactionDetailSheet(transaction: box.value)
        }
        .alert("新建目标", isPresented: $showGoalCreator) {
            TextField("例如：存 3 万旅行基金", text: $goalInput)
            Button("取消", role: .cancel) {}
            Button("创建") {
                let text = goalInput
                Task { await model.createGoal(from: text) }
            }
        } message: {
            Text("金额和名称会自动识别")
        }
    }

    private var homeTab: some View {
        @Bindable var model = model
        // 附件槽等 @escaping 闭包捕获不可变别名（Strict Concurrency：不捕获可变 @Bindable 局部变量）
        let modelRef = model
        return NavigationStack {
            // ScrollViewReader 只为 QA 截图服务：yuzhang.debugScrollTo=recent-transactions
            // 时自动滚到指定区块（首页很长，屏外的区块否则没法验收）。
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: YZSpacing.large) {
                    // 第一屏：我现在能花多少 + 立即记账（最高频动作紧跟主卡）
                    if let state = model.homeState {
                        SafeToSpendCard(state: state)
                            .onAppear { LaunchMetrics.mark("home-first-frame") }
                    }

                    RecordInputView(
                        session: $model.session,
                        onSubmit: { text in Task { await model.submitRecord(text) } },
                        autoStartListening: $voiceAutoStartRequested,
                        // QA/截图：把语音的各个状态直接摆出来（模拟器无法授予语音识别权限）
                        debugSpeechState: UserDefaults.standard.string(forKey: "yuzhang.debugSpeechState")
                    ) {
                        // 票据识别：用户只做「选一张图」，OCR/解析/容错在设备端完成。
                        // 外观走 yzBarControl()（与语音同尺寸、描边层级），否则会与条内其他控件脱节。
                        PhotosPicker(selection: $receiptPickerItem, matching: .images, photoLibrary: .shared()) {
                            Group {
                                if modelRef.isScanningReceipt {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "doc.text.viewfinder")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .yzBarControl(isBusy: modelRef.isScanningReceipt)
                        }
                        .disabled(modelRef.isScanningReceipt)
                        .accessibilityLabel("识别小票记账")
                        .tipIfEnabled(model.onboardingDone, ScanReceiptTip())
                        // 选中图片后自动识别（task(id:) 语义比 onChange 更贴切：一次选择 = 一次处理）
                        .task(id: receiptPickerItem) {
                            guard let item = receiptPickerItem else { return }
                            if let data = try? await item.loadTransferable(type: Data.self) {
                                await modelRef.submitReceipt(imageData: data)
                            }
                            receiptPickerItem = nil
                        }
                    }
                    .tipIfEnabled(model.onboardingDone, VoiceRecordTip())

                    // 票据识别的依据 + 识别原文（可展开自查：识别不准时用户能立刻看出读到了什么）
                    if let note = model.receiptScanNote {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Label(note, systemImage: "doc.text.magnifyingglass")
                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                                if let source = model.receiptValueSource {
                                    Text(source)
                                        .font(YZTypography.micro.weight(.semibold))
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            if let merchantNote = model.receiptMerchantNote {
                                Label(merchantNote, systemImage: "storefront")
                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                            }
                            // 双源交叉验证的结论：只有本机识别 vs 本机+云端都确认过，
                            // 决定了用户敢不敢直接点确认，所以要单独摆出来而不是混在依据里。
                            if let verification = model.receiptVerificationNote {
                                Label(verification, systemImage: "checkmark.seal")
                                    .font(YZTypography.meta)
                                    .foregroundStyle((model.receiptValueSource?.contains("+") ?? false)
                                                     ? Color.accentColor : Color.secondary)
                            }
                            // 票面金额候选：金额取错时，用户能立刻看出"票面上还有哪些数"，
                            // 从而判断我们是不是取到了那一笔。
                            if !model.receiptAmountCandidates.isEmpty {
                                DisclosureGroup {
                                    VStack(alignment: .leading, spacing: 6) {
                                        ForEach(Array(model.receiptAmountCandidates.enumerated()), id: \.offset) { _, candidate in
                                            HStack(alignment: .top, spacing: 8) {
                                                Text(YZMoney.format(minor: candidate.amountMinor))
                                                    .font(YZTypography.micro.weight(.semibold)).monospacedDigit()
                                                Text(candidate.sourceLine)
                                                    .font(YZTypography.micro)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                                Spacer(minLength: 0)
                                            }
                                        }
                                        Text("票面上出现过的金额（不含优惠负数）。若总额不在其中，请直接改金额。")
                                            .font(YZTypography.micro).foregroundStyle(.tertiary)
                                    }
                                } label: {
                                    Text("票面金额候选（\(model.receiptAmountCandidates.count) 个）").font(YZTypography.meta)
                                }
                            }
                            // 识别到的视觉行 + 字高：金额取错时，这是判断"识别错还是抽取错"的唯一依据
                            if !model.receiptRows.isEmpty {
                                DisclosureGroup {
                                    VStack(alignment: .leading, spacing: 4) {
                                        ForEach(model.receiptRows) { row in
                                            HStack(alignment: .top, spacing: 8) {
                                                Text(String(format: "%.3f", row.amountHeight))
                                                    .font(.system(.caption2, design: .monospaced))
                                                    .foregroundStyle(.tertiary)
                                                    .frame(width: 42, alignment: .leading)
                                                Text(row.text)
                                                    .font(YZTypography.micro)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                        }
                                        Text("左侧数字是「该行含数字字块」的相对字高——总额通常是最大的那个。")
                                            .font(YZTypography.micro).foregroundStyle(.tertiary)
                                    }
                                    .textSelection(.enabled)
                                } label: {
                                    Text("识别到的行（\(model.receiptRows.count) 行）").font(YZTypography.meta)
                                }
                            }
                            if let raw = model.receiptRawText, !raw.isEmpty {
                                DisclosureGroup {
                                    ScrollView {
                                        Text(raw).font(YZTypography.micro).textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .frame(maxHeight: 180)
                                } label: {
                                    Text("查看识别原文").font(YZTypography.meta)
                                }
                            }
                        }
                        .padding(.horizontal, YZSpacing.large)
                    }

                    // 待确认队列：**每一笔都能点开看明细**（此前只显示最后一张卡，
                    // 出现"提示 2 笔却点不开"的问题）
                    draftQueueSection
                        .animation(.snappy(duration: 0.3), value: model.pendingDrafts.count)

                    // 第二层：需要我注意的事（合并洞察与干预队列，最多 2 条；无事时一行说明）
                    attentionSection

                    // 第三层：财务状态（净值/健康度 + 30 天现金流曲线，一张卡看完）
                    financialStateCard

                    // 第四层：趋势与目标
                    trendAndGoalsSection

                    // 第五层：最近交易（明细归账本页，首页只留最近 5 笔）
                    recentTransactions
                        .id("recent-transactions")
                        .padding(.horizontal, YZSpacing.large)
                }
                .padding(.vertical, YZSpacing.large)
            }
            .task {
                // QA/截图：滚到指定区块（首页很长，屏外区块没法直接验收）。
                // 用 .task + 延迟而不是 .onAppear：onAppear 触发时布局还没完成，
                // scrollTo 会静默无效（实测第一次就是这么失败的）。
                guard let target = UserDefaults.standard.string(forKey: "yuzhang.debugScrollTo"),
                      !target.isEmpty else { return }
                try? await Task.sleep(for: .seconds(1.2))
                proxy.scrollTo(target, anchor: .top)
            }
            }
            .navigationTitle("语账")
            .refreshable { await model.refresh() }
            .task { await model.ensureFinancialStateLoaded() }
            // 触感分级（Apple 调性：成功一次轻脆反馈、失败一次错误反馈，不乱震）
            .sensoryFeedback(.success, trigger: model.session.phase == .recorded)
            .sensoryFeedback(.error, trigger: model.session.isFailed)
        }
    }

    private var askTab: some View {
        @Bindable var model = model
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: YZSpacing.large) {
                    if model.askHistory.isEmpty {
                        VStack(spacing: 14) {
                            Image("AppIconPreview")
                                .resizable()
                                .frame(width: 72, height: 72)
                                .clipShape(RoundedRectangle(cornerRadius: 72 * 0.2237, style: .continuous))
                                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                                .padding(.top, 32)
                            Text("问我关于你的钱")
                                .font(.title3.weight(.semibold))
                                .popoverTip(AskAnythingTip())
                            Text("所有回答都基于你自己的账本，附计算口径")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            VStack(spacing: 10) {
                                askSuggestion("这个月为什么花这么多？", icon: "chart.line.uptrend.xyaxis")
                                // 「还能花多少」是问得最多的一句，要放在建议里——
                                // 光有意图、用户不知道能这么问，等于没做。
                                askSuggestion("这个月还能花多少？", icon: "hand.raised")
                                askSuggestion("这个月花了多少？", icon: "yensign.circle")
                                askSuggestion("结余多少？", icon: "banknote")
                                askSuggestion("能不能买 ¥3,000 的电脑？", icon: "questionmark.circle")
                                askSuggestion("如果每月少花 500 会怎样？", icon: "wand.and.stars")
                            }
                            .padding(.top, 10)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, YZSpacing.large)
                    } else {
                        // 对话历史（最新在下），Ask 是对话而不是一次性查询
                        ForEach(model.askHistory) { exchange in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Spacer()
                                    Text(exchange.question)
                                        .font(.subheadline)
                                        .padding(.horizontal, 12).padding(.vertical, 7)
                                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                                        .foregroundStyle(Color.accentColor)
                                }
                                askResultCard(exchange.result, grounded: exchange.grounded)
                            }
                            .padding(.horizontal, YZSpacing.large)
                        }
                        if !model.followUps.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("继续问").font(YZTypography.meta).foregroundStyle(.secondary)
                                ForEach(model.followUps, id: \.self) { text in
                                    askSuggestion(text, icon: "arrow.turn.down.right")
                                }
                            }
                            .padding(.horizontal, YZSpacing.large)
                        }
                    }
                }
                .padding(.vertical, YZSpacing.large)
            }
            .navigationTitle("问语账")
            .safeAreaInset(edge: .bottom) {
                HStack {
                    TextField("问语账：这个月为什么花这么多？", text: $model.askInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await model.ask() } }
                    Button("问") { Task { await model.ask() } }
                        .buttonStyle(.borderedProminent)
                }
                .padding()
                .background(.bar)
            }
        }
    }

    /// 品牌化建议问题胶囊（图标 + 文字，品牌色系）。
    private func askSuggestion(_ text: String, icon: String) -> some View {
        Button {
            model.askInput = text
            Task { await model.ask() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(text).font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .background(Color.accentColor.opacity(0.12), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    /// 每轮问答对应的证据链（历史轮次用它自己的 grounded，而不是"当前"那条）。
    private func askResultCard(_ result: AppModel.AskResult, grounded: GroundedAnswer? = nil) -> some View {
        switch result {
        case .analysis(let answer):
            answerCard(answer, grounded: grounded)
        case .decision(let decision):
            decisionCard(decision)
        case .scenario(let scenario, let question):
            scenarioCard(scenario, question: question)
        }
    }

    /// 决策答案卡（冻结规则：No-Action 必现、最低现金路径、What Would Change This）
    private func decisionCard(_ decision: DecisionAnswer) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("决策分析", systemImage: "scalemass.fill")
                .font(YZTypography.sectionHeader)
                .foregroundStyle(.indigo)
            Text(decision.headline).font(.headline)
            ForEach(decision.options, id: \.label) { option in
                decisionOptionRow(option)
            }
            // 分解置信度：展示最短板，而不是一个笼统百分数
            if let confidence = decision.confidence, let limiting = confidence.limitingFactor {
                HStack(spacing: 6) {
                    Image(systemName: "gauge.medium").font(YZTypography.meta).foregroundStyle(.secondary)
                    Text("可信度短板：\(limiting.name)（\(limiting.reason)）")
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                }
            }
            if let gate = decision.hardGate, gate.blocked, let level = gate.blockingLevel {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill").font(YZTypography.meta).foregroundStyle(.red)
                    Text(gate.reason ?? "\(level.title)目标未满足")
                        .font(YZTypography.meta).foregroundStyle(.red)
                }
            }
            // Minimum Cash Path 四要素：最低现金 / 最低点日期 / 击穿 / 恢复日
            if let option = decision.options.first(where: { !$0.isNoAction }),
               let minDate = option.minimumCashDate {
                VStack(alignment: .leading, spacing: 3) {
                    Text("最低现金路径").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.to.line").font(YZTypography.meta).foregroundStyle(.orange)
                        Text("最低 \u{00A5}\(option.minimumCashAfterMinor.map { String(format: "%.0f", Double($0) / 100) } ?? "-") · \(Self.shortDateLabel(minDate))")
                            .font(YZTypography.meta)
                    }
                    if let recovery = option.recoveryDate {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.up.forward").font(YZTypography.meta).foregroundStyle(.green)
                            Text("预计 \(Self.shortDateLabel(recovery)) 回到缓冲线之上").font(YZTypography.meta)
                        }
                    }
                }
            }
            if !decision.whatWouldChange.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("什么会改变结论").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(decision.whatWouldChange, id: \.self) { line in
                        Text("· " + line).font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                }
            }
            DisclosureGroup("计算口径") {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(decision.calculations, id: \.self) { line in
                        Text(line).font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                }
            }
            .font(YZTypography.meta)
            Text(decision.caveats.joined(separator: "；"))
                .font(YZTypography.meta).foregroundStyle(.tertiary)
        }
        .padding(YZSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
    }

    @ViewBuilder
    private func decisionOptionRow(_ option: DecisionOption) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: Self.optionSymbol(option))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Self.optionColor(option))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(option.label).font(.subheadline.weight(.medium))
                    verdictChip(option)
                }
                Text(option.impact).font(YZTypography.meta).foregroundStyle(.secondary)
            }
        }
    }

    static func optionSymbol(_ option: DecisionOption) -> String {
        if option.isNoAction { return "hand.raised.fill" }
        return option.verdict == .infeasible ? "xmark.circle.fill" : "circle.dashed"
    }

    static func optionColor(_ option: DecisionOption) -> Color {
        if option.isNoAction { return .secondary }
        return option.verdict == .infeasible ? .red : .teal
    }

    @ViewBuilder
    private func verdictChip(_ option: DecisionOption) -> some View {
        let (text, tint): (String, Color) = {
            switch option.verdict {
            case .recommended: return ("推荐", .green)
            case .feasible: return ("可行", .teal)
            case .infeasible: return ("不可行", .red)
            case .neutral: return ("备选", .gray)
            }
        }()
        Text(text).font(YZTypography.meta.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(tint.opacity(0.13), in: Capsule())
    }

    /// What-if 答案卡（Scenario 隔离：只推演，不动账本）
    private func scenarioCard(_ scenario: ScenarioResult, question: ScenarioQuestion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("如果这样会怎样", systemImage: "wand.and.stars")
                .font(YZTypography.sectionHeader)
                .foregroundStyle(.purple)
            let delta = question.monthlyExpenseDeltaMinor
            Text(delta < 0
                 ? "每月少花 " + YZMoney.format(minor: -delta) + "，30 天后："
                 : "每月多花 " + YZMoney.format(minor: delta) + "，30 天后：")
                .font(.headline)
            HStack(spacing: 16) {
                scenarioMetric("现在", scenario.baseEndCashMinor, .secondary)
                Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                scenarioMetric("之后", scenario.scenarioEndCashMinor, scenario.scenarioEndCashMinor >= scenario.baseEndCashMinor ? .green : .red)
            }
            if let breach = scenario.breachDate {
                Label("按此节奏将在 " + DateFormatter.short.string(from: breach) + " 击穿你的安全底线", systemImage: "exclamationmark.triangle.fill")
                    .font(YZTypography.meta).foregroundStyle(.orange)
            }
            if let goalDelta = scenario.goalCompletionDeltaDays, goalDelta != 0 {
                Text(goalDelta < 0
                     ? "目标完成可提前约 \(abs(goalDelta)) 天"
                     : "目标完成将推迟约 \(goalDelta) 天")
                    .font(YZTypography.meta).foregroundStyle(.secondary)
            }
            Text("仅为推演，不会改动你的账本。")
                .font(YZTypography.meta).foregroundStyle(.tertiary)
        }
        .padding(YZSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
    }

    private func scenarioMetric(_ label: String, _ minor: Int64, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(YZTypography.meta).foregroundStyle(.secondary)
            Text(YZMoney.format(minor: minor, approximate: true))
                .font(.headline).monospacedDigit().foregroundStyle(color)
        }
    }

    private func answerCard(_ answer: FinancialAnswer, grounded: GroundedAnswer? = nil) -> some View {
        let proof = grounded ?? model.lastGrounded
        return VStack(alignment: .leading, spacing: YZSpacing.small) {
            HStack {
                Text(answer.headline).font(YZTypography.title)
                Spacer()
                if let grounded = proof {
                    Text(grounded.authorityLabel)
                        .font(YZTypography.meta.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(authorityTint(grounded.chain.weakestAuthority).opacity(0.15), in: Capsule())
                        .foregroundStyle(authorityTint(grounded.chain.weakestAuthority))
                }
            }
            // Agentic 没答上来时如实说明原因（不要含糊成"没学会"）
            if let reason = model.lastAgentDegradedReason, !model.lastExplanationIsAI {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.bubble").font(YZTypography.meta).foregroundStyle(.orange)
                    Text("云端 AI 这次没有给出回答（\(reason)）。下面是账本里能确定的部分。")
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                }
            }
            // 解释层（可选）：措辞由 AI 组织，数字一律来自工具输出（超出即被防火墙拦下）
            if model.lastExplanationIsAI, let explained = model.lastExplanation {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "text.bubble").font(YZTypography.meta).foregroundStyle(Color.accentColor)
                    Text(explained).font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
            // 证据行：**只有真有去处才给箭头**。此前不管能不能下钻都画箭头，
            // 于是「区间：…」「分类：…」这类行点开是一张空列表——会点没反应比不能点更糟。
            let knownCategories = Set(model.categories.map(\.name))
            ForEach(answer.evidence, id: \.self) { line in
                let link = AskEvidenceLink.resolve(line, knownCategories: knownCategories)
                switch link {
                case .category(let name):
                    Button {
                        Task { await model.loadEvidence(categoryName: name) }
                    } label: {
                        HStack {
                            Text("· \(line)").font(YZTypography.meta)
                            Spacer()
                            Image(systemName: "chevron.right").font(YZTypography.meta).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                case .none:
                    Text("· \(line)").font(YZTypography.meta)
                }
            }
            if let grounded = proof, !grounded.chain.nodes.isEmpty {
                DisclosureGroup(isExpanded: $evidenceChainExpanded) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(grounded.chain.nodes, id: \.id) { node in
                            chainNodeRow(node)
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Label("证据链（\(grounded.chain.nodes.count) 条，可回溯到原始交易）", systemImage: "checkmark.seal")
                        .font(YZTypography.meta)
                        .foregroundStyle(.secondary)
                }
            }
            // AI 侧的"做了什么"是管道，不是答案：收到折叠里，别把结论挤到屏幕外。
            if !model.lastAgentTools.isEmpty || model.lastExplanationIsAI {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        if !model.lastAgentTools.isEmpty {
                            Text("只读工具：" + model.lastAgentTools.map { Self.toolLabel($0) }.joined(separator: "、"))
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                        Text(model.lastExplanationIsAI
                             ? "措辞由云端 AI 组织；数字全部来自工具输出，越界会被防火墙拦下。"
                             : "本次没有使用云端 AI，下面的数字全部来自确定性引擎。")
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                    .padding(.top, 4)
                } label: {
                    Label("这次 AI 做了什么", systemImage: "wrench.and.screwdriver")
                        .font(YZTypography.meta)
                        .foregroundStyle(.secondary)
                }
            }
            if !answer.caveats.isEmpty {
                Text(answer.caveats.joined(separator: "；"))
                    .font(YZTypography.meta).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YZSpacing.large)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card))
    }

    /// 证据链节点：账本事实节点**点得开**才回到原始交易（INV-16 ≤3 次点击）；
    /// 点不开的（交易已不在加载窗口内）就如实平铺，不给箭头。
    @ViewBuilder
    private func chainNodeRow(_ node: Evidence) -> some View {
        let original = node.type == .transaction
            ? LedgerTraceLink.transaction(sourceID: node.sourceID, in: model.transactions)
            : nil
        let body = HStack(alignment: .top, spacing: 8) {
            Image(systemName: evidenceSymbol(node.type))
                .font(YZTypography.meta).foregroundStyle(authorityTint(node.authority))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(node.label).font(YZTypography.meta)
                // 副标题只写用户看得懂的东西：此前显示的是 UUID 前缀（A1B2C3D4…）。
                Text(Self.chainNodeDetail(node, original: original))
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            if original != nil {
                Image(systemName: "chevron.right").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        }
        if let original {
            Button { model.detailTransaction = original } label: { body.contentShape(Rectangle()) }
                .buttonStyle(.plain)
        } else {
            body
        }
    }

    /// 证据节点副标题：能对上原始交易的显示商户与日期（人话），否则退回引擎名/账本版本。
    static func chainNodeDetail(_ node: Evidence, original: YuzhangDomain.Transaction?) -> String {
        if let original {
            // label 已经写了类型与金额，这里补上"是哪一天的那笔"。
            return "原始交易 · \(shortDateLabel(original.occurredAt))"
        }
        var parts: [String] = []
        // UUID 形状的 sourceID 对用户没有意义，不显示；引擎名则是有信息量的。
        if !LedgerTraceLink.isUUIDLike(node.sourceID), !node.sourceID.isEmpty {
            parts.append(node.sourceID)
        }
        if let version = node.ledgerVersion { parts.append("账本 v\(version)") }
        parts.append(shortDateLabel(node.observedAt))
        return parts.joined(separator: " · ")
    }

    private func authorityTint(_ authority: TruthAuthority) -> Color {
        switch authority {
        case .ledger: return .green
        case .verifiedDerived: return .teal
        case .authoritativeExternal: return .blue
        case .userConfirmed: return .indigo
        case .observed: return .secondary
        case .modelPrediction: return .orange
        case .aiHypothesis: return .red
        }
    }

    static func toolLabel(_ name: String) -> String {
        switch name {
        case "get_financial_state": return "财务状态"
        case "get_cashflow": return "收支"
        case "get_spending": return "支出结构"
        case "get_goals": return "目标"
        case "get_forecast": return "预测"
        case "get_cash_timeline": return "30 天现金流"
        case "get_profile": return "画像"
        case "calculate_scenario": return "情景推演"
        case "calculate_debt": return "贷款计算"
        case "get_budgets": return "预算"
        default: return name
        }
    }

    private func evidenceSymbol(_ type: EvidenceType) -> String {
        switch type {
        case .transaction: return "list.bullet.rectangle"
        case .economicEvent: return "arrow.left.arrow.right"
        case .financialState: return "chart.pie"
        case .calculation: return "function"
        case .forecast: return "chart.line.uptrend.xyaxis"
        case .externalFact: return "globe"
        case .userStatement: return "person.wave.2"
        case .goal: return "target"
        case .memory: return "brain"
        case .scenarioResult: return "wand.and.stars"
        case .executionEvidence: return "checkmark.circle"
        }
    }

    @ViewBuilder
    private var recentTransactions: some View {
        if !model.transactions.isEmpty {
            VStack(alignment: .leading, spacing: YZSpacing.small) {
                Text("最近交易").font(YZTypography.meta).foregroundStyle(.secondary)
                // 只列有效记录（首页是概览）；被更正的记录在账本页可见并带状态标注
                // 只留 5 笔：明细归账本页（交付清单的首页约定），首页越短越好
                ForEach(model.transactions.filter { $0.financialStatus == .active }.suffix(5).reversed(), id: \.id) { tx in
                    // 行标题与金额文本都共用 TransactionListBuilder：此前首页自己查分类表、
                    // 自己拼金额，于是同一笔账在首页是「¥45」、在全部交易页是「−¥45」。
                    let title = TransactionListBuilder.label(
                        for: tx, categoryNames: model.categoryNameByID, merchantNames: model.merchantNames
                    )
                    Button { model.detailTransaction = tx } label: {
                    HStack(spacing: 10) {
                        // 显示**分类**而不是"支出/收入"：用户反馈"每次支出就只显示支出，
                        // 没有直接分类"——类型是账本的记账口径，分类才是用户认得的语言。
                        CategoryBadge(name: title)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(title).font(YZTypography.meta)
                            Text(DateFormatter.shortString(tx.occurredAt))
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(TransactionListBuilder.amountText(tx))
                            .monospacedDigit()
                            .foregroundStyle(tx.type == .income ? .green : .primary)
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }
                    .frame(minHeight: 44)
                    }
                    .buttonStyle(YZPressable())
                }
                Text("点任意一笔可改金额、分类或删除")
                    .font(YZTypography.micro).foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - AI 可见层（引擎 → 卡片）

    /// 第二层：需要你注意的事。合并「AI 观察」与干预队列（控制塔产物），
    /// 最多 1 条洞察 + 2 条干预；无事可做时明确说出来（Negative Assurance），不留空白。
    /// 待确认队列：逐笔可点开编辑（金额/分类/账户），可逐笔删除，也可一次全确认。
    /// 取代此前的"只显示最后一张确认卡"——那会让多笔草稿无法查看与修改。
    @ViewBuilder
    private var draftQueueSection: some View {
        if !model.pendingDrafts.isEmpty {
            VStack(alignment: .leading, spacing: YZSpacing.small) {
                HStack {
                    Label("待确认 \(model.pendingDrafts.count) 笔", systemImage: "checklist")
                        .font(YZTypography.sectionHeader)
                        .foregroundStyle(Color.accentColor)
                    Spacer()
                    Button("全部确认") { Task { await model.confirmAll() } }
                        .font(YZTypography.meta.weight(.semibold))
                        .frame(minHeight: 44)
                }
                ForEach(model.pendingDrafts) { entry in
                    Button {
                        model.editingDraftID = entry.id
                    } label: {
                        HStack(spacing: 12) {
                            CategoryBadge(name: Self.draftCategoryName(entry.draft, model: model))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.draft.extraction.merchant ?? Self.typeLabel(entry.draft.type))
                                    .font(YZTypography.primary)
                                HStack(spacing: 4) {
                                    if entry.isFromPlan {
                                        Text("计划生成").font(YZTypography.micro.weight(.semibold))
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(Color.orange.opacity(0.16), in: Capsule())
                                            .foregroundStyle(.orange)
                                    } else if let detected = model.detectedRecurrence(for: entry.draft, raw: entry.raw) {
                                        Text(detected.isExplicit ? detected.cadence.summary : "可能重复")
                                            .font(YZTypography.micro.weight(.semibold))
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    Text(Self.draftSubtitle(entry.draft))
                                        .font(YZTypography.meta).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text(YZMoney.format(minor: entry.draft.resolvedAmount?.minorUnits ?? 0))
                                .font(.body.weight(.semibold)).monospacedDigit()
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }
                        .frame(minHeight: 44)
                        .padding(YZSpacing.large)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
                    }
                    .buttonStyle(YZPressable())
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { model.discardDraft(entry.id) } label: {
                            Label("不记这笔", systemImage: "trash")
                        }
                    }
                }
                Text("点任意一笔可改金额或分类；不确认就不会进账本。")
                    .font(YZTypography.meta).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, YZSpacing.large)
            // 记完一笔/小票识别完，这段是"冒出来"的——淡入 + 下滑，而不是突然弹出。
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    /// 列表里显示的名字：**分类优先**，没有分类才退到"支出/收入"。
    /// 用户口中的"这是什么账"指的就是分类。
    static func typeLabel(_ type: TransactionType) -> String {
        switch type {
        case .expense: return "支出"
        case .income: return "收入"
        case .transfer: return "转账"
        case .refund: return "退款"
        }
    }

    /// 分类展示名：优先用用户已改过的 resolvedCategoryID，
    /// 否则回落到 AI 抽取的原始分类文本（extraction 是 let，不回写）。
    static func draftCategoryName(_ draft: TransactionDraft, model: AppModel) -> String {
        if let id = draft.resolvedCategoryID,
           let name = model.categories.first { $0.id == id }?.name {
            return name
        }
        return draft.extraction.category ?? "未分类"
    }

    static func draftSubtitle(_ draft: TransactionDraft) -> String {
        var parts: [String] = []
        if let date = draft.resolvedDate { parts.append(DateFormatter.short.string(from: date)) }
        if let category = draft.extraction.category { parts.append(category) }
        if draft.type == .transfer { parts.append("转账") }
        return parts.isEmpty ? "待确认" : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var attentionSection: some View {
        let briefItems = model.brief?.items ?? []
        let queue = model.workQueue
        VStack(alignment: .leading, spacing: YZSpacing.small) {
            HStack {
                Label("需要你注意", systemImage: "bell.badge")
                    .font(YZTypography.sectionHeader)
                    .foregroundStyle(.orange)
                Spacer()
                Button("本周回顾") { showWeeklyReview = true }
                    .font(YZTypography.meta)
                    .frame(minHeight: 44)
            }
            if briefItems.isEmpty && queue.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: model.hasComparableBaseline ? "checkmark.seal.fill" : "hourglass")
                        .foregroundStyle(model.hasComparableBaseline ? .green : .orange)
                    Text(model.hasComparableBaseline
                         ? "本月节奏在预期内，没有需要你处理的事。"
                         : "账本正在积累中。记满一个完整月后，我就能发现你的异常、趋势和目标偏离。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(YZSpacing.large)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
            } else {
                ForEach(briefItems.prefix(1), id: \.self) { briefCard($0) }
                ForEach(queue.prefix(2)) { item in interventionRow(item) }
            }
        }
        .padding(.horizontal, YZSpacing.large)
    }


    private func briefCard(_ item: BriefItem) -> some View {
        let tint: Color = item.category == .spending ? .orange
            : item.category == .goal ? .red
            : item.category == .forecast ? .indigo
            : .teal
        let symbol: String = item.category == .spending ? "chart.line.uptrend.xyaxis"
            : item.category == .goal ? "target"
            : item.category == .forecast ? "chart.bar.xaxis"
            : "repeat.circle"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text(item.headline).font(.subheadline.weight(.semibold))
                Spacer()
                if item.tier == .primary {
                    Text("重点").font(YZTypography.meta.weight(.semibold))
                        .foregroundStyle(tint)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(tint.opacity(0.13), in: Capsule())
                }
            }
            Text(item.detail).font(YZTypography.meta).foregroundStyle(.secondary)
        }
        .padding(YZSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
    }

    /// 单条干预（控制塔产物）：优先级徽章 + 结果回流（采纳/不用了，用于度量 Intervention Precision）。
    private func interventionRow(_ item: AppModel.WorkItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: item.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(workTint(item.tint).gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.title).font(.subheadline.weight(.medium))
                        Text(item.priority)
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(workTint(item.tint).opacity(0.15), in: Capsule())
                            .foregroundStyle(workTint(item.tint))
                    }
                    Text(item.detail).font(YZTypography.meta).foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack(spacing: 8) {
                Button {
                    Task { await model.respond(to: item, outcome: .acted) }
                } label: {
                    Label("知道了", systemImage: "checkmark").font(YZTypography.meta)
                        .frame(minHeight: 44)   // Apple: 命中区 ≥44pt（视觉可小，命中区不可小）
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .frame(minHeight: 44)
                .tint(workTint(item.tint))
                Button {
                    Task { await model.respond(to: item, outcome: .dismissed) }
                } label: {
                    Label("不用了", systemImage: "xmark").font(YZTypography.meta)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(minHeight: 44)
                Spacer()
            }
        }
        .padding(YZSpacing.large)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
    }


    private func workTint(_ name: String) -> Color {
        switch name {
        case "red": return .red
        case "orange": return .orange
        case "indigo": return .indigo
        default: return .teal
        }
    }

    /// 第四层：趋势与目标。预测与目标是同一类「往后看」的信息，合并为一张卡。
    @ViewBuilder
    private var trendAndGoalsSection: some View {
        VStack(alignment: .leading, spacing: YZSpacing.small) {
            HStack {
                Label("趋势与目标", systemImage: "chart.line.flattrend.xyaxis")
                    .font(YZTypography.sectionHeader)
                    .foregroundStyle(.indigo)
                Spacer()
                Button {
                    goalInput = ""
                    showGoalCreator = true
                } label: {
                    Label("用一句话建目标", systemImage: "plus.circle.fill")
                        .font(YZTypography.meta)
                        .frame(minHeight: 44)
                }
            }

            // 门控 2/3：趋势预测需要模型 → Pro（免费用户看到一张说明卡，而不是空白）
            if !model.allows(.advancedAnalysis) {
                ProLockedCard(feature: .advancedAnalysis)
            } else if let forecast = model.forecast {
                let flow = model.cashflow(for: .month)
                let projectedNet = flow.incomeMinor - forecast.p50Minor
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("约 " + YZMoney.format(minor: forecast.p50Minor, approximate: true))
                            .font(.title3.weight(.semibold)).monospacedDigit()
                        Text("本月预计支出").font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                    // 区间可信度门槛：p10 过低（数据稀疏、波动过大）时只报 P50，不展示荒诞区间
                    if forecast.p10Minor >= forecast.p50Minor * 2 / 5 {
                        Text("区间 " + YZMoney.format(minor: forecast.p10Minor, approximate: true)
                             + "–" + YZMoney.format(minor: forecast.p90Minor, approximate: true)
                             + " · 预计结余 约 " + YZMoney.format(minor: projectedNet, approximate: true))
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    } else {
                        Text("预计结余 约 " + YZMoney.format(minor: projectedNet, approximate: true)
                             + " · 记账天数越多，区间越准")
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                }
                .padding(YZSpacing.large)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
            } else if !model.transactions.isEmpty {
                Text("再记几天账，我就能预测这个月的支出和结余。")
                    .font(YZTypography.meta).foregroundStyle(.secondary)
                    .padding(.horizontal, 2)
            }

            if model.goalProgress.isEmpty {
                Text("还没有目标。试试输入「存 3 万旅行基金」。")
                    .font(YZTypography.meta).foregroundStyle(.secondary)
                    .padding(YZSpacing.large)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
            } else {
                ForEach(model.goalProgress, id: \.goal.id) { entry in
                    Button {
                        editingGoal = entry.goal
                        goalNameInput = entry.goal.name
                        goalAmountInput = String(entry.goal.targetMinor / 100)
                        goalDeadlineInput = entry.goal.deadline
                    } label: {
                        goalCard(entry.goal, entry.progress)
                    }
                    .buttonStyle(YZPressable())
                    .contextMenu {
                        Button(role: .destructive) {
                            Task { await model.deleteGoal(entry.goal) }
                        } label: { Label("删除目标", systemImage: "trash") }
                    }
                }
            }
        }
        .padding(.horizontal, YZSpacing.large)
    }

    /// 30 天现金流轨迹曲线（嵌入财务状态卡内，避免两张卡各占半屏）。
    /// 曲线比孤立数字更能说明「中途会不会击穿」。纯只读推演（INV-06）。
    /// 可交互：长按拖动查看任意一天的预计余额（数据"能摸"，是发现感的一部分）。
    @State private var scrubbedDate: Date?
    @State private var receiptPickerItem: PhotosPickerItem?
    @ViewBuilder
    private var cashFlowChart: some View {
        if let timeline = model.cashTimeline, timeline.points.count > 1 {
            let minimum = timeline.minimum
            let buffer = timeline.bufferMinor
            VStack(alignment: .leading, spacing: 10) {
                Divider()
                HStack {
                    Label("30 天现金流", systemImage: "chart.xyaxis.line")
                        .font(YZTypography.sectionHeader)
                        .foregroundStyle(.indigo)
                        .popoverTip(ChartScrubTip())
                    Spacer()
                    if let breach = timeline.breachDate {
                        Label("预计 " + Self.shortDateLabel(breach) + " 触底", systemImage: "exclamationmark.triangle.fill")
                            .font(YZTypography.meta.weight(.semibold)).foregroundStyle(.orange)
                    } else {
                        Label("不会击穿底线", systemImage: "checkmark.shield.fill")
                            .font(YZTypography.meta).foregroundStyle(.green)
                    }
                }
                Chart {
                    ForEach(timeline.points, id: \.date) { point in
                        AreaMark(
                            x: .value("日期", point.date),
                            y: .value("余额", Double(point.balanceMinor) / 100)
                        )
                        .foregroundStyle(
                            LinearGradient(
                                colors: [.indigo.opacity(0.28), .indigo.opacity(0.02)],
                                startPoint: .top, endPoint: .bottom
                            )
                        )
                        LineMark(
                            x: .value("日期", point.date),
                            y: .value("余额", Double(point.balanceMinor) / 100)
                        )
                        .foregroundStyle(.indigo)
                        .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    }
                    RuleMark(y: .value("零线", 0))
                        .foregroundStyle(.red.opacity(0.45))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    if let buffer {
                        RuleMark(y: .value("安全底线", Double(buffer) / 100))
                            .foregroundStyle(.orange.opacity(0.7))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 3]))
                            .annotation(position: .top, alignment: .leading) {
                                Text("安全底线").font(YZTypography.micro).foregroundStyle(.orange)
                            }
                    }
                    PointMark(
                        x: .value("最低点日期", minimum.date),
                        y: .value("最低点", Double(minimum.balanceMinor) / 100)
                    )
                    .foregroundStyle(minimum.balanceMinor < 0 ? .red : .indigo)
                    .symbolSize(38)

                    if let scrubbed = scrubbedPoint(in: timeline) {
                        RuleMark(x: .value("选中", scrubbed.date))
                            .foregroundStyle(.secondary.opacity(0.5))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                        PointMark(
                            x: .value("选中日", scrubbed.date),
                            y: .value("余额", Double(scrubbed.balanceMinor) / 100)
                        )
                        .foregroundStyle(Color.accentColor)
                        .symbolSize(60)
                        .annotation(position: .top, spacing: 4) {
                            VStack(spacing: 1) {
                                Text(Self.shortDateLabel(scrubbed.date)).font(YZTypography.meta).foregroundStyle(.secondary)
                                Text(YZMoney.format(minor: scrubbed.balanceMinor))
                                    .font(.caption.weight(.semibold)).monospacedDigit()
                            }
                        }
                    }
                }
                .chartXSelection(value: $scrubbedDate)
                .sensoryFeedback(.selection, trigger: scrubbedPoint(in: timeline)?.date)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("30 天现金流轨迹")
                .accessibilityValue(
                    "最低 \(YZMoney.format(minor: minimum.balanceMinor))，"
                    + (timeline.breachDate.map { "预计 \(Self.shortDateLabel($0)) 触底" } ?? "不会击穿安全底线")
                )
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine().foregroundStyle(.secondary.opacity(0.12))
                        AxisValueLabel {
                            if let yuan = value.as(Double.self) {
                                Text(YZMoney.compactYuan(yuan)).font(YZTypography.micro)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: 10)) { value in
                        AxisGridLine().foregroundStyle(.secondary.opacity(0.10))
                        AxisValueLabel(format: .dateTime.month(.defaultDigits).day())
                            .font(.system(size: 11))
                    }
                }
                .frame(height: 132)

                HStack(spacing: 12) {
                    Label("最低 " + YZMoney.format(minor: minimum.balanceMinor),
                          systemImage: "arrow.down.to.line")
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                    Text(Self.shortDateLabel(minimum.date)).font(YZTypography.meta).foregroundStyle(.tertiary)
                    Spacer()
                    if let buffer {
                        Text("按 " + YZMoney.format(minor: buffer) + " 底线推演")
                            .font(YZTypography.meta).foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    static func shortDateLabel(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f.string(from: date)
    }

    private func shortDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f.string(from: date)
    }

    /// 财务状态仪表盘：净值 / 流动性覆盖 / 负债 + 健康度分级（全部 Ledger 派生）。
    @ViewBuilder
    private var financialStateCard: some View {
        if let sheet = model.sheet {
            let savings = model.savings()
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("财务状态", systemImage: "gauge.with.dots.needle.33percent")
                        .font(YZTypography.sectionHeader)
                        .foregroundStyle(.teal)
                    Spacer()
                    Text(sheet.health.level.rawValue)
                        .font(YZTypography.meta.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(healthTint(sheet.health.level).opacity(0.16), in: Capsule())
                        .foregroundStyle(healthTint(sheet.health.level))
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(YZMoney.format(minor: sheet.netWorthMinor))
                        .font(.title2.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(sheet.netWorthMinor < 0 ? .red : .primary)
                    Text("净值").font(YZTypography.meta).foregroundStyle(.secondary)
                }
                HStack(spacing: 0) {
                    stateMetric("流动性", sheet.liquidityDays.map { "\($0) 天" })
                    // 负债是账本事实（与同一行的净值同类），用**精确值**：
                    // 此前取近似（四舍五入到百位），于是卡上同时出现「净值 -¥169.10」和「负债 约 ¥200」，
                    // 用户没法把两个数对上——同一件事两种精度比不精确更糟。
                    stateMetric("负债", sheet.totalLiabilitiesMinor > 0 ? YZMoney.format(minor: sheet.totalLiabilitiesMinor) : "无")
                    stateMetric("本月储蓄", savings.ratePercent.map { String(format: "%.0f%%", $0) })
                }
                if let reason = sheet.health.reasons.first {
                    Text(reason).font(YZTypography.meta).foregroundStyle(.secondary)
                }
                cashFlowChart
                if model.netWorthHistory.count > 1 {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Label("净值走势（近 12 周）", systemImage: "chart.line.uptrend.xyaxis")
                            .font(YZTypography.sectionHeader)
                            .foregroundStyle(.teal)
                        Chart(model.netWorthHistory, id: \.date) { point in
                            LineMark(
                                x: .value("周", point.date),
                                y: .value("净值", Double(point.netWorthMinor) / 100)
                            )
                            .foregroundStyle(.teal)
                            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                            AreaMark(
                                x: .value("周", point.date),
                                y: .value("净值", Double(point.netWorthMinor) / 100)
                            )
                            .foregroundStyle(
                                LinearGradient(colors: [.teal.opacity(0.2), .teal.opacity(0.02)],
                                               startPoint: .top, endPoint: .bottom)
                            )
                        }
                        .chartYAxis {
                            AxisMarks(position: .leading) { value in
                                AxisGridLine().foregroundStyle(.secondary.opacity(0.12))
                                AxisValueLabel {
                                    if let yuan = value.as(Double.self) {
                                        Text(YZMoney.compactYuan(yuan)).font(YZTypography.micro)
                                    }
                                }
                            }
                        }
                        .chartXAxis {
                            AxisMarks(values: .automatic(desiredCount: 3)) { value in
                                AxisValueLabel {
                                    if let date = value.as(Date.self) {
                                        Text("\(Calendar.current.component(.month, from: date))月")
                                            .font(.system(size: 11))
                                    }
                                }
                            }
                        }
                        .frame(height: 96)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("净值走势，近 12 周")
                        .accessibilityValue({
                            let first = model.netWorthHistory.first?.netWorthMinor ?? 0
                            let last = model.netWorthHistory.last?.netWorthMinor ?? 0
                            let delta = last - first
                            let trend = delta >= 0 ? "增加" : "减少"
                            return "从 \(YZMoney.format(minor: first)) 到 \(YZMoney.format(minor: last))，\(trend) \(YZMoney.format(minor: abs(delta)))"
                        }())
                    }
                }
            }
            .padding(YZSpacing.large)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
            .padding(.horizontal, YZSpacing.large)
        }
    }

    /// 选中日期 → 曲线上最近的现金流点（长按拖动时用）。
    private func scrubbedPoint(in timeline: CashFlowTimeline) -> CashFlowPoint? {
        guard let target = scrubbedDate else { return nil }
        return timeline.points.min {
            abs($0.date.timeIntervalSince(target)) < abs($1.date.timeIntervalSince(target))
        }
    }

    private func stateMetric(_ title: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(YZTypography.meta).foregroundStyle(.tertiary)
            Text(value ?? "积累中")
                .font(.subheadline.weight(.semibold)).monospacedDigit()
                .foregroundStyle(value == nil ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func healthTint(_ level: FinancialHealth.Level) -> Color {
        switch level {
        case .strong: return .green
        case .healthy: return .teal
        case .attention: return .orange
        case .atRisk: return .red
        case .unknownLevel: return .secondary
        }
    }

    private func goalCard(_ goal: GoalDefinition, _ progress: GoalProgress) -> some View {
        let (label, tint): (String, Color) = {
            switch progress.status {
            case .onTrack: return ("正常", .green)
            case .atRisk: return ("有风险", .orange)
            case .offTrack: return ("落后", .red)
            case .achieved: return ("已达成", .teal)
            case .insufficientData: return ("观察中", .gray)
            case .overdue: return ("已过期", .gray)
            }
        }()
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(goal.name).font(.subheadline.weight(.semibold))
                Spacer()
                Text(label).font(YZTypography.meta.weight(.semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(tint.opacity(0.13), in: Capsule())
            }
            ProgressView(value: min(progress.percent, 100), total: 100)
                .tint(tint)
            HStack {
                Text("已存 " + YZMoney.format(minor: progress.savedMinor))
                Spacer()
                Text("目标 " + YZMoney.format(minor: goal.targetMinor))
            }
            .font(YZTypography.meta).foregroundStyle(.secondary)
            if let monthly = progress.requiredMonthlyMinor, monthly > 0 {
                Text("每月需存约 " + YZMoney.format(minor: monthly, approximate: true))
                    .font(YZTypography.meta).foregroundStyle(.tertiary)
            }
            if let plan = model.goalPlans[goal.id], let projected = plan.projectedCompletion {
                Text("按当前速度预计 " + DateFormatter.monthDay.string(from: projected) + " 完成（\(plan.milestones.filter(\.achieved).count)/\(plan.milestones.count) 里程碑）")
                    .font(YZTypography.meta).foregroundStyle(.tertiary)
            }
        }
        .padding(YZSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
    }

    private func hideKeyboardIfPossible() {}

    static func typeSymbol(_ type: TransactionType) -> String {
        switch type {
        case .expense: return "arrow.up.right"
        case .income: return "arrow.down.left"
        case .transfer: return "arrow.left.arrow.right"
        case .refund: return "arrow.uturn.left"
        }
    }

    static func typeTint(_ type: TransactionType) -> Color {
        switch type {
        case .expense: return .teal
        case .income: return .green
        case .transfer: return .blue
        case .refund: return .orange
        }
    }
}

extension DateFormatter {
    static let monthDay: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M月d日"
        return f
    }()

    static let short: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        return f
    }()
    static func shortString(_ date: Date) -> String { short.string(from: date) }
}

/// 只在启用时挂载 TipKit 提示。
///
/// 为什么需要：引导页是盖在首页之上的 sheet，而提示气泡锚定在**下层的首页视图**上——
/// 结果引导还没结束，气泡就从下层穿透上来（截图里抓到的真实问题）。
/// 引导期间不该有任何引导气泡。
extension View {
    @ViewBuilder
    func tipIfEnabled<T: Tip>(_ enabled: Bool, _ tip: T) -> some View {
        if enabled {
            self.popoverTip(tip)
        } else {
            self
        }
    }
}
