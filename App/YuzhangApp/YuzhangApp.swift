import SwiftUI
import CryptoKit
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
        // 通知点击深链：点周报通知 → 落到账本 Tab（周报区块在那里）。
        // 发布在 init：body 的 .onReceive 订阅它。
        UNUserNotificationCenter.current().delegate = NotificationTapBridge.shared
        // TipKit：渐进引导（每条 tip 默认只显示一次；用户看过即消失，不骚扰）
        try? Tips.configure([
            .displayFrequency(.immediate),
            .datastoreLocation(.applicationDefault),
        ])
        // 后台刷新必须在启动早期注册（晚于 didFinishLaunching 会静默失效）。
        // 同时排下一次：用户装完就锁屏，也能在第二天早上拿到洞察。
        BackgroundRefresh.register()
        BackgroundRefresh.scheduleNext()
        // QA/截图：隐藏全部引导气泡（TipKit 官方测试接口），避免遮挡被截内容
        #if DEBUG
        if DebugFlags.bool("yuzhang.debugHideTips") {
            Tips.hideAllTipsForTesting()
        }
        // UI 测试：把"会跨用例残留的本地状态"清掉（例如教育课已读），
        // 否则测试顺序会改变结果（已读后推荐为空 → 后跑的用例找不到「学一点」）。
        if DebugFlags.bool("yuzhang.debugResetLocalState") {
            UserDefaults.standard.removeObject(forKey: "yuzhang.education.read.v1")
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .task { await model.bootstrap() }
        }
    }
}

/// 与主线程隔离无关的常量（`nonisolated` 的方法也要能读它们）。
enum AppSecrets {
    static let legacyCloudAPIKey = "yuzhang.cloudAI.key"
}

/// 数据目录（**测试可覆盖**）。
///
/// 为什么要单独一个类型：`AppModel` 是 `@MainActor`，而 Swift 6 不允许
/// `@MainActor` 类型里再标 `nonisolated` 成员（实测报
/// "multiple actor-isolation attributes"）；而数据目录既要在主线程的 bootstrap 里用、
/// 又要在测试的非隔离上下文里设。放在非隔离类型里两边都能用。
///
/// 为什么需要它：此前数据库路径写死在 `Documents`，
/// 于是**没有任何办法在测试里构造真实的 `AppModel`** ——
/// 交互层的编排只能靠真机手测，而用户实测已撞出两个缺陷（点了没反应、不能改日期）。
enum AppDataDirectory {
    static let overrideKey = "yuzhang.debug.dataDirectory"

    /// 测试注入临时目录（传 nil 恢复默认）。
    ///
    /// **只在 Debug 构建里生效**：它能让账本落到任意路径，属于"发布包里不该存在的
    /// 隐藏能力"（2.3.1）。Debug 下 XCTest 需要它构造真实 AppModel，因此保留。
    static func setOverride(_ url: URL?) {
        #if DEBUG
        if let url {
            UserDefaults.standard.set(url.path, forKey: overrideKey)
        } else {
            UserDefaults.standard.removeObject(forKey: overrideKey)
        }
        #endif
    }

    /// 生产是 Documents；测试可覆盖（同样仅 Debug —— 读也走 DebugFlags，Release 恒 nil）。
    static var url: URL {
        if let path = DebugFlags.string(overrideKey) {
            return URL(fileURLWithPath: path)
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
}

@Observable
@MainActor
final class AppModel: RecordOrchestrationHost {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone.current
        return c
    }()
    private var store: LedgerStore?
    /// **仅供 @testable 测试**拿到账本连接做故障注入（例如重命名表来模拟读取失败）。
    /// 生产代码不要调用：它绕过了 AppModel 的编排与状态机。
    func ledgerStoreForTesting() -> LedgerStore? { store }
    private var api: FinancialAPI?
    private var pipeline: RecordPipeline?
    /// 提醒调度端口（ActionKernel 的真实执行器；此前被创建后丢弃）
    private(set) var reminders: UserNotificationReminderPort?
    private let clock = SystemClock()
    private let timeZone = TimeZone.current
    /// 展示用同一时区（单一来源）：子界面（我的页等）不能各自取 `.current`——
    /// 那会让"同一件事在账本页和我的页显示成不同日期"（同类漂移已修过多次）。
    var displayTimeZone: TimeZone { timeZone }

    // 云端 AI 设置（「不冻结」层：Provider 可换；Key 存 UserDefaults 属骨架级，正式版迁移 Keychain）
    var cloudAIEnabled: Bool = UserDefaults.standard.bool(forKey: "yuzhang.cloudAI.enabled")
    /// 密钥存取：Keychain 优先，并做一次性搬迁（旧版本存在 UserDefaults 里）。
    nonisolated static let secrets: any SecretStoring = KeychainSecretStore()
    /// 历史遗留的明文 Key 名。
    ///
    /// **转发到文件层的非隔离常量**：`loadCloudAPIKey()` 是刻意 `nonisolated` 的
    /// （启动时可能从后台调用），而 `@MainActor` 类型里的静态常量也是主线程隔离的，
    /// 于是它读不到（实测编译报错）。常量本身没有隔离需求，放在文件层最合适。
    static let legacyCloudKeyDefaultsKey = AppSecrets.legacyCloudAPIKey

    var cloudAPIKey: String = AppModel.loadCloudAPIKey()
    var cloudBaseURL: String = UserDefaults.standard.string(forKey: "yuzhang.cloudAI.baseURL") ?? "https://api.deepseek.com/v1"
    var cloudModel: String = UserDefaults.standard.string(forKey: "yuzhang.cloudAI.model") ?? "deepseek-chat"

    /// 智能归类开关（**不受 Pro 门控**）。
    ///
    /// 为什么与 `cloudAIEnabled` 分开：归类是记账体验的一部分（核心记账永久免费），
    /// 问答/深度分析才是 Pro。此前两者共用一个开关，而那个开关对免费用户是禁用的——
    /// 结果就是"装完 App，AI 一次都不会被调用"。这里给归类一条独立的、免费的通路。
    var smartCategorizationEnabled: Bool = SmartCategorizationGate.isEnabled(
        hasStoredKey: !AppModel.loadCloudAPIKey().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    )

    // 三层服务（路线 A）：默认 ownKey 保持老用户行为不变；转发层要过同意门才可能出网。
    var cloudTier: CloudAIServiceTier = CloudAIServiceTier(
        rawValue: UserDefaults.standard.string(forKey: "yuzhang.cloudAI.tier") ?? ""
    ) ?? .ownKey
    var relayToken: String = AppModel.secrets.read("yuzhang.relay.token") ?? ""

    var relayConsent: RelayConsent? {
        guard let data = UserDefaults.standard.data(forKey: "yuzhang.relay.consent"),
              let decoded = try? JSONDecoder().decode(RelayConsent.self, from: data) else { return nil }
        return decoded
    }
    var relayConsentGranted: Bool { CloudAIService.canUseRelay(relayConsent) }

    @MainActor
    func grantRelayConsent() {
        let consent = RelayConsent(granted: true, consentVersion: CloudAIService.relayConsentVersion, date: Date())
        if let data = try? JSONEncoder().encode(consent) {
            UserDefaults.standard.set(data, forKey: "yuzhang.relay.consent")
        }
    }
    @MainActor
    func revokeRelayConsent() {
        UserDefaults.standard.removeObject(forKey: "yuzhang.relay.consent")
    }

    // 云端小票识别（百度 OCR）：**默认关闭**。
    // 它与云端 AI 是两件不同的事：开启后**小票图片本身会离开设备**，
    // 而产品默认承诺是"数据只存本机、图片不上传"，所以必须是用户显式打开的可选项。
    var cloudOCREnabled: Bool = UserDefaults.standard.bool(forKey: "yuzhang.cloudOCR.enabled")
    /// 是否把账目摘要写进系统搜索（Spotlight）。
    ///
    /// 为什么需要这个开关：索引里含**商户、金额、分类、备注**——它们会出现在锁屏搜索里。
    /// 这是"数据只存本机"与"会用起来很方便"之间的一个真实取舍，必须让用户自己选，
    /// 而不是替他决定（App 内原先对此**零告知**）。
    var spotlightIndexingEnabled: Bool = (UserDefaults.standard.object(forKey: "yuzhang.spotlight.enabled") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(spotlightIndexingEnabled, forKey: "yuzhang.spotlight.enabled")
            Task { [weak self] in
                guard let self else { return }
                if self.spotlightIndexingEnabled {
                    await self.refresh()
                } else {
                    // 关掉就必须**真的删掉**已写入索引——否则"关了还在"比不做更糟。
                    await SpotlightIndex.clear()
                }
            }
        }
    }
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
    /// 身份标签清单（"我""儿子""女儿"…）。空 = 用户还没用过标签，**完全正常**。
    private(set) var beneficiaryTags: [BeneficiaryTag] = []
    var askInput: String = ""
    /// Ask 正在等答案。存在的理由：一次问答最长要等 12 秒（AgentRuntime 租期），
    /// 而这期间输入框已被清空——**屏幕上没有任何东西表明它在干活**，
    /// 用户只会以为按钮坏了、然后反复点。这是"没有加载态"最典型的伤害。
    private(set) var askInFlight = false
    enum AskResult {
        case analysis(FinancialAnswer)
        case decision(DecisionAnswer)
        case scenario(ScenarioResult, ScenarioQuestion)
    }
    private(set) var lastAskResult: AskResult?

    /// 一轮问答（对话历史：Ask 是对话，不是一次性查询）。
    ///
    /// **解释层状态必须挂在每一轮上**，不能放全局：`askHistory` 会把所有轮次都渲染出来，
    /// 而解释是"这一轮"的属性。此前用 `lastExplanation` / `lastAgentDegradedReason` 这类全局量，
    /// 导致**再问一次会把旧卡片的解释和降级提示改成最新一次的内容**——
    /// 用户回头看一眼上一轮，读到的是这一轮的措辞，这是最伤信任的一类错。
    struct AskExchange: Identifiable {
        let id = UUID()
        let question: String
        let result: AskResult
        let grounded: GroundedAnswer?
        let at: Date
        /// 这一轮的 AI 措辞（nil = 用确定性 headline）。
        var explanation: String?
        /// 方案式建议（V4）：省钱类问题的 A/B/C 选项（确定性引擎算出）。
        var reductionOptions: [ReductionOption] = []
        /// 云端给出的一句话理由。
        var categoryReason: String?
        var explanationIsAI = false
        /// 这一轮 Agent 实际调用的只读工具名（让「AI 在做什么」看得见）。
        var agentTools: [String] = []
        /// 这一轮的 Agentic 降级原因（nil = 正常）。
        var degradedReason: String?
        /// 这一轮还在等云端解释（UI 显示进度，避免"看起来没反应"）。
        var isPending = false
        /// 证据链给出的限定说明（有主张未被支持时非 nil，必须展示——C-12）。
        var qualification: String?
        /// 这一轮的 Agent 运行 ID（与 ai_runs.agent_run_id 对应，可追溯模型调用）。
        var agentRunID: UUID?
        /// 这一轮工具拿到的**明细**（折叠区里可展开看输出，不只是工具名）。
        var agentToolDetails: [AgentToolDetail] = []
        /// 这一轮实际用到的模型（来自 ai_runs，按运行 ID 关联）。
        var agentModels: [String] = []
    }
    private(set) var askHistory: [AskExchange] = []

    /// **上次回答的证据（来自持久化留痕）**：Ask 页打开时回读，
    /// 让"昨天那个数怎么算的"在重启后仍能展开看（不只活到本次会话）。
    private(set) var lastRunEvidence: AgentRunEvidence?

    /// 更早的几次运行（Ask 空态里可浏览"前几天那个数怎么来的"）。
    private(set) var recentRunEvidence: [AgentRunEvidence] = []

    /// 已回读证据对应的运行 ID（缓存键：同一个 run 不必反复查库）。
    private var loadedEvidenceRunID: UUID?

    /// 回读最近 N 次运行的证据（Ask 空态的历史浏览）。
    ///
    /// 每轮要读"运行 + 工具结果 + 模型调用"三次，5 条就是 15 次小查询——
    /// 所以也按**最新运行 ID** 缓存：没新运行就直接返回。
    @MainActor
    func loadRecentRunEvidence(limit: Int = 5) async {
        guard let store else { return }
        do {
            guard let latestID = try await store.latestAgentRunID() else {
                recentRunEvidence = []
                return
            }
            if latestID == recentRunEvidenceLoadedID, !recentRunEvidence.isEmpty { return }
            let runs = try await store.fetchAgentRuns(limit: limit)
            var evidences: [AgentRunEvidence] = []
            for run in runs {
                let tools = try await store.fetchAgentToolResults(runID: run.id)
                let models = try await store.fetchAIRuns(agentRunID: run.id).map(\.model)
                evidences.append(AgentRunEvidence.make(
                    run: run, tools: tools, models: Array(Set(models)).sorted()
                ))
            }
            recentRunEvidence = evidences
            recentRunEvidenceLoadedID = latestID
        } catch {
            YuzhangLog.warning("回读历史 Agent 证据失败：\(error)")
        }
    }

    private var recentRunEvidenceLoadedID: UUID?

    /// 回读最近一次 Agent 运行的证据。失败不打扰用户（只是没有这块信息）。
    @MainActor
    func loadLastRunEvidence() async {
        guard let store else { return }
        do {
            // **先查便宜的 ID**：进 Ask 页会反复调用，没必要每次都读明细/模型调用。
            guard let latestID = try await store.latestAgentRunID() else {
                lastRunEvidence = nil
                loadedEvidenceRunID = nil
                return
            }
            if latestID == loadedEvidenceRunID, lastRunEvidence != nil { return }
            guard let run = try await store.fetchAgentRuns(limit: 1).first else {
                lastRunEvidence = nil
                return
            }
            let tools = try await store.fetchAgentToolResults(runID: run.id)
            let models = try await store.fetchAIRuns(agentRunID: run.id).map(\.model)
            lastRunEvidence = AgentRunEvidence.make(
                run: run, tools: tools, models: Array(Set(models)).sorted()
            )
            loadedEvidenceRunID = run.id
        } catch {
            YuzhangLog.warning("回读 Agent 证据失败：\(error)")
        }
    }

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
    /// 账本打不开时的**类型化原因**（用于给出一句能行动的话）。
    private(set) var bootstrapFailure: LedgerOpenFailureKind?
    private(set) var ledgerVersion: Int64 = 0
    /// 首次数据读取是否完成。
    /// 用途：数据还没读出来时列表不能显示成"空"——那会让用户以为账户/账目没了。
    private(set) var didCompleteFirstRefresh = false
    /// 导出产物（文件 URL）。分享**文件**而不是字符串：字符串在分享面板里只能复制文本，
    /// 存不成 .csv，也打不开 Numbers/Excel。
    var exportFileURL: URL?
    var importMessage: String?
    /// 导入记录（最近 5 次）。此前 `import_batches` 只写不读——
    /// 注释承诺"用户之后能查到上次导入了多少"，但没有任何界面消费它（兑现见我的页）。
    private(set) var importHistory: [ImportBatch] = []
    private(set) var recentAIRuns: [AIRun] = []
    /// 决策透明页的三份留档（A3）：控制塔"为什么选这条 / 静默了什么 / 我回了什么"。
    /// 此前这些行只写不读——审计链断在存储层，用户无从回看。
    private(set) var recentEpisodes: [EpisodeRecord] = []
    private(set) var recentPriorityDecisions: [PriorityDecisionRow] = []
    private(set) var recentInterventions: [InterventionRecord] = []

    /// `fetchPriorityDecisions` 的返回是裸元组（不可 Sendable、不便在视图里传），
    /// 这里换成具名 struct，与其余两类记录同构。
    struct PriorityDecisionRow: Identifiable, Hashable, Sendable {
        let id: String
        let episodeKey: String
        let rank: Int
        let score: Double
        let competing: Int
        let reason: String
        let at: Date
    }

    func loadDecisionTransparency() async {
        guard let store else { return }
        recentEpisodes = await readLedger("事件记录", fallback: []) { try await store.fetchEpisodes(limit: 50) }
        let decisions = await readLedger("优先级决策", fallback: []) { try await store.fetchPriorityDecisions(limit: 50) }
        recentPriorityDecisions = decisions.map {
            PriorityDecisionRow(id: $0.candidateID, episodeKey: $0.episodeKey, rank: $0.rank,
                                score: $0.score, competing: $0.competing, reason: $0.reason, at: $0.at)
        }
        recentInterventions = await readLedger("干预记录", fallback: []) { try await store.fetchInterventions(limit: 50) }
    }

    /// 采纳率（口径与 `LedgerStore.interventionPrecision` 一致）：
    /// 分母只算**你明确回过话**的，没回话的不计入——否则"没理它"会被算成"不采纳"。
    var interventionPrecisionText: String {
        let resolved = recentInterventions.filter { $0.outcome != nil }
        guard !resolved.isEmpty else { return "—" }
        let good = resolved.filter { $0.outcome == "acted" || $0.outcome == "explicitlyHelpful" }
        return String(format: "%.0f%%", Double(good.count) / Double(resolved.count) * 100)
    }
    private(set) var onboardingDone: Bool = {
        // QA/UI 测试：引导是异步 sheet，自动化里点引导容易被时序坑掉（docs/40 B11）。
        // Debug 构建可用该开关直接标记"已完成"；Release 构建里 DebugFlags 恒为 false。
        if DebugFlags.bool("yuzhang.debugSkipOnboarding") { return true }
        return UserDefaults.standard.bool(forKey: "yuzhang.onboarding.done")
    }()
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
    private(set) var needsPrivacyNotice: Bool = DebugFlags.bool("yuzhang.debugSkipLegalNotice")
        ? false
        : LegalConsent.needsNotice(
        acceptedVersion: UserDefaults.standard.string(forKey: LegalConsent.acceptedPolicyVersionKey)
    )

    func completeOnboarding(cashYuanText: String = "") async {
        UserDefaults.standard.set(true, forKey: "yuzhang.onboarding.done")
        onboardingDone = true
        // **期初余额**（用户实测：首屏可放心使用永远 0）——
        // 新用户没有收入记录，现金账户余额=0，Safe-to-Spend 无可避免地是 0。
        // 引导时问一句"现在现金有多少"，它立刻就活了。
        let trimmed = cashYuanText.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)
        // 空/非数字 = 用户选择跳过（合法路径，不是失败）
        guard let yuan = Double(trimmed), yuan > 0,
              let minor = YuanConversion.minorUnits(fromYuan: yuan) else { return }
        guard let store = readyStore() else {
            notice("存储未就绪，期初余额没设上。可在账本页「校准」补。", isError: true)
            return
        }
        do {
            let accounts = try await store.fetchAccounts()
            guard let cash = accounts.first(where: { $0.isDefault }) ?? accounts.first else {
                notice("还没有账户，期初余额没处设。可在「我的」先建一个现金账户。", isError: true)
                return
            }
            guard cash.type == .cash || cash.type == .eWallet else {
                notice("期初余额只对现金/电子钱包类账户生效（\(cash.name) 是其它类型）。", isError: true)
                return
            }
            try await store.setInitialBalance(accountID: cash.id, minor: minor)
            await refresh()
        } catch {
            notice("期初余额没设上（不影响其它功能）：\(ErrorCopy.message(for: error))", isError: true)
        }
    }

    /// 同步系统通知权限状态（进入「我的」页时调用）。
    @MainActor
    func refreshNotificationPermission() async {
        notificationPermissionDenied = await UserNotificationReminderPort().notificationAuthorizationDenied()
    }

    /// 每周摘要开关（用户可开可关）。此前只有 onboarding 那一个"开启"写入点，
    /// 用户一旦开了就再也关不掉——通知这种打扰型设置不能只能开不能关。
    @MainActor
    /// 把每周摘要的**正文**刷新成"当下仍然成立的事实"。
    ///
    /// 为什么需要：本地通知的内容在排程时就固定了。不刷新的话，
    /// 开启了周报的用户每周收到的永远是那句"打开看看这周的钱去了哪"——
    /// 一个自称财务助理的 App，通知里一个具体信息都没有。
    ///
    /// 只在**内容变了**时才重排（用同一个固定标识符 → 覆盖，不叠加）。
    private func refreshWeeklySummaryContentIfNeeded() async {
        guard weeklyPushEnabled else { return }
        let content = WeeklySummaryContent.compose(from: proactiveNudges)
        let key = "yuzhang.weeklyPush.lastBody"
        guard WeeklySummaryContent.shouldReschedule(
            previous: UserDefaults.standard.string(forKey: key), next: content.body
        ) else { return }
        do {
            try await UserNotificationReminderPort().scheduleWeekySummary(body: content.body)
            UserDefaults.standard.set(content.body, forKey: key)
        } catch {
            // 权限被拒等：**不打扰用户**（开关本身已如实反映状态），也保留旧内容
            return
        }
    }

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
        do {
            try await port.scheduleWeekySummary()
            UserDefaults.standard.set(true, forKey: "yuzhang.weeklyPush.enabled")
            weeklyPushEnabled = true
            // **立即补发一条**：调度在周日 20:00，中途打开要等一周才响第一声——
            // 用户实测"推送的周报通知从未生效，点进来什么也没有"。
            // 立刻给一条本周摘要（时间触发的那条仍然照常在每周日）。
            await refreshWeeklySummaryContentIfNeeded()
            let body = WeeklySummaryContent.compose(from: proactiveNudges)
            _ = try await port.schedule(title: body.body, at: Date().addingTimeInterval(3))
            notice("已开启每周摘要（下周日起每周日 20:00），刚才已给你推了一条本周概览")
        } catch NotificationPermissionError.denied {
            notice("通知权限被拒了。去 系统设置 → 语账 → 通知 打开后再试。", isError: true)
        } catch {
            notice("开启每周摘要失败：\(ErrorCopy.message(for: error))", isError: true)
        }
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
        guard let store = readyStore() else { return }
        let report: LedgerStore.CategoryDeletionReport
        do { report = try await store.deleteCategory(category.id) }
        catch { notice("删除分类失败：\(ErrorCopy.message(for: error))", isError: true); return }
        // 连带清理要**说出来**：用户会关心"我那笔预算去哪了"
        var message = "已删除「\(category.name)」"
        if report.transactionsMoved > 0 { message += "，\(report.transactionsMoved) 笔账目归入「其他」" }
        if report.budgetRemoved { message += "，该分类的月度预算一并取消" }
        notice(message)
        await refresh()
    }

    // MARK: 自学习 / 自进化

    /// 当前学习数据是不是**QA 样本**（界面据此明确标注，避免把合成洞见当成真学到的）。
    var learningDataIsSample: Bool {
        UserDefaults.standard.bool(forKey: LearningSampleLoader.markerKey)
    }

    /// QA：灌入一批样本数据（跨 12 天、三种输入方式），用来检查自进化的展示与判定。
    @MainActor
    func loadLearningSample() async {
        guard let store = readyStore() else { return }
        do { try await LearningSampleLoader.load(observer: store) }
        catch {
            notice("灌入样本失败：\(ErrorCopy.message(for: error))", isError: true)
            return
        }
        UserDefaults.standard.set(true, forKey: LearningSampleLoader.markerKey)
        notice("已灌入 QA 样本（不是你的真实数据）。随时可清除。")
        await refresh()
    }

    /// 清除全部学习数据。**不动账本任何一笔**——
    /// "让系统忘掉学到的"与"删掉记账"是两件事，提示语里要说清。
    @MainActor
    func clearLearningData() async {
        guard let store = readyStore() else { return }
        do { try await store.clearLearningData() }
        catch {
            notice("清除失败：\(ErrorCopy.message(for: error))", isError: true)
            return
        }
        UserDefaults.standard.set(false, forKey: LearningSampleLoader.markerKey)
        appliedInsightIDs = []
        notice("已清除全部学习记录（账目一笔没动）。")
        await refresh()
    }

    // 这里**没有** `allowsAutomaticSelfEvolution` 这类开关：自动应用路径还没接线。
    // 项目里已有的教训是——把"档位已生效"写在界面上、而没有任何执行路径读它，
    // 那是**假设置**（比不做这个设置更糟，它消耗信任）。
    // 所以 `.learning` 这一档在授权表里显示为"生效中"，指的是**回测与撤回**这条链
    // （它确实生效：每次改动都会被回测，变差会提示撤回）；自动应用留待接线后再声明。

    /// 已应用的洞见（界面用它把按钮显示成"已采纳"）。
    private(set) var appliedInsightIDs: Set<String> = []
    /// 学习观察的**进料口诊断**（"攒数据"阶段最该看的东西）。
    private(set) var learningDataQuality: DataQualityReview?
    /// 最近几条原始观察（让用户能抽查"记的东西对不对"）。
    private(set) var recentLearningEvents: [LearningEvent] = []

    @MainActor
    func selfEvolutionReport() async -> SelfEvolutionReport {
        guard let store else {
            return SelfEvolutionReport(insights: [], backtests: [], appliedCount: 0)
        }
        let report = await SelfEvolutionEngine.report(observer: store)
        let applications = await readLedger("学习应用", fallback: []) { try await store.fetchLearningApplications() }
        appliedInsightIDs = Set(
            applications
                .filter { $0.revertedAt == nil }
                .map(\.insightID)
        )
        // 进料口诊断：先确认"观察确实在记、且记的不是垃圾"，再谈结论
        let events = await readLedger("学习事件", fallback: []) { try await store.fetchLearningEvents(since: nil, limit: 5_000) }
        learningDataQuality = LearningDataQuality.review(events: events)
        recentLearningEvents = Array(events.prefix(8))
        return report
    }

    /// 采纳一条洞见的提案 → 记下"改动于此刻生效"，之后由回测判定有没有用。
    @MainActor
    func adoptLearning(_ insight: Insight) async {
        await applyLearning(insight, announce: true)
    }

    /// 采纳（用户点 / 自动应用共用）：记录改动 → 立即执行**已接线**的提案。
    @MainActor
    private func applyLearning(_ insight: Insight, announce: Bool) async {
        guard let store = readyStore() else { return }
        // 没有可执行的提案时**必须说话**：否则用户点"采纳"毫无反应，
        // 而这条洞见本就只是"知情"类的（不该给它一个采纳按钮）。
        guard let proposal = insight.proposal else {
            notice("这条只是提示，没有可执行的改动，不需要采纳。")
            return
        }
        let actionJSON: String
        switch proposal.action {
        case .inform: actionJSON = #"{"action":"inform"}"#
        case .adjustCapture(let method): actionJSON = #"{"action":"adjustCapture","method":"\#(method)"}"#
        case .adjustRouting(let field, let tier):
            actionJSON = #"{"action":"adjustRouting","field":"\#(field)","tier":"\#(tier)"}"#
        case .narrowLearnedMapping(let keyword):
            actionJSON = #"{"action":"narrowLearnedMapping","keyword":"\#(keyword)"}"#
        case .proposeMemory(let key): actionJSON = #"{"action":"proposeMemory","key":"\#(key)"}"#
        }
        do {
            try await store.recordLearningApplication(LearningApplication(
                insightID: insight.id, appliedAt: clock.now(), actionJSON: actionJSON,
                target: proposal.target, measuredField: proposal.measuredField
            ))
        } catch {
            notice("记录这次改动失败：\(ErrorCopy.message(for: error))", isError: true)
            return
        }
        // 已接线的提案要**真的改变行为**，否则"采纳"只是记了一笔账。
        switch proposal.action {
        case .narrowLearnedMapping(let keyword):
            do {
                try await store.deleteLearnedClassKeyword(keyword: keyword)
            } catch {
                notice("收窄这条映射失败：\(ErrorCopy.message(for: error))", isError: true)
            }
        case .inform, .adjustCapture, .adjustRouting, .proposeMemory:
            break   // 其余通道尚未接线（见 effectivenessNote 的诚实说明）
        }
        appliedInsightIDs.insert(insight.id)
        if announce {
            notice("已采纳。接下来我会用同样的口径验证它有没有真的减少出错。")
        } else {
            YuzhangLog.info("已自动应用一条安全的学习改动：\(insight.statement)")
        }
        await refresh()
    }

    /// 撤回一次"反而变差了"的改动。
    @MainActor
    func revertLearning(_ insightID: String) async {
        guard let store = readyStore() else { return }
        do { try await store.markLearningApplicationReverted(insightID: insightID, at: clock.now()) }
        catch {
            notice("撤回失败：\(ErrorCopy.message(for: error))", isError: true)
            return
        }
        appliedInsightIDs.remove(insightID)
        notice("已撤回。我会记住这类改动对你无效。")
        await refresh()
    }

    // MARK: 身份标签（"这笔钱是给我儿子花的"）

    /// 把**已记账**的一笔改到别的标签（或取消归属）。
    ///
    /// 与记账时的自动认不同：这是用户的**明确改口**（"这笔其实是给女儿的"），
    /// 所以必须真的改到位并立刻反映到报表上。归属只改属性、不动金额。
    @MainActor
    func setBeneficiary(of transaction: YuzhangDomain.Transaction, to tagID: BeneficiaryTagID?) async {
        guard let store = readyStore() else { return }
        do { try await store.setBeneficiary(transactionID: transaction.id, tagID: tagID) }
        catch {
            notice("改归属失败：\(ErrorCopy.message(for: error))", isError: true)
            return
        }
        if let tagID, let tag = beneficiaryTags.first(where: { $0.id == tagID }) {
            notice("已归到「\(tag.name)」")
        } else {
            notice("已取消归属（这笔会算进「未归属」）")
        }
        await refresh()
    }

    /// 新建标签（用户主动建，而不是等系统从话里认出来）。
    @MainActor
    func addBeneficiaryTag(named name: String) async {
        guard let store = readyStore() else { return }
        guard let trimmed = validatedName(name, current: nil) else { return }
        do { _ = try await store.ensureBeneficiaryTag(named: trimmed) }
        catch { notice(Self.beneficiaryTagErrorCopy(error), isError: true); return }
        notice("已新建标签「\(trimmed)」")
        await refresh()
    }

    @MainActor
    func renameBeneficiaryTag(_ tag: BeneficiaryTag, to newName: String) async {
        guard let store = readyStore() else { return }
        guard let trimmed = validatedName(newName, current: tag.name) else { return }
        do { try await store.renameBeneficiaryTag(id: tag.id, to: trimmed) }
        catch { notice(Self.beneficiaryTagErrorCopy(error), isError: true); return }
        notice("已改名为「\(trimmed)」（历史账目跟着改）")
        await refresh()
    }

    /// 删除标签。**必须说清"账目不会丢"**——否则用户不敢删。
    @MainActor
    func deleteBeneficiaryTag(_ tag: BeneficiaryTag) async {
        guard let store = readyStore() else { return }
        do {
            let removed = try await store.deleteBeneficiaryTag(id: tag.id)
            guard removed else { notice("这个标签已经不在了", isError: true); return }
        } catch {
            notice("删除标签失败：\(ErrorCopy.message(for: error))", isError: true)
            return
        }
        notice("已删除「\(tag.name)」。原来归给它的账目都还在，只是变成「未归属」。")
        await refresh()
    }

    /// 标签类错误翻成人话（空名/重名/找不到都是用户输入触发的，必须说清怎么改）。
    static func beneficiaryTagErrorCopy(_ error: Error) -> String {
        guard let tagError = error as? BeneficiaryTagError else {
            return "操作失败：\(ErrorCopy.message(for: error))"
        }
        switch tagError {
        case .emptyName:
            return "标签名不能是空的。"
        case .nameTaken(let name):
            return "已经有「\(name)」这个标签了，换个名字。"
        case .notFound:
            return "这个标签已经不在了（可能在别的页面被删了）。"
        }
    }

    @MainActor
    func setDefaultAccount(_ account: Account) async {
        guard let store = readyStore() else { return }
        do { try await store.setDefaultAccount(account.id) }
        catch { notice("设置默认账户失败：\(ErrorCopy.message(for: error))", isError: true); return }
        notice("默认账户已改为「\(account.name)」")
        await refresh()
    }

    @MainActor
    func renameCategory(_ category: CategoryRecord, to newName: String) async {
        guard let store = readyStore() else { return }
        guard let trimmed = validatedName(newName, current: category.name) else { return }
        do { try await store.renameCategory(category.id, to: trimmed) }
        catch { notice("重命名失败：\(ErrorCopy.message(for: error))", isError: true); return }
        notice("已改名为「\(trimmed)」")
        await refresh()
    }

    @MainActor
    func renameAccount(_ account: Account, to newName: String) async {
        guard let store = readyStore() else { return }
        guard let trimmed = validatedName(newName, current: account.name) else { return }
        do { try await store.renameAccount(account.id, to: trimmed) }
        catch { notice("重命名失败：\(ErrorCopy.message(for: error))", isError: true); return }
        notice("已改名为「\(trimmed)」")
        await refresh()
    }

    @MainActor
    func loadAIRuns() async {
        guard let store else { return }
        // 100 条：AI 运行记录页的近 7 天模板回落率摘要需要足够样本（10 条不够算一周）。
        recentAIRuns = await readLedger("AI 运行记录", fallback: []) { try await store.fetchRecentAIRuns(limit: 100) }
    }

    /// 分类名查表（refresh 时重建一次）。
    /// 列表/搜索原先给每笔交易做一次线性扫描（O(笔数 × 分类数)），2 万笔时会明显卡。
    private(set) var categoryNameByID: [CategoryID: String] = [:]

    var detailTransaction: YuzhangDomain.Transaction?

    // MARK: - 订阅（Pro）

    /// 订阅通道：生产用 StoreKit，QA/预览可用 Mock（由 bootstrap 注入）。
    var subscriptions: (any SubscriptionPort)?
    /// StoreKit 交易更新监听（跨设备购买/退款/宽限期）。bootstrap 时启动、常驻进程。
    /// 为什么要它：`currentEntitlements` 只在**查询时**给最新状态。
    private var storeKitUpdatesTask: Task<Void, Never>?
    /// 最近一次刷新的状态。
    ///
    /// 为什么需要它：此前 `refresh()` 用 `(try? …) ?? []` 读四类核心数据、`?? 0` 读版本——
    /// **一次读取失败会被当成"空账本"**，随后照常构建首页/结论/Widget。
    /// 那等于用"零余额 + 空账本"生成一份看起来完整的财务结论，
    /// 下游 Safe-to-Spend、Decision、Ask 全部被污染，而用户与日志都看不出来。
    private(set) var refreshState: RefreshState = .idle
    private(set) var lastSuccessfulRefreshAt: Date?

    /// **账本处于"不可发布数字"状态**（有坏行被隔离 → 已验证视图建不出来）。
    ///
    /// 为什么需要它：启动自检发现的问题此前只存在 `integrityIssueSummary` 里，
    /// **从没显示给用户**——自检发现问题时，用户仍然看到预算/预测/画像的数字，
    /// 而那些数字是从**残缺账本**算出来的。这正是整个审计一直在追的"静默失败"。
    ///
    /// 判据只认 `verifiedLedgerView`：它是每次刷新用一致读 + 完整性检查重建的，
    /// 比启动时的一次性自检更"新"。`refreshState == .ready` 是前提——
    /// 否则冷启动、刷新失败的瞬间也会误报"数据不完整"。
    var ledgerDataIsIncomplete: Bool {
        refreshState == .ready && verifiedLedgerView == nil
    }

    /// 最近一次成功构建的财务快照（余额的唯一来源）。
    ///
    /// 为什么必须有它：审计 P0-3 要求"每份财务状态都能追溯到一个确定的账本版本、
    /// 并携带完整性"。此前各引擎各自用"期初余额 + 本月净流"重算现金类余额——
    /// 跨月会漏掉上月结转、校准 adjustment 也不进这个口径（越校准越偏）。
    private(set) var financialSnapshot: FinancialSnapshot?

    /// 多币种净值（V10）的外币折算表：币种 → 1 主单位原币 = ? 主单位人民币。
    /// 由 `refreshForeignRatesForNetWorth()` 从 FX provider 拉取（拿不到就缺席 →
    /// 报表里该币种**不折算**，只列名；编一个汇率是第二个真相）。
    private(set) var foreignRatesForNetWorth: [CurrencyCode: Decimal] = [:]
    /// 汇率刷新在飞标记：避免每次 refresh 都打一次网络。
    private var foreignRateRefreshInFlight = false
    /// FX provider（bootstrap 时注入；nil = 还没有可用的汇率通道）。
    private var fxProvider: FXProvider?
    /// 当前账本世代（擦除时 +1）。快照只有在"版本 + 世代"都对上时才可信（C-05）。
    private(set) var ledgerGeneration: Int64 = 0

    /// 分析版本（元数据变化时 +1）。缓存键必须同时包含它——否则改个分类名，
    /// 以金融版本为键的报表会一直显示旧数据（A-12/A-22）。
    private(set) var analysisVersion: Int64 = 0

    /// 最近一次读取的完整性摘要（诊断用）。
    private(set) var integritySummary: LedgerIntegritySummary = .clean

    /// 账本自检的一句话（设置页「隐私事实 → 账本自检」显示）。
    ///
    /// 优先用**每次刷新重建**的隔离计数（比启动时的一次性自检更新），
    /// 其次才用启动自检的跨行检查结论（幽灵账/悬空关系那些，不一定会隔离行）。
    var integrityStatusText: String {
        if !dataReadFailures.isEmpty {
            let items = dataReadFailures.sorted().joined(separator: "、")
            return "有 \(dataReadFailures.count) 项数据这次没读出来（\(items)）——显示的是上次的结果或留空，不是「没有」。刷新或重启可重试。"
        }
        return integritySummary.degradationDescription ?? integrityIssueSummary ?? "未发现问题"
    }

    /// 自检是否有需要用户知道的问题。
    var integrityHasIssues: Bool {
        !integritySummary.isClean || integrityIssueSummary != nil || !dataReadFailures.isEmpty
    }

    /// 「可放心使用」链路的一行诊断（设置 → 关于）。
    /// 用户报"一直是暂无法可靠估算"时，这一行能立刻分辨是哪个闸门挡的：
    /// 交易数（数据在不在）→ 快照（余额来源）→ 完整性（发布门）→ 历史天数（义务闸门）。
    var safeToSpendDiagnosis: String {
        let snapshotOK = financialSnapshot.map {
            $0.ledgerVersion == ledgerVersion && $0.ledgerGeneration == ledgerGeneration
        } ?? false
        let completeness: String
        if let snap = financialSnapshot {
            switch snap.completeness {
            case .complete: completeness = "完整"
            case .degraded: completeness = "有缺口"
            case .unknown: completeness = "未知"
            }
        } else {
            completeness = "无快照"
        }
        let historyDays: Int = {
            guard let earliest = transactions.map(\.occurredAt).min() else { return 0 }
            return max(0, Int(Date().timeIntervalSince(earliest) / 86_400))
        }()
        let hasRecurring = recurring.contains { $0.currency == .cny }
        return "交易 \(transactions.count) 笔 · 余额快照 \(snapshotOK ? "✓" : "✗")"
            + " · 完整性 \(completeness) · 历史 \(historyDays) 天"
            + (hasRecurring ? " · 已识别固定支出" : " · 未识别固定支出")
    }

    /// 当前正在执行的 Agent 运行 ID（供 `RecordingLLMGateway` 给模型调用打归属）。
    /// 用锁而不是 actor：provider 是同步闭包，会在任意异步点被调用。
    private let currentAgentRunID = OSAllocatedUnfairLock<UUID?>(initialState: nil)

    /// 最近一次一致读得到的**已验证账本视图**（账户/交易/事件/版本同源 + 完整性干净）。
    /// nil = 账本有坏行，发布路径应拒绝给数字。
    private(set) var verifiedLedgerView: VerifiedLedgerView?

    /// 最近一次读取的**已验证事件集**（C-45 严格版）：只有完整性干净时才存在。
    /// 同步重放路径（账户余额/分布/资产负债表回退）只接受它——拿不到就说明账本不完整。
    private(set) var verifiedEvents: VerifiedEvents?

    enum RefreshState: Equatable {
        case idle
        case ready
        /// 读取失败：界面显示的是**上一次成功**的快照，不是最新。
        case failed(String)
    }

    private(set) var entitlement: Entitlement = .free
    private(set) var proProducts: [SubscriptionProduct] = []
    /// 商品列表**是否已真的拉过一次**。没有这个标志时，付费墙用 `proProducts.isEmpty`
    /// 判断"没有可售商品"，而它的初值就是 `[]`——于是**加载中**会被显示成
    /// "暂时没有可订阅的商品（可能是还没配置或未登录）"，把正常等待说成了故障。
    private(set) var proProductsLoaded = false
    /// 商品加载**失败**的原因（nil = 成功）。
    ///
    /// 与"加载成功但没有商品"是两件事：前者值得重试，后者只能等配置。
    /// 此前两者都落到空列表，付费墙把临时网络失败说成"没有可订阅的商品"。
    private(set) var proProductsLoadFailure: String?
    var showPaywall = false
    private(set) var purchaseInFlight = false

    /// 门控的**唯一入口**：界面一律问它，不自己判断 isPro。
    func allows(_ feature: ProFeature) -> Bool {
        FeatureGate.allows(feature, entitlement: effectiveEntitlement)
    }

    /// Agentic 作答要用的上下文窗口（token）。**按实际作答的模型给**：
    ///
    /// - Ask 走的是云端模型（用户自填 Key，常见 32k–128k 窗口）→ 给一个宽裕且保守的值。
    ///   在这里套用设备端的小窗口，等于白白丢掉工具输出里用户真正想看的明细。
    /// - 若哪天改走端侧模型，必须换成 `FoundationModelsProvider.contextTokens()`：
    ///   OS 26 与 M1/M2 级机器只有 **4,096** token，超窗的表现是"AI 没回答"。
    ///
    /// 云端值取 32k 而不是 128k：这是**下限式**保守估计（绝大多数 OpenAI 兼容服务至少 32k），
    /// 宁可少放一点明细，也不要因为超窗让整条回答消失。
    ///
    /// 真机若走端侧模型，这里会自然取到设备窗口（4,096 或 8,192），不需要另写分支。
    static func plannerContextTokens() -> Int {
        if let onDevice = FoundationModelsProvider.contextTokens(), onDevice > 0 {
            return max(onDevice, 4_096)
        }
        return 32_768
    }

    /// 把 Agent 的降级原因翻成中文。
    ///
    /// 输入可能来自两处：`AgentRuntimeTrace.degradedReason`（机器可读的稳定标识，
    /// 测试按它断言）与 `AgentTurn.fallbackReason`（更具体的人话，例如"运行时限 12s 已到"）。
    /// 前者需要转写、后者本来就是中文——所以**认识的就换、不认识的原样透出**，
    /// 绝不吞掉原因（吞掉之后用户只会看到"AI 没回答"，无从判断该不该重试）。
    /// 实现已抽到 `AppPresentation`（Product 层，可测）。
    /// 这里只转发——**不要**再写一份 switch：两份映射迟早漂移，
    /// 而漂移的表现是"某个原因没被翻译"，界面上看不出是 bug。
    static func degradedReasonText(_ reason: String) -> String {
        AppPresentation.degradedReasonText(reason)
    }

    /// QA/截图：`yuzhang.debugPro=true` 直接按 Pro 呈现。
    ///
    /// **只在 Debug 编译**：App Store 版本里这个后门不存在——
    /// 否则任何能写到本 App 偏好设置的人（越狱设备/备份注入）都能白拿 Pro，
    /// 而这类"调试开关混进商店版"是审核与内购风控都会关注的。
    var effectiveEntitlement: Entitlement {
        #if DEBUG
        if DebugFlags.bool("yuzhang.debugPro") {
            return .pro(expiresAt: nil, isInGracePeriod: false)
        }
        #endif
        return entitlement
    }

    @MainActor
    func refreshEntitlement() async {
        guard let subscriptions = readySubscriptions() else { return }
        entitlement = await subscriptions.currentEntitlement()
    }

    /// 常驻监听 StoreKit 交易更新（bootstrap 时调一次）。
    /// 覆盖：别的设备购买/恢复、家庭共享变更、退款撤销、扣费重试进宽限期。
    /// Mock 订阅通道没有这个方法，`as?` 判空即可。
    @MainActor
    private func startStoreKitUpdatesObservation() {
        guard storeKitUpdatesTask == nil,
              let store = subscriptions as? StoreKitSubscriptionStore else { return }
        storeKitUpdatesTask = store.observeUpdates { @Sendable [weak self] in
            await self?.refreshEntitlement()
        }
    }

    @MainActor
    func loadProProducts() async {
        guard let subscriptions = readySubscriptions() else { return }
        proProductsLoaded = false
        proProductsLoadFailure = nil
        let result = await subscriptions.loadProducts()
        proProducts = result.products
        // **失败与"没有商品"要分开**：前者值得重试，后者只能等配置。
        // 此前两者都落到空列表，付费墙把临时网络失败说成"没有可订阅的商品"。
        proProductsLoadFailure = result.failureMessage
        proProductsLoaded = true
    }

    @MainActor
    func purchase(_ productID: String) async {
        guard let subscriptions = readySubscriptions() else { return }
        guard !purchaseInFlight else {
            notice("上一次购买还在处理中，稍等一下。")
            return
        }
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
            notice("购买未完成：\(ErrorCopy.message(for: error))", isError: true)
        }
    }

    @MainActor
    func restorePurchases() async {
        guard let subscriptions = readySubscriptions() else { return }
        do {
            entitlement = try await subscriptions.restore()
            if entitlement.isPro {
                showPaywall = false
                notice("已恢复 Pro")
            } else {
                notice("没有找到可恢复的订阅", isError: true)
            }
        } catch {
            notice("恢复失败：\(ErrorCopy.message(for: error))", isError: true)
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
        var active: [String] = []
        if cloudAIEnabled {
            if PCCModelsProvider().availability.isAvailable {
                active.append("云端 AI 已开启（优先走 Apple 免费云端模型，无需任何 Key）")
            } else {
                switch cloudTier {
                case .onDevice:
                    active.append("云端 AI 已开启，但当前走端侧（不出网）")
                case .relay:
                    active.append(CloudAIService.canUseRelay(relayConsent)
                        ? "云端 AI 已开启（语账转发：提问会把口径摘要发到转发服务，你已同意）"
                        : "云端 AI 已开启，但转发服务还没获得你的同意（当前不出网）")
                case .ownKey:
                    active.append(cloudAPIKey.trimmingCharacters(in: .whitespaces).isEmpty
                        ? "云端 AI 已开启，但还没填你自己的 API Key（当前不出网）"
                        : "云端 AI 已开启（提问会把口径摘要发到你自己配置的服务商）")
                }
            }
        }
        if cloudOCREnabled {
            active.append("云端小票识别已开启（识别小票时那张图片会上传百度云）")
        }
        let fx = "记录外币时会查一次汇率（只发货币对，不含任何账目）"
        guard !active.isEmpty else { return "当前默认离线；\(fx)。" }
        return active.joined(separator: "；") + "；\(fx)。"
    }

    /// 清空**全部**本地数据：账本 + 小票图片 + 云端 AI 密钥。
    ///
    /// 为什么必须有这个入口：隐私政策要写"你怎么删除数据"，而在此之前 App 里
    /// **没有任何删除路径**——只能卸载重装。承诺与能力对不上。
    /// 清空后立刻重建最小可用状态（默认分类 + 一个现金账户），不让用户面对一个坏掉的空壳。
    @MainActor
    func wipeAllData() async {
        guard let store = readyStore() else { return }
        // 逐表删除行数进文案（WipeReport 此前被丢弃，见下方 summary 拼装）。
        // 声明在 do 外：声明在 do 里会把作用域锁死在块内，后面拼文案时取不到。
        let wipeReport: WipeReport
        do {
            wipeReport = try await store.wipeAllData()
        } catch {
            notice("清空失败：\(ErrorCopy.message(for: error))", isError: true)
            return
        }
        // 账本之外的副本一并清掉（小票图片 / 搜索索引 / 小组件快照 / 设置里的金额）。
        // 走 LocalDataPurger：有端口、有报告、有测试——隐私承诺才不是一句散文。
        let purgeReport = await LocalDataPurger.purge(
            sideChannels: [ReceiptImagePurger(directory: Self.receiptsDirectory()), SpotlightPurger(), WidgetSnapshotPurger()]
        )
        // **问答断点**也要清（P1-4 之后断点里带工具输出=金额）。
        // 它不在 LocalDataPurger 的三个渠道里——那条管道管的是"账本之外的副本文件"，
        // 断点是 AI 层的临时状态，由它自己的 store 负责清。
        let checkpointsRemoved = agentCheckpoints.clearAll()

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
            notice("清空后重建基础数据失败：\(ErrorCopy.message(for: error))", isError: true)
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
        if checkpointsRemoved > 0 { summary += "、问答断点 \(checkpointsRemoved) 个" }
        if !purgeReport.preferenceKeysCleared.isEmpty { summary += "、设置里的金额" }
        summary += "）"
        // WipeReport 的逐表行数此前被丢弃——只说"已清空"不等于"清掉了什么"。
        // 行数 > 0 才报（避免空账本时摆一串 0），与 purgeReport 同一口径：报告来自存储层，不是手写。
        if wipeReport.total > 0 {
            let top = wipeReport.deletedRows
                .filter { $0.value > 0 }
                .sorted { $0.value > $1.value }
                .prefix(3)
                .map { "\($0.key) \($0.value) 条" }
                .joined(separator: "、")
            summary += "：账本 \(wipeReport.total) 行（\(top)）已删除"
        }
        notice(summary)
    }

    /// 清空流程的三个"账本之外的副本"渠道。
    private struct ReceiptImagePurger: LocalDataPurging {
        /// 目录**在构造时取好**：`receiptsDirectory()` 是主线程隔离的，
        /// 而 `LocalDataPurging` 是非隔离的（清理要在后台跑）。
        /// 让清理器去调主线程方法会违反隔离约束——实测编译报错。
        let directory: URL?

        func clearReceiptImages() async -> Int {
            guard let directory else { return 0 }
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
    /// 保存小票原图。返回 nil = **写失败**（不是"没有图"）。
    ///
    /// 调用方必须把 nil 与"本来就没有图"区分开：图片落盘的唯一目的是"事后能追溯"
    /// （用户核对金额时要能重看那张原图）。静默丢掉它，等于把这条承诺悄悄撤销——
    /// 所以这里返回 nil 时调用方会明确告诉用户"这张图没存住"。
    static func saveReceiptImage(_ data: Data) -> String? {
        guard let directory = receiptsDirectory() else { return nil }
        let name = UUID().uuidString + ".jpg"
        do {
            try data.write(to: directory.appendingPathComponent(name), options: .atomic)
            return name
        } catch {
            YuzhangLog.info("小票原图落盘失败：\(error)")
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
    /// 取已就绪的账本。未就绪时**说一句话**再返回 nil。
    ///
    /// 为什么不直接写 `guard let store else { return }`：
    /// 那是**静默**的——用户点了按钮、什么都没发生，也无法知道是"没准备好"还是"功能坏了"。
    /// 用户实测已经为此抱怨过两次（"点了没反应"）。
    /// 有了这个取用器，"未就绪"这种最常见的空 return 一律会说话。
    ///
    /// 静态检查 `testButtonActionsNeverSilentlyReturnOnReadiness` 禁止在按钮可达的
    /// 方法里再写裸 `guard let store else { return }`。
    func readyStore() -> LedgerStore? {
        guard let store else {
            notice("还在启动中，稍等一下再试。", isError: true)
            return nil
        }
        return store
    }

    /// 取已就绪的订阅服务（StoreKit 未连接时**说一句话**）。
    ///
    /// 静默返回在这里格外糟：用户点了「升级到 Pro」什么都没发生，
    /// 会以为"这 App 的付费按钮是坏的"。
    func readySubscriptions() -> SubscriptionPort? {
        guard let subscriptions else {
            notice("订阅服务暂时用不了（App Store 未连接）。稍后再试。", isError: true)
            return nil
        }
        return subscriptions
    }

    /// 取已就绪的记账管线（用于"保存云端设置"这类要重建 agent 的动作）。
    func readyPipeline() -> RecordPipeline? {
        guard let pipeline else {
            notice("还在启动中，稍等一下再试。", isError: true)
            return nil
        }
        return pipeline
    }

    /// 队列里某一笔草稿的下标；找不到时**说一句话**（它可能刚被确认或丢弃）。
    func pendingDraftIndex(_ id: UUID) -> Int? {
        guard let index = pendingDrafts.firstIndex(where: { $0.id == id }) else {
            notice("这笔草稿已经不在待确认里了（可能刚记下或被丢掉）。", isError: true)
            return nil
        }
        return index
    }

    /// 名称类输入的统一校验（空 / 没改）。**要说话**，否则用户以为按钮坏了。
    ///
    /// - Returns: 校验通过的规范化名称；不通过则返回 nil 并已提示。
    func validatedName(_ raw: String, current: String?) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            notice("名称不能为空。", isError: true)
            return nil
        }
        if let current, trimmed == current {
            notice("名称没变，不用保存。")
            return nil
        }
        return trimmed
    }

    /// 取已就绪的记账 API。未就绪时同样会说话。
    func readyAPI() -> FinancialAPI? {
        guard let api else {
            notice("还在启动中，稍等一下再试。", isError: true)
            return nil
        }
        return api
    }

    func notice(_ text: String, isError: Bool = false) {
        // 提交期间（`submitRecord`）的失败要落进**记账会话**——
        // 那是用户正在看的那块界面；只弹个全局提示会让他以为"没反应"。
        if isError, routingRecordErrorsToSession {
            session.fail(text)
            return
        }
        // Reduce Motion：系统开启「减弱动态效果」时提示条不做位移/淡入动画（AppModel 非 View，读 UIKit 开关）。
        withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .snappy) {
            userNotice = UserNotice(text: text, isError: isError)
        }
    }

    /// 单笔编辑（分类/备注）：金额不可改（改金额 = 删除重记，保不变量）。
    @MainActor
    /// 只改分类/备注（不动金额与时间）：走元数据更新，不冲销重记，账本更干净。
    /// 写失败必须让用户看见——静默吞掉会导致"我明明改了啊"。（交付清单：不许 try? 吞写失败）
    func updateTransactionMetadata(_ tx: YuzhangDomain.Transaction, categoryID: CategoryID?, note: String?) async {
        guard let store = readyStore() else { return }
        do {
            try await store.updateTransactionMetadata(tx.id, categoryID: categoryID, note: note)
        } catch {
            session.fail("保存失败：\(ErrorCopy.message(for: error))")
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

    /// Evidence 下钻：按日历日过滤的交易（分析页异常支出日点击触发）。
    func transactions(onDay day: Date) -> [YuzhangDomain.Transaction] {
        let cal = calendar
        let start = cal.startOfDay(for: day)
        let end = cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
        return transactions.filter { $0.occurredAt >= start && $0.occurredAt < end }
    }

    /// 分析页异常支出日 → 证据下钻（该日的每一笔）。
    func loadEvidence(onDay day: Date) async {
        evidenceTitle = Self.analysisDayTitle(day)
        evidenceTransactions = transactions(onDay: day)
    }

    /// 异常日标题（与账本页 dayLabel 同格式，但独立一份——LedgerScreen 的那个是私有静态）。
    static func analysisDayTitle(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 EEEE"
        return formatter.string(from: date)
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
        guard let store = readyStore() else { return }
        do {
            let record = try await store.createCategory(name: name, kind: kind)
            notice("已新增分类「\(record.name)」")
            await refresh()
        } catch {
            notice("新建分类失败：\(ErrorCopy.message(for: error))", isError: true)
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
    /// 数据目录覆盖（**仅供测试**注入临时目录）。
    ///
    /// 为什么要它：此前路径写死在 `Documents` 下，于是**没有任何办法在测试里
    /// 构造一个真实的 `AppModel`** —— 交互层的编排只能靠真机手测，

    /// 重试打开账本（磁盘腾出空间后常见）。
    func retryBootstrap() async {
        bootstrapError = nil
        bootstrapFailure = nil
        await bootstrap()
    }

    static func kind(_ failure: LedgerOpenFailure) -> LedgerOpenFailureKind {
        switch failure {
        case .diskFull: return .diskFull
        case .versionTooNew: return .versionTooNew
        case .corrupted: return .corrupted
        case .unknown: return .unknown
        }
    }

    /// 账本打不开时给用户看的文案（nil = 正常）。
    var bootstrapFailureCopy: BootstrapFailureCopy.Copy? {
        guard let bootstrapError else { return nil }
        return BootstrapFailureCopy.copy(failure: bootstrapFailure, rawDescription: bootstrapError)
    }

    func bootstrap() async {
        guard store == nil else { return }
        // QA：云端凭据必须在**启动最开始**注入。
        // 放在 runDebugHooks 里会晚于首次 refresh——那一次洞察生成时还没有通道，
        // 界面上看起来就是"AI 没反应"（我实测踩过一次）。
        #if DEBUG
        applyDebugCloudCredentials()
        #endif
        do {
            let docs = AppDataDirectory.url
            // 用 async 工厂：`nonisolated async` 不继承调用方 actor，
            // 于是建库 + 迁移在**后台线程**执行，主线程继续出首帧（详见 `LedgerStore.open` 注释）。
            let store = try await LedgerStore.open(path: docs.appending(path: "yuzhang.sqlite").path)
            self.store = store
            LaunchMetrics.mark("store-open")
            try await store.seedDefaultCategories()
            // S1：装配执行器与编排器（本地可验证动作，不动真钱）。
            self.actionRunner = ActionEnvelopeRunner(
                store: store,
                registry: ActionExecutorRegistry(executors: [
                    BudgetAdjustExecutor(budgets: store, categories: store),
                    BatchCategorizeExecutor(ledger: store, metadata: store),
                    GoalCreateExecutor(goals: store, deleting: store),
                    SubscriptionMarkCancelledExecutor(cancellations: store),
                ]),
                autonomy: AppAutonomyPolicy()
            )
            eventRuntime = DomainEventRuntime(queue: store)
            await seedDebugActionEnvelopeIfNeeded()
            await seedDebugReviewEnvelopeIfNeeded()
            LaunchMetrics.mark("categories-seeded")

            // 过期断点清理：断点描述的是当时的进度，过期后恢复它比不恢复更危险。
            agentCheckpoints.purgeExpired()

            // 学习 Outbox 补写：把上次写失败的学习事件重试一次（审计 P1-3）。
            // 放在启动后台做、失败不影响启动：学习是派生数据，不能拖累账本可用性。
            do {
                let pending = try await store.pendingLearningOutboxCount()
                if pending > 0 {
                    let applied = try await store.drainLearningOutbox()
                    YuzhangLog.info("学习 outbox 补写：待 \(pending) 条，成功 \(applied) 条")
                }
            } catch {
                YuzhangLog.warning("学习 outbox 补写失败（下次启动再试）：\(error)")
            }

            // 冷启动只问主币种一个问题的第一版：若无账户，自动建默认账户（人民币现金）
            if try await store.fetchAccounts().isEmpty {
                _ = try await store.createAccount(
                    name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
                )
            }
            await seedDebugLiabilityIfNeeded()
            let clock = self.clock
            let timeZone = self.timeZone
            let fx = CachedFXProvider()
            self.fxProvider = fx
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
                // 身份标签（"这笔钱是给我儿子花的"）：接上 store 才能从话里认并落库
                beneficiaries: store,
                // 学习观察（自学习/自进化的进料口）：把"AI 猜了什么 / 用户改了什么"记下来
                learning: store,
                // 校准留痕（B-30）：目标余额/前值/差额必须可查
                calibrationOperations: store,
                // 对账前要看账本完整性（B-09/C-41）：残缺余额算出的差额会把错账写进账本
                ledgerIntegrity: store,
                clock: clock, timeZone: timeZone, fx: fx,
                // 把用户在「自主授权」里的选择真正接到执行路径上；
                // 不注入的话闸门会退回冻结档位，那个设置就还是假的。
                autonomy: AutonomyGate(levels: UserChosenAutonomyLevels(settings: autonomy))
            )
            self.pipeline = pipeline
            // 恢复上次的每日洞察（同一天同一账本版本不必再问模型；离线也有内容可看）。
            let restoredInsight = Self.restoreDailyInsight()
            self.aiInsight = restoredInsight.0
            self.aiInsightCacheKey = restoredInsight.1
            LaunchMetrics.mark("pipeline-ready")
            self.api = FinancialAPI(
                pipeline: pipeline,
                agent: TransactionAgent(gateway: buildAgentGateway(), onDeviceGateway: FoundationModelsProvider()),
                clock: clock, timeZone: timeZone
            )
            reminders = UserNotificationReminderPort()
            // 订阅通道：StoreKit（未配置商品时会返回空列表，付费墙如实说明）
            subscriptions = StoreKitSubscriptionStore()
            startStoreKitUpdatesObservation()
            entitlement = await subscriptions?.currentEntitlement() ?? .free
            do {
                _ = try await store.abandonStaleAIRuns()   // 审计收尾：清掉进程被杀留下的孤儿 running
            } catch {
                YuzhangLog.warning("清理孤儿 AI 运行记录失败：\(error)")
            }
            // **审计 P0**：执行恢复——把卡在 executing 的动作信封恢复到**待核对**。
            // 带撤销数据的可撤销；不带的只能手动核对。恢复出的信封由首页「待核对」卡结案。
            // 清扫本身失败**不能 try? 吞掉**（审计：写/读失败不得变成看似正常）：
            // 那意味着可能有动作卡在 executing 而用户不知道——进数据质量提示。
            do {
                let recovered = try await store.sweepStaleExecutingActionEnvelopes(now: clock.now())
                if recovered > 0 {
                    YuzhangLog.warning("动作信封中断恢复：\(recovered) 条进入待核对")
                }
            } catch {
                YuzhangLog.warning("动作信封中断恢复失败：\(error)")
                if integrityIssueSummary == nil {
                    integrityIssueSummary = "有动作的执行状态没能恢复（\(ErrorCopy.message(for: error)))，请稍后重启再核对"
                }
            }

            // **账本终局自检**（C-40）：跨行不一致（幽灵账/悬空关系/形状非法）不是启动阻塞项，
            // 但必须让用户与日志知道——"看起来能用、其实账不齐"是最坏的形态。
            let integrityReport: LedgerIntegrityReport?
            do {
                integrityReport = try await store.checkIntegrity()
            } catch {
                YuzhangLog.warning("账本自检本身失败：\(error)")
                if integrityIssueSummary == nil {
                    integrityIssueSummary = "账本自检没能完成（\(ErrorCopy.message(for: error)))，请稍后重启再查"
                }
                integrityReport = nil
            }
            if let report = integrityReport {
                // 落一条历史（C-44）：下次启动/诊断页能回答"上次自检发现了什么"。
                // 写失败不阻断启动，但必须留日志（不能用 try? 静默）。
                do {
                    try await store.saveIntegrityReport(report)
                } catch {
                    YuzhangLog.warning("自检结果落库失败：\(error)")
                }
                if !report.isClean {
                    YuzhangLog.warning("账本自检发现不一致：\(report.summary ?? "")")
                    integrityIssueSummary = report.summary
                }
            }
            do {
                _ = try await store.abandonStaleImportBatches()   // 导入批次同理（B-35）
            } catch {
                YuzhangLog.warning("收尾被中断的导入批次失败：\(error)")
            }
            LaunchMetrics.mark("bootstrap-done")
            await refresh()
            // 重复计划到期 → 生成待确认草稿（只生成草稿，不动账本；幂等靠 period_key 唯一约束）
            await materializeRecurringPlans()
            // QA/演示直通：预设问题自动执行（验证 Ask 三路结果用）
            if let debugAsk = DebugFlags.string("yuzhang.debugAsk"), !debugAsk.isEmpty {
                DebugFlags.remove("yuzhang.debugAsk")
                await ask(debugAsk)
            }
            // QA/截图钩子（仅调试构建使用；正常用户不会设置这些 key）。
            // 每个钩子各自独立判断，**不要嵌套**——上一次就是因为插入时落进了
            // 上一个钩子的花括号里，导致"设了开关却没反应"。
            await runDebugHooks()
            LaunchMetrics.mark("refresh-done")
        } catch {
            // **必须让用户看见**：此前只把错误存进一个从未显示的属性，
            // 于是账本打不开时用户看到的是空白首页——只能得出"这 App 坏了"
            // （用户实测："提示已不可用"，但说不出哪里不可用）。
            bootstrapError = String(describing: error)
            bootstrapFailure = (error as? LedgerOpenFailure).map(Self.kind) ?? .unknown
            notice(BootstrapFailureCopy.copy(
                failure: bootstrapFailure, rawDescription: bootstrapError ?? ""
            ).headline, isError: true)
        }
    }

    /// QA：从沙盒 JSON 注入云端 LLM 凭据（{"baseURL":…,"model":…,"apiKey":…}）。
    ///
    /// 用途：模拟器里**真实验证 AI 归类与每日洞察**（`simctl` 无法输入密钥）。
    /// 只在 DEBUG；Key 仅存在内存，不落 Keychain/UserDefaults。
    /// 必须早于首次 refresh（见 `bootstrap` 的调用点），幂等可重复调用。
    func applyDebugCloudCredentials() {
        #if DEBUG
        guard let path = DebugFlags.string("yuzhang.debugCloudKeyPath"), !path.isEmpty else { return }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let key = object["apiKey"], !key.isEmpty else {
            notice("QA 凭据文件读不到或格式不对：\(path)", isError: true)
            return
        }
        if let base = object["baseURL"], !base.isEmpty { cloudBaseURL = base }
        if let model = object["model"], !model.isEmpty { cloudModel = model }
        cloudAPIKey = key
        setSmartCategorization(true)
        YuzhangLog.info("QA 注入云端凭据：\(cloudBaseURL) / \(cloudModel)")
        #endif
    }

    /// QA/截图钩子集合。集中在一处、彼此独立，避免再次出现"钩子被嵌套进另一分支"的问题。
    @MainActor
    private func runDebugHooks() async {
        // 读取一律走 DebugFlags（Release 恒空/恒 false）——见 DebugFlags 的纪律说明。

        #if DEBUG
        // bootstrap 已经注入过；这里再调一次是幂等的（幂等比"记得顺序"可靠）。
        applyDebugCloudCredentials()
        // QA：模拟器基本不触发后台任务，用这条钩子直接跑一次后台逻辑并回报结果。
        if DebugFlags.bool("yuzhang.debugRunBackgroundRefresh") {
            // 等前台那次洞察先发完：免费额度对同秒并发很敏感，
            // 两个请求撞在一起会让后台那条拿到 429，看起来像后台坏了。
            try? await Task.sleep(for: .seconds(8))
            let ok = await BackgroundRefresh.runOnce()
            notice(ok ? "后台刷新已执行（见 ai_runs / 通知）" : "后台刷新执行失败（见日志）",
                   isError: !ok)
        }
        #endif

        // QA/截图：yuzhang.debugRecord="房贷还款 4823 每个月15号都还" 直接走一次记账
        if let text = DebugFlags.string("yuzhang.debugRecord"), !text.isEmpty {
            await submitRecord(text)
        }

        if let count = DebugFlags.int("yuzhang.debugDrafts"), count > 0, DebugFlags.isDebugBuild {
            injectDebugDrafts(count)
            if DebugFlags.bool("yuzhang.debugDraftEdit") {
                editingDraftID = pendingDrafts.first?.id
            }
        }

        // QA/截图：走真实入账路径全确认（顺带回归确认链路与重复计划建立）
        if DebugFlags.bool("yuzhang.debugConfirmDrafts") {
            await confirmAll()
        }

        // 直接跑完整小票流程（识别 → 抽取 → 确认队列），用于回归金额是否取对
        if let path = DebugFlags.string("yuzhang.debugReceiptImage"), !path.isEmpty {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                await submitReceipt(imageData: data)
            } else {
                notice("读不到 QA 小票图片：\(path)", isError: true)
            }
        }

        // QA/截图：建一个日元账户（带期初余额），让「财务状态」卡的外币分组能被截到。
        // 幂等：已存在同名+同币种账户就跳过（否则每次启动都加一个）。
        if DebugFlags.bool("yuzhang.debugForeignAccount"), DebugFlags.isDebugBuild {
            if !accounts.contains(where: { $0.name == "日元现金" && $0.currency == .jpy }) {
                _ = try? await readyStore()?.createAccount(
                    name: "日元现金", type: .cash, currency: .jpy, initialBalanceMinor: 150_000
                )
                await refresh()
            }
        }

        // QA/截图：yuzhang.debugPaywall=true 直接打开付费墙
        if DebugFlags.bool("yuzhang.debugPaywall") {
            showPaywall = true
        }

        // 打开第一笔交易详情（验证从二级页也能弹出 sheet）
        // `debugOpenDetail = "foreign"` 定向打开第一笔外币交易，用于验收汇率校正区（U5）。
        if DebugFlags.bool("yuzhang.debugOpenDetail") {
            detailTransaction = transactions.first { $0.financialStatus == .active }
        } else if DebugFlags.string("yuzhang.debugOpenDetail") == "foreign" {
            detailTransaction = transactions.first {
                $0.financialStatus == .active && $0.amount.currency != .cny
            }
        }
    }

    /// QA/截图专用：预置待确认草稿（仅 debugDrafts 打开时调用，正常用户永远走不到）。
    @MainActor
    func injectDebugDrafts(_ count: Int) {
        #if DEBUG   // 假商户样例（「川味小馆」等）不进发布包：审核会当成占位内容（2.1/2.3）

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
        #endif
    }

    /// 云端 AI 路由：**PCC 优先，用户自带 Key 兜底**。
    ///
    /// 为什么是这个顺序：Apple 给符合条件的小开发者**免费**的 Private Cloud Compute
    /// （App Store Small Business Program + 首次下载 <200 万次）。能用 PCC 时，
    /// 用户**不需要申请任何 Key** 就能获得云端级智能——这是产品体验上的一次实质提升。
    /// 但 PCC 有两处不适用：**每日用量上限**，以及**只在 Apple Intelligence 可用地区生效**
    /// （中国大陆目前不在其中）。所以自带 Key 的那条路必须保留，且顺序不能反：
    /// 反了就等于让能免费的场景去花用户自己的钱。
    private func buildAgentGateway() -> (any LLMGateway)? {
        if let pcc = buildPCCGateway() { return pcc }
        return buildCloudGateway()
    }

    /// PCC 通道（免费、无需 Key）。**无 Pro 权益、或用户未开启云端 AI 时返回 nil**；
    /// 不可用/额度用尽 → 同样返回 nil，由调用方回落到自带 Key / 端侧 / 确定性路径。
    ///
    /// 为什么 PCC 也要看这两个条件：全项目口径是"所有出网默认关闭、由用户逐项开启"，
    /// 而 PCC 虽然走 Apple 的隐私保护通道，数据**确实离开了设备**。
    /// 这条策略只在这里（以及 buildCloudGateway）实现一次，调用点不许自己再判断。
    private func buildPCCGateway() -> (any LLMGateway)? {
        guard allows(.cloudAI), cloudAIEnabled else { return nil }
        let probe = PCCModelsProvider()
        guard probe.availability.isAvailable, let store else { return nil }
        return RecordingLLMGateway(
            inner: probe, recorder: store, agent: "AskAgent", modelName: "pcc-foundation-model",
            agentRunIDProvider: { [currentAgentRunID] in currentAgentRunID.withLock { $0 } }
        )
    }

    /// 给用户看的一句话（设置页右侧）：**我需要自己申请 Key 吗**。
    var cloudAIRouteSummary: String {
        AppPresentation.cloudRouteSummary(
            pccAvailable: PCCModelsProvider().availability.isAvailable,
            cloudEnabled: cloudAIEnabled, hasAPIKey: !cloudAPIKey.isEmpty
        )
    }

    /// 完整说明（诊断/排查用；含 PCC 不可用的具体原因）。
    var cloudAIRouteDescription: String {
        var pccMessage: String?
        if case .unavailable(let reason) = PCCModelsProvider().availability {
            pccMessage = PCCModelsProvider.message(for: reason)
        }
        return AppPresentation.cloudRouteDescription(
            pccAvailable: PCCModelsProvider().availability.isAvailable,
            pccUnavailableMessage: pccMessage,
            cloudEnabled: cloudAIEnabled, hasAPIKey: !cloudAPIKey.isEmpty, model: cloudModel
        )
    }

    /// 云端 AI（用户开启后）：RecordingGateway 装饰器把每次调用落 ai_runs 审计链。
    private func buildCloudGateway() -> (any LLMGateway)? {
        // 与 PCC 同一道 Pro 门控：付费墙说"AI 问答与解释是 Pro"，这里就是它的真实校验点——
        // 只锁界面（开关禁用）挡不住过期订阅者。同意门/Key/端侧层在 CloudAIService 内部判断。
        guard allows(.cloudAI), cloudAIEnabled, let store else { return nil }
        // 三层解析 + 同意门在 CloudAIService（Product 包）里，可被测试证明；
        // 返回 nil = 这一层当前不可用（没同意/没配 Key/端侧层）。
        let ownKey: CloudAIService.OwnKeyConfig? = cloudAPIKey.trimmingCharacters(in: .whitespaces).isEmpty
            ? nil : .init(baseURL: cloudBaseURL, apiKey: cloudAPIKey, model: cloudModel)
        guard let gateway = CloudAIService.cloudGateway(
            tier: cloudTier, consent: relayConsent, ownKey: ownKey, relayToken: relayToken
        ) else { return nil }
        // 把**真实模型名**告诉审计装饰器：否则 ai_runs 里永远只有 "*/router"，
        // 出问题时无法回答"这条回答是哪个模型产出的"（审计链最关键的一问）。
        let modelName = cloudTier == .relay ? CloudAIService.relayModel : cloudModel
        return RecordingLLMGateway(
            inner: gateway, recorder: store, agent: "AskAgent", modelName: modelName,
            agentRunIDProvider: { [currentAgentRunID] in currentAgentRunID.withLock { $0 } }
        )
    }

    /// 智能归类用的网关：**不过 Pro 门控**（归类是核心记账体验的一部分）。
    ///
    /// 与 `buildCloudGateway` 的区别只有一处：不检查 `allows(.cloudAI)`。
    /// 其余口径完全一致——仍要求用户显式开启（`smartCategorizationEnabled`）、
    /// 仍走 `CloudAIService` 的三层解析与同意门、仍把每次调用记进审计链。
    private func buildSmartCategorizationGateway() -> (any LLMGateway)? {
        guard smartCategorizationEnabled, let store else { return nil }
        let ownKey: CloudAIService.OwnKeyConfig? = cloudAPIKey.trimmingCharacters(in: .whitespaces).isEmpty
            ? nil : .init(baseURL: cloudBaseURL, apiKey: cloudAPIKey, model: cloudModel)
        guard let gateway = CloudAIService.cloudGateway(
            tier: cloudTier, consent: relayConsent, ownKey: ownKey, relayToken: relayToken
        ) else { return nil }
        let modelName = cloudTier == .relay ? CloudAIService.relayModel : cloudModel
        return RecordingLLMGateway(
            inner: gateway, recorder: store, agent: "CategorizationAgent", modelName: modelName,
            agentRunIDProvider: { [currentAgentRunID] in currentAgentRunID.withLock { $0 } }
        )
    }

    /// 智能归类当前是否真的会生效（供界面如实说明"现在到底有没有 AI"）。
    /// 只看这条通路真正需要的东西：开关 + 一条可用的通道（自带 Key 或已同意的转发）。
    var smartCategorizationActive: Bool {
        guard smartCategorizationEnabled else { return false }
        let hasOwnKey = !cloudAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let relayReady = !relayToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && relayConsent != nil
        return hasOwnKey || relayReady
    }

    /// 持久化智能归类开关（与 Key 一起保存，重启后仍生效）。
    @MainActor
    func setSmartCategorization(_ enabled: Bool) {
        smartCategorizationEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "yuzhang.smartCategorization.enabled")
    }

    // MARK: - 每日洞察（AI reasoning pass）

    /// 生成今天的那一条洞察。
    ///
    /// 三个必须的约束：
    /// 1. **按（日期 + 账本版本）缓存**：同一天没新账就不重复调模型。免费额度 rpm=10，
    ///    这不是省钱的优化，是没有缓存就不可用。
    /// 2. **失败即回落**：任何异常（无通道/限流/防火墙拒绝）都把 `aiInsight` 置 nil，
    ///    界面回到 BriefEngine 的确定性简报——绝不留一条半真半假的 AI 文案。
    /// 3. **不阻塞刷新**：调用方用 Task 发起，网络慢不影响首页出帧。
    @MainActor
    func refreshDailyInsight(facts: InsightFacts, force: Bool = false) async {
        guard smartCategorizationActive else {
            if aiInsight != nil { aiInsight = nil }
            return
        }
        guard !facts.isEmpty else { return }

        let dayKey = Self.insightDayKey(Date(), timeZone: timeZone)
        let cacheKey = "\(dayKey)#v\(ledgerVersion)"
        if !force, cacheKey == aiInsightCacheKey {
            return
        }
        guard let gateway = buildSmartCategorizationGateway() else {
            aiInsight = nil
            return
        }
        do {
            let insight = try await DailyInsightAgent(gateway: gateway).insight(facts: facts)
            aiInsight = insight
            aiInsightCacheKey = cacheKey
            Self.persistDailyInsight(insight, key: cacheKey)
            // AI 拿到结论后**覆盖**当天已排好的规则简报（同 identifier），
            // 否则用户明早收到的仍是阈值规则那句话——AI 等于白跑。
            if insight != nil {
                await maybeNotifyPrimaryInsight(force: true)
            }
        } catch {
            // 明确回落：宁可没有 AI 文案，也不留一条没过防火墙的。
            aiInsight = nil
            YuzhangLog.info("每日洞察回落确定性简报：\(String(describing: error))")
        }
    }

    // MARK: - 可执行提议（AI 提议 → 用户确认 → 确定性执行）

    /// 生成一条可执行提议（当前只有"疑似重复记账 → 冲销多余那笔"）。
    ///
    /// 与每日洞察分开的原因：它们的**后果**不同。洞察只是文案，提议会（在用户确认后）
    /// 改动账本，所以缓存、免打扰、撤销的规则都要独立。
    @MainActor
    func refreshActionProposal() async {
        // 免费额度有限：候选为空就不必问模型。
        // 顺序即优先级：重复记账（涉及金额错）优先于未分类（只是整理）。
        let categoryNamesByID = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })
        let duplicates = ActionProposalEngine.duplicateCandidates(
            transactions: transactions, merchantNames: merchantNames,
            categoryNames: categoryNamesByID
        )
        let uncategorized = ActionProposalEngine.uncategorizedCandidates(
            transactions: transactions, merchantNames: merchantNames
        )
        // 漏记的固定支出：直接减少"手动记账"的量，是本产品最该主动开口的一件事。
        let missing = ActionProposalEngine.missingBillCandidates(
            transactions: transactions, recurring: recurring, merchantNames: merchantNames
        )
        let candidates = (duplicates + missing + uncategorized)
            .filter { !Self.isProposalDismissed($0.id) }
        aiProposalCandidates = candidates
        guard smartCategorizationActive, !candidates.isEmpty,
              let gateway = buildSmartCategorizationGateway() else {
            aiProposal = nil
            return
        }
        do {
            aiProposal = try await ActionProposalAgent(gateway: gateway).propose(
                candidates: candidates, categories: categories.map(\.name)
            )
        } catch {
            // 措辞失败也要能提议：用确定性文案（用户看到的仍是同一张单子）。
            // 但归类类**没有目标分类就无法执行**——本地不替用户猜分类，
            // 与其摆一个点了没用的按钮，不如这次不提（下次刷新再试）。
            if candidates[0].kind == .classifyUncategorized {
                aiProposal = nil
            } else {
                aiProposal = Self.fallbackProposalMessage(candidates[0])
            }
            YuzhangLog.info("提议措辞回落确定性文案：\(String(describing: error))")
        }
    }

    /// 模型不可用时的确定性措辞——逻辑在 `ProposalDisposition.fallbackMessage`（可测）。
    nonisolated static func fallbackProposalMessage(_ action: ProposedAction) -> ActionProposalMessage {
        ProposalDisposition.fallbackMessage(for: action)
    }

    @MainActor
    func acceptProposal(_ message: ActionProposalMessage) async {
        guard let action = aiProposalCandidates.first(where: { $0.id == message.proposalID }) else {
            notice("这条提议已经失效了（账本可能变过），刷新后再看。", isError: true)
            return
        }
        switch action.payload {
        case .reverseDuplicate(let target, _):
            // 走既有冲销链路：留痕、可审计、余额与统计同源。
            await correct(
                transactionID: target, mode: .reverse,
                reason: "重复记账（AI 提议，用户确认）"
            )
            Self.dismissProposal(action.id)
            aiProposal = nil
            notice("已冲销重复的一笔（保留较早录入的）")

        case .recordMissing(let merchantID, let amountMinor, let currency, let occurredAt, let categoryID):
            // 补记走**真实记账链路**（与手输同样的校验、审计、重复检测），不是直接写库。
            guard let account = accounts.first(where: \.isDefault) ?? accounts.first else {
                notice("还没有账户，先到「我的」建一个再补记。", isError: true)
                return
            }
            let draft = TransactionDraft(
                extraction: TransactionExtraction(
                    amount: MoneyCandidate(
                        minorUnits: amountMinor, currency: currency,
                        confidence: FieldConfidence(0.9)
                    ),
                    merchant: action.label,
                    type: .expense
                ),
                resolvedAmount: Money(unchecked: amountMinor, currency: currency),
                resolvedDate: occurredAt,
                resolvedAccountID: account.id,
                resolvedCategoryID: categoryID,
                resolvedMerchantID: merchantID,
                type: .expense,
                notes: ["按固定支出补记（AI 提议，用户确认）"]
            )
            do {
                _ = try await record(
                    draft, raw: "补记：\(action.label)",
                    source: .recurring, receiptPath: nil, beneficiary: .auto
                )
                Self.dismissProposal(action.id)
                aiProposal = nil
                notice("已补记「\(action.label)」")
                await refresh()
            } catch {
                notice("补记失败：\(ErrorCopy.message(for: error))", isError: true)
            }

        case .classifyUncategorized(let ids):
            // 归类只改分类、不动金额（INV-02：分类是元数据，不是账本事实）。
            guard let name = message.categoryName,
                  let category = categories.first(where: { $0.name == name }) else {
                notice("这次没有可用的分类建议，请到账本页手动归类。", isError: true)
                return
            }
            guard let store = readyStore() else { return }
            var applied = 0
            for id in ids {
                guard let transaction = transactions.first(where: { $0.id == id }) else { continue }
                do {
                    try await store.updateTransactionMetadata(
                        id, categoryID: category.id, note: transaction.note
                    )
                    applied += 1
                } catch {
                    YuzhangLog.warning("提议归类失败：\(error)")
                }
            }
            Self.dismissProposal(action.id)
            aiProposal = nil
            await refresh()
            if applied > 0 {
                notice("已把 \(applied) 笔记为「\(name)」")
            } else {
                notice("这几笔没有归类成功，请到账本页手动处理。", isError: true)
            }
        }
    }

    @MainActor
    func rejectProposal(_ message: ActionProposalMessage) {
        Self.dismissProposal(message.proposalID)
        aiProposal = nil
        notice("好，以后不再提这条")
    }

    /// 免打扰逻辑已下沉到 `ProposalDisposition`（Product 层，可测）；这里只留转发。
    nonisolated static func isProposalDismissed(_ id: String) -> Bool {
        ProposalDisposition.isDismissed(id)
    }

    nonisolated static func dismissProposal(_ id: String) {
        ProposalDisposition.dismiss(id)
    }

    /// 缓存键里的日期部分（按用户时区切天）——逻辑在 `DailyInsightCache.dayKey`。
    nonisolated static func insightDayKey(_ date: Date, timeZone: TimeZone) -> String {
        DailyInsightCache.dayKey(date, timeZone: timeZone)
    }

    /// 逻辑已下沉到 `DailyInsightCache`（Product 层，可测）；这里只留转发。
    nonisolated static func persistDailyInsight(_ insight: DailyInsight?, key: String) {
        DailyInsightCache.persist(insight, key: key)
    }

    /// 启动时恢复：同一份账本同一天不必重新问模型（离线也能看到上次的结论）。
    nonisolated static func restoreDailyInsight() -> (insight: DailyInsight?, cacheKey: String?) {
        DailyInsightCache.restore()
    }

    /// 云端 API Key 是否**仍以明文**留在 UserDefaults 里（= Keychain 写失败后的降级状态）。
    ///
    /// 界面据此如实告知：迁移逻辑刻意"宁可留明文也不让密钥丢"，
    /// 但那是**取舍**而不是理想状态，用户有权知道并知道怎么纠正。
    /// 主线程隔离（调用方是设置页的 View body）。
    ///
    /// 它此前标着 `nonisolated` 却要读 `Self.legacyCloudKeyDefaultsKey`——
    /// 而 `@MainActor` 类型里的静态常量也是主线程隔离的，
    /// 于是这个 `nonisolated` 其实**读不到**它（实测编译报错）。
    var cloudKeyStoredInPlaintext: Bool {
        guard let legacy = UserDefaults.standard.string(forKey: Self.legacyCloudKeyDefaultsKey),
              !legacy.isEmpty else { return false }
        return true
    }

    /// **测试连接**：先把当前输入保存生效（用户点"测试"的语义就是"用现在填的这套试试"），
    /// 然后真的发一次最小请求，把结论如实说出来。
    @MainActor
    func testCloudConnection() async {
        guard !connectionTestInFlight else {
            notice("正在测试，稍等一下。")
            return
        }
        connectionTestInFlight = true
        connectionTestVerdict = nil
        defer { connectionTestInFlight = false }

        await saveCloudSettings()   // 先落盘，否则测的是旧配置
        // 输入校验下沉 Product（CloudConnectionInput，可测）：缺哪项点名哪项；
        // 相对串/非 http(s) 地址判为格式错误（此前 URL(string:) 全接受，
        // 用户拿着坏地址只会得到看不懂的网络错误）。
        let config: OpenAICompatibleConfig
        switch CloudConnectionInput.validate(
            baseURLText: cloudBaseURL, apiKeyText: cloudAPIKey, modelText: cloudModel
        ) {
        case .failure(let failure):
            connectionTestPassed = false
            connectionTestVerdict = failure.message
            return
        case .success(let validated):
            config = validated
        }
        let result = await ConnectionTester.test(config: config)
        connectionTestPassed = result.isSuccess
        connectionTestVerdict = result.message
    }

    /// 读取云端 API Key：先看安全存储，再把历史遗留的 UserDefaults 明文搬迁过来。
    /// 搬迁失败（例如 Keychain 不可用）时**保留旧值**——宁可暂时还在明文里，
    /// 也不能让用户"密钥丢了"。
    nonisolated static func loadCloudAPIKey() -> String {
        if let existing = secrets.read(AppSecrets.legacyCloudAPIKey) {
            YuzhangLog.info("cloud key: 从安全存储读取")
            return existing
        }
        let migrated = SecretMigration.migrateToSecureStore(
            key: AppSecrets.legacyCloudAPIKey, secureStore: secrets
        )
        let value = secrets.read(AppSecrets.legacyCloudAPIKey) ?? ""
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
    ///
    /// **必须复用同一个 `BaiduOCRText` 实例**：百度 access_token 的缓存挂在实例上
    /// （`BaiduAccessTokenStore` 是 actor，按 apiKey 缓存）。这里此前是"每次访问都 new 一个"，
    /// 于是缓存从来没跨过小票生效过 —— 等于每张小票都去换一次 token。
    /// 百度对**每日换取 token 的次数**有上限，轻度使用就可能耗光，
    /// 而耗光的表现是「OCR 不可用」（`ReceiptTextSource` 的注释已写明这个坑）。
    /// 主线程隔离（调用方 `submitReceipt` 本来就是 `@MainActor`）。
    ///
    /// 它此前标着 `nonisolated`，却要读 `cloudOCREnabled` / `baiduAPIKey` / `baiduSecretKey`
    /// —— 那些都是主线程隔离的，于是这个 `nonisolated` **读不到**它们（实测编译报错）。
    var receiptTextSources: [any ReceiptTextRecognizing] {
        var sources: [any ReceiptTextRecognizing] = [OnDeviceReceiptText()]
        // QA/截图：密钥从沙盒里的 JSON 读，避免为了验收把密钥写进 UserDefaults。
        if let qa = Self.debugBaiduCredentials() {
            sources.append(Self.sharedBaiduSource(for: qa))
        } else if cloudOCREnabled {
            let credentials = BaiduOCRText.Credentials(apiKey: baiduAPIKey, secretKey: baiduSecretKey)
            if credentials.isComplete { sources.append(Self.sharedBaiduSource(for: credentials)) }
        }
        return sources
    }

    /// 按凭据缓存 `BaiduOCRText`，让 token 缓存真正跨小票生效；凭据换了才重建。
    private static let baiduSourceLock = OSAllocatedUnfairLock<[String: BaiduOCRText]>(initialState: [:])

    static func sharedBaiduSource(for credentials: BaiduOCRText.Credentials) -> BaiduOCRText {
        let key = "\(credentials.apiKey)|\(credentials.secretKey)"
        return baiduSourceLock.withLock { cache in
            if let existing = cache[key] { return existing }
            let created = BaiduOCRText(credentials: credentials)
            cache[key] = created
            return created
        }
    }

    /// QA/截图专用：`yuzhang.debugBaiduCredentialsPath` 指向一个 JSON（{"apiKey":…,"secretKey":…}）。
    ///
    /// **只在 Debug 编译**：它按偏好设置里的**任意路径**读文件——
    /// 这类"可被外部指向的读文件"入口不应出现在商店版里。
    #if DEBUG
    nonisolated static func debugBaiduCredentials() -> BaiduOCRText.Credentials? {
        guard let path = DebugFlags.string("yuzhang.debugBaiduCredentialsPath"),
              !path.isEmpty,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let apiKey = object["apiKey"], let secretKey = object["secretKey"] else { return nil }
        return BaiduOCRText.Credentials(apiKey: apiKey, secretKey: secretKey)
    }
    #else
    nonisolated static func debugBaiduCredentials() -> BaiduOCRText.Credentials? { nil }
    #endif

    /// 保存云端 AI 设置并热重建 agent（无需重启）。
    @MainActor
    func saveCloudSettings() async {
        guard readyPipeline() != nil else { return }
        UserDefaults.standard.set(cloudAIEnabled, forKey: "yuzhang.cloudAI.enabled")
        // 密钥只进 Keychain；旧位置若还残留则一并抹掉（不留明文副本）
        // 落盘策略走可测的 `CloudKeyPersistence`：**任何情况下都不写明文**。
        // 此前钥匙串不可用时会退回 UserDefaults 明文——与本项目自己的
        // "密钥不该躺在 plist 里"纪律冲突，而这条路只在少数设备走到，平时看不见。
        let trimmedKey = cloudAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let secureStoreSucceeded = !trimmedKey.isEmpty
            && Self.secrets.save(trimmedKey, for: Self.legacyCloudKeyDefaultsKey)
        let outcome = CloudKeyPersistence.decide(key: trimmedKey, secureStoreSucceeded: secureStoreSucceeded)
        switch outcome {
        case .cleared:
            Self.secrets.delete(Self.legacyCloudKeyDefaultsKey)
            UserDefaults.standard.removeObject(forKey: Self.legacyCloudKeyDefaultsKey)
        case .storedSecurely:
            // 已安全落盘 → 抹掉可能存在的历史明文副本
            UserDefaults.standard.removeObject(forKey: Self.legacyCloudKeyDefaultsKey)
        case .memoryOnly:
            // 钥匙串不可用：**不落盘**。本次会话仍可用（`cloudAPIKey` 就在内存里），
            // 但必须如实告诉用户"没保存"，否则他以为存好了、重启后 Key 不见了。
            UserDefaults.standard.removeObject(forKey: Self.legacyCloudKeyDefaultsKey)
            if let text = CloudKeyPersistence.notice(for: outcome) {
                notice(text, isError: true)
            }
        }
        UserDefaults.standard.set(cloudBaseURL, forKey: "yuzhang.cloudAI.baseURL")
        UserDefaults.standard.set(cloudModel, forKey: "yuzhang.cloudAI.model")
        UserDefaults.standard.set(cloudTier.rawValue, forKey: "yuzhang.cloudAI.tier")
        let relayToken = self.relayToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if relayToken.isEmpty {
            Self.secrets.delete("yuzhang.relay.token")
        } else {
            _ = Self.secrets.save(relayToken, for: "yuzhang.relay.token")
        }
        // 保存成功也要有反馈：此前静默成功，用户无从判断"到底存上没存上"。
        // 注意措辞：保存 ≠ 连得上，所以这里只说"已保存"，连通性交给「测试连接」。
        notice(cloudAIEnabled ? "云端 AI 设置已保存（如需确认能否连通，点「测试连接」）" : "已保存（云端 AI 当前关闭）")
        // 顶层已经 `readyPipeline()` 校验过，这里正常不会为 nil；
        // 但万一为 nil，**不能静默**——上面刚说过"已保存"，用户会以为云端已经生效。
        guard let pipeline else {
            notice("设置已保存，但本次没能切换到云端（稍后重启 App 生效）。", isError: true)
            return
        }
        api = FinancialAPI(
            pipeline: pipeline,
            agent: TransactionAgent(gateway: buildAgentGateway(), onDeviceGateway: FoundationModelsProvider()),
            clock: clock, timeZone: timeZone
        )
    }

    #if DEBUG
    /// QA/UI 自动化用：两条次级关注（形态与 ControlTower 产出的 InterventionPlan 一致）。
    private static func debugSecondaryPlans() -> [InterventionPlan] {
        func make(_ index: Int, _ title: String, _ detail: String) -> InterventionPlan {
            let candidate = IntelligenceCandidate(
                id: "qa-secondary-\(index)", source: "debug", title: title, detail: detail,
                priority: .p2, materiality: 0.4, interventionValue: 0.5,
                requiresAction: true, evidenceCount: 2, episodeKey: "qa-secondary-\(index)"
            )
            return InterventionPlan(candidate: candidate, channel: .homeBrief, priority: .p2, reason: "QA 种入")
        }
        return [make(1, "QA 次级关注 1", "第一条次级事项"), make(2, "QA 次级关注 2", "第二条次级事项")]
    }
    #endif

    @MainActor
    func refresh() async {
        guard let store else { return }
        dataReadFailures = []   // 每次刷新重算；读失败由 readLedger 登记
        // **先全部读到，再一次性发布**：任何一类核心数据读失败，都保留上一份成功快照，
        // 并把状态标为 failed（界面据此提示"这是上次的数据"）。
        // 绝不把"读取失败"翻译成"空账本"——那会静默生成一份看起来完整的错误结论。
        let loadedAccounts: [Account]
        let loadedTransactions: [YuzhangDomain.Transaction]
        let loadedCategories: [CategoryRecord]
        let loadedTags: [BeneficiaryTag]
        let version: Int64
        let generation: Int64
        let analysis: Int64
        // **一致读 + 完整性**（A-24 / C-45）：账户/交易/**事件**/版本必须来自同一个读事务。
        // 修前事件是在快照之后另读一次——两次之间若有写入，"交易与事件"就来自不同版本。
        var views: VerifiedLedgerView?
        var fallbackEvents: [EconomicEvent] = []
        var fallbackIntegrity = LedgerIntegritySummary.clean
        do {
            let snapshot = try await store.readLedgerSnapshot()
            let integrity = await store.integrityReport().summary
            fallbackIntegrity = integrity
            views = VerifiedLedgerView(
                accounts: snapshot.accounts, transactions: snapshot.transactions,
                events: snapshot.events, categories: snapshot.categories,
                beneficiaryTags: snapshot.beneficiaryTags,
                ledgerVersion: snapshot.ledgerVersion,
                ledgerGeneration: snapshot.ledgerGeneration,
                analysisVersion: snapshot.analysisVersion,
                integrity: integrity
            )
            fallbackEvents = snapshot.events
            loadedAccounts = snapshot.accounts
            loadedTransactions = snapshot.transactions
            loadedCategories = snapshot.categories
            loadedTags = snapshot.beneficiaryTags
            version = snapshot.ledgerVersion
            generation = snapshot.ledgerGeneration
            analysis = snapshot.analysisVersion
        } catch {
            refreshState = .failed(String(describing: error))
            notice("读账本失败（\(ErrorCopy.message(for: error))）。界面上是上一次成功读取的数据，不是最新。", isError: true)
            return
        }

        accounts = loadedAccounts
        transactions = loadedTransactions
        categories = loadedCategories
        beneficiaryTags = loadedTags
        categoryNameByID = TransactionListBuilder.categoryNames(loadedCategories)
        ledgerVersion = version
        ledgerGeneration = generation
        analysisVersion = analysis
        refreshState = .ready
        lastSuccessfulRefreshAt = Date()

        // 构建财务快照（余额唯一来源 + 完整性传播）。
        // 失败时**不保留旧快照**：旧版本的余额用在新版本的数据上比"没有数字"更危险
        // （Safe-to-Spend 会因 completeness=.unknown 拒绝给数，而不是给出一个错的数）。
        // 视图干净 → 发布路径全部用它（事件/交易同版本，且无需再做完整性判断）；
        // 视图为 nil（有坏行被隔离）→ 仍构建 degraded 快照，让发布门把数字压成"暂定/不给"。
        integritySummary = fallbackIntegrity
        verifiedLedgerView = views
        verifiedEvents = views?.verifiedEvents
            ?? VerifiedEvents(events: fallbackEvents, ledgerVersion: version, integrity: fallbackIntegrity)
        // **事件表已经随一致读拿到了**（阶段 L），不必等账本页再全量读一次：
        // 少一次 O(n) 查询，也避免"交易与事件来自两次读取"的隐患（同一份数组 CoW 共享内存）。
        cachedEvents = fallbackEvents
        eventsLoaded = !fallbackEvents.isEmpty
        eventsLoadFailed = false
        do {
            financialSnapshot = try FinancialSnapshotBuilder.build(
                accounts: loadedAccounts, events: fallbackEvents,
                ledgerVersion: version, ledgerGeneration: generation, integrity: fallbackIntegrity
            )
        } catch {
            financialSnapshot = nil
            YuzhangLog.warning("财务快照构建失败：\(error)")
        }

        await buildIntelligenceSnapshot()
        homeState = makeHomeState(version: version)
        // 小组件共享快照：**每次刷新后写一次**（此前这份写入从未被调用过，
        // 于是即使小组件存在也只会显示"无数据"）。失败不影响主链路。
        writeWidgetSnapshot()
        if eventsLoaded { sheet = balanceSheet() }   // 已加载过事件表时同步刷新资产负债表
        await refreshJourneyAndStage()
        // S6：账本版本变化 → 先落一个事件（幂等键 = 版本号），再排空。
        // 这样即使此刻进程崩了，下次启动仍会因这条 pending 事件重新评估。
        if version > 0, version != publishedLedgerVersion, let eventRuntime {
            let event = DomainEvent(
                kind: .ledgerChanged, occurredAt: clock.now(),
                dedupeKey: "ledger:\(version)"
            )
            do {
                _ = try await eventRuntime.publish(event)
                publishedLedgerVersion = version
            } catch {
                YuzhangLog.warning("事件入队失败（本次仍会即时评估）：\(ErrorCopy.message(for: error))")
            }
        }
        let drained = await drainDomainEvents()
        if drained.isEmpty {
            await refreshActionInbox()
        }
        await autoAdoptSafeLearningIfDue()
        // 外币折算汇率异步补（不阻塞刷新；到位后重算 sheet）
        Task { await refreshForeignRatesForNetWorth() }
        await maybeNotifyPrimaryInsight()
    }

    /// 引擎层 → 可见层：一次计算，供首页多卡片复用。
    /// 顺序有依赖：画像/现金流 → 控制塔候选 → 仲裁留档 → Learning Runtime → 记忆与模型。
    /// （此前这段被增量编辑破坏过：一段 if 少了大括号，导致 workQueue/画像/曲线
    ///   全被关进 if 里，只在极少数情况下执行——症状是画像与曲线时有时无。）
    @MainActor
    private func buildIntelligenceSnapshot() async {
        guard let store = readyStore() else { return }
        // 目标读失败同样不能静默当"没有目标"（会让目标进度与"每月需存"整体消失）。
        // 读不到就保留上一轮的目标进度，不清空。
        let goals: [GoalDefinition]
        if let loaded = await readLedgerOptional("目标", { try await store.fetchGoals() }) {
            goals = loaded
        } else {
            goals = goalProgress.map(\.0)
        }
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

        // 每日洞察（AI reasoning pass）：确定性事实包 → 模型挑一件 → 防火墙校验。
        // 异步发起、不阻塞刷新；失败/没通道时 `aiInsight` 保持 nil，界面继续用 brief。
        aiInsightFacts = InsightFactBuilder.build(
            transactions: transactions, categories: categories, goals: goals,
            recurring: recurring, forecast: forecast,
            current: currentMonthToDateInterval(reference: Date(), calendar: cal),
            baseline: DateInterval(start: lastMonthStart, duration: 30 * 86_400),
            currency: .cny, reference: Date(), timeZone: timeZone,
            periodLabel: "本月至今", calendar: cal
        )
        if let facts = aiInsightFacts {
            Task { await refreshDailyInsight(facts: facts) }
        }
        // 可执行提议：确定性候选 → AI 只负责"要不要问、怎么问"。
        Task { await refreshActionProposal() }

        // 目标计划（里程碑与预计完成）
        goalPlans = [:]
        for goal in goals {
            if let plan = PlanningEngine.plan(for: goal, transactions: transactions, reference: Date(), timeZone: timeZone) {
                goalPlans[goal.id] = plan
            }
        }

        // 分类预算（账本页进度 + 控制塔候选 + Ask 的 get_budgets 工具共用一份输出）
        // 读取失败**保留上一次成功值**：伪装成"没有预算"会让预算卡片整片消失（B-39）。
        let budgetRecords: [CategoryBudget]
        if let loaded = await readLedgerOptional("预算", { try await store.fetchCategoryBudgets() }) {
            budgetRecords = loaded
            categoryBudgets = loaded
        } else {
            budgetRecords = categoryBudgets
        }
        budgetSuggestionPlan = BudgetSuggestionEngine.plan(
            transactions: transactions, categories: categories, goals: goals,
            incomeModel: incomeModel, now: Date(), calendar: calendar, currency: .cny
        )
        budgetStatuses = BudgetEngine.statuses(
            transactions: transactions, categories: categories, budgets: budgetRecords,
            reference: Date(), currency: .cny, calendar: calendar
        )
        proactiveNudges = ProactiveNudgeEngine.nudges(
            transactions: transactions, categories: categories,
            budgetStatuses: budgetStatuses, now: Date(), calendar: calendar, currency: .cny
        )
        // V5 验证半边：订阅本该扣款但账本里没再出现 → 「已验证节省」（年化，账本证实）
        verifiedSavings = RecurringEngine.verifiedSavings(
            series: recurring, transactions: transactions, now: Date()
        )
        for saving in verifiedSavings {
            let name = merchantNames[saving.merchantID] ?? "订阅"
            proactiveNudges.append(ProactiveNudge(
                id: "verifiedSaving:\(saving.merchantID.rawValue.uuidString):\(Calendar.current.component(.month, from: Date()))",
                kind: .verifiedSaving,
                headline: "\(name) 没有如期扣款",
                detail: "上次扣款是 \(DateFormatter.monthDay.string(from: saving.lastSeenAt))。如果你已取消，这就是省下来的钱。",
                actionHint: "什么都不用做——下个月它也没再扣，就继续算作你的已验证节省。",
                severity: 70,
                evidence: ["年化约 \(MoneyText.format(minor: saving.annualMinor))（按周期折算）"]
            ))
        }
        // U1 习惯级洞察：发薪节奏/周末强度/异常日（≤2 条，冷启动守卫内建）。
        // 这些信号画像页早就在算，秘书要主动开口就得让它们进提醒流。
        proactiveNudges.append(contentsOf: ProactiveNudgeEngine.habitNudges(
            transactions: transactions, now: Date(), calendar: calendar, currency: .cny
        ))
        await refreshWeeklySummaryContentIfNeeded()

        // 个人财务画像（收入结构/固定支出/储蓄率/行为特征）——后续多个环节依赖它
        let merchantNames = await readLedger("商户名", fallback: [:]) { try await store.fetchMerchantNames() }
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
        // 起点现金来自快照（与首页/决策/情景同一口径）。
        let timelineCash = financialSnapshot.flatMap {
            ($0.ledgerVersion == ledgerVersion && $0.ledgerGeneration == ledgerGeneration)
                ? $0.cashTotalMinor : nil
        }
        // **30 天现金流轨迹是"发布数字"**：只从已验证账本视图算（C-45 的类型约束）。
        // 账本不完整时宁可不画这条线，也不拿残缺数据预测"哪天会击穿缓冲"。
        cashTimeline = verifiedLedgerView.map {
            CashFlowTimelineEngine.project(
                view: $0, recurring: recurring,
                expectedIncomeMinor: expectedIncome30d(), incomeDueDate: expectedIncomeDue,
                bufferMinor: bufferMinor, days: 30, reference: Date(), currency: .cny,
                calendar: calendar, availableCashMinor: timelineCash
            )
        }

        // 控制塔候选（全部来自确定性产物，按优先级分级；P0 只在真危险时出现）
        var candidates: [IntelligenceCandidate] = []
        // 预算偏快/超支 → P2（刻意不碰 O2/O3 硬约束：不该把"餐饮超了"喊成"现金要击穿"）
        candidates.append(contentsOf: BudgetEngine.candidates(from: budgetStatuses))
        for (goal, progress) in goalProgress {
            if let plan = goalPlans[goal.id], plan.driftLevel == .severe || plan.driftLevel == .constraintBreach {
                let isBreach = plan.driftLevel == .constraintBreach
                // U6 复活 ReplanningEngine：偏离 → 重规划提案。L3+ 是「需要你决策」的
                // 提案（延后截止/降额/调优先级）——语账只准备选项，不替用户做（INV-08）。
                let triggers = ReplanningEngine.detectTriggers(
                    driftLevel: plan.driftLevel, consecutiveMisses: 0,
                    incomeModelNow: incomeModel, incomeModelAtPlanTime: nil,
                    externalShockDetected: false, userChangedPreference: false
                )
                let proposal = ReplanningEngine.replan(
                    goal: goal, transactions: transactions, reference: Date(),
                    timeZone: timeZone, triggers: triggers
                )
                var detail = plan.driftDays.map { "按当前速度预计晚约 \($0) 天" } ?? "按当前速度将错过计划节点"
                if let decision = proposal?.needsUserDecision {
                    detail += "。" + decision
                }
                // 追赶方案（V4 范式）：每月缺口 → 从分类消费生成 A/B/C 削减选项 + 推荐影响最小。
                // 用户拒绝过（不用了）的 Episode 已在上面被静音——userRejected 不再反复提。
                if let required = progress.requiredMonthlyMinor, let pace = progress.projectedNetPaceMonthlyMinor {
                    let gap = required - pace
                    if gap > 0 {
                        let slices = SpendingEngine.byCategory(
                            transactions: transactions, categories: categories,
                            period: DateInterval(start: lastMonthStart, end: Date()), currency: .cny
                        )
                        let options = RecommendationEngine.reductionOptions(
                            categorySpending: slices, targetSavingMinor: gap
                        )
                        if let recommended = RecommendationEngine.recommended(options), !options.isEmpty {
                            detail += " 每月还差 \(YZMoney.format(minor: gap))："
                                + options.prefix(3).map { option in
                                    "\(option.title)（省 \(YZMoney.format(minor: option.estimatedSavingMinor))/月）"
                                }.joined(separator: "、")
                                + "。推荐先试「\(recommended.title)」——对生活习惯影响最小。"
                        }
                    }
                }
                candidates.append(IntelligenceCandidate(
                    source: "planning", title: "「\(goal.name)」计划偏离",
                    detail: detail,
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

        // S2：**动作信封与洞察同台仲裁**（INV-19/23）。
        // 此前决策卡在首页独立渲染，绕过了注意力预算：同一天可能同时出现
        // "一张决策卡 + N 条洞察"，"1 主 + 2 次"形同虚设。现在信封先进塔，
        // 由塔决定今天说不说；首页只渲染塔的决定。
        let proposedEnvelopes = await readLedger("动作信封", fallback: []) { try await store.fetchActionEnvelopes(limit: 20, state: .proposed) }
        // S3 结果回流：用历史结果给候选降权/降级（撤销/失败多的能力往后排）
        let allEnvelopesForStats = await readLedger("动作信封", fallback: []) { try await store.fetchActionEnvelopes(limit: 200) }
        let stats = ActionOutcomeStats.compute(from: allEnvelopesForStats)
        actionOutcomeStats = stats
        var envelopeMap: [String: ActionEnvelope] = [:]
        for envelope in proposedEnvelopes {
            let candidate = IntelligenceCandidate.fromActionEnvelope(
                envelope, now: Date(), stats: stats
            )
            envelopeMap[candidate.id] = envelope
            candidates.append(candidate)
        }
        actionEnvelopeByCandidateID = envelopeMap
        actionInbox = proposedEnvelopes

        // 仲裁（优先级 + 注意力预算 + 通知门槛）+ 留档
        let pastInterventions = await readLedger("干预记录", fallback: []) { try await store.fetchInterventions(limit: 50) }
        // U2 收编：nudge（环比/习惯/已验证节省）全部转成塔候选，
        // 与预算/目标/现金流候选同台过注意力预算——不再有三条并行体系。
        candidates.append(contentsOf: ProactiveNudgeEngine.candidates(from: proactiveNudges))
        // C12-B v5：还款日提醒——走同一个注意力入口（不另开第二通道）。
        let liabilityTermsForAttention = await readLedger("负债条款", fallback: []) { try await store.fetchLiabilityTerms() }
        if !liabilityTermsForAttention.isEmpty {
            let balances = financialSnapshot?.balances ?? [:]
            let names = Dictionary(
                accounts.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }
            )
            let currencies = Dictionary(
                accounts.map { ($0.id, $0.currency) }, uniquingKeysWith: { first, _ in first }
            )
            let liabilityPortfolioForAttention = LiabilityEngine.portfolio(
                terms: liabilityTermsForAttention, balances: balances, now: Date(), calendar: cal,
                currencies: currencies
            )
            candidates.append(contentsOf: LiabilityAttention.dueCandidates(
                portfolio: liabilityPortfolioForAttention,
                accountNames: names, now: Date(), calendar: cal
            ))
        }
        // Episode 最小接线：用户已明确表态「不用了」的 Episode 在冷却窗口内不再重提——
        // 否则"点了不用了，刷新又出现"（此前只有待报销卡有这个待遇）。
        let dismissedRecently: Set<String> = Set(pastInterventions.filter { record in
            guard record.outcome == InterventionOutcome.dismissed.rawValue else { return false }
            let window = Double(PolicyRegistry.default.int(.notificationCooldownHours)) * 3_600
            return Date().timeIntervalSince(record.createdAt) < window
        }.map(\.episodeKey))
        candidates.removeAll { dismissedRecently.contains($0.episodeKey) }
        // QA 钩子：强制一条必过推送四问的候选（P0+需动手+高 materiality+3 条证据）。
        // 通知链路此前没有任何确定性测试入口——模拟器/真机验收全靠这条。
        if DebugFlags.bool("yuzhang.debugForceNudge") {
            candidates.append(IntelligenceCandidate(
                source: "debug", title: "（QA）秘书通知链路验收",
                detail: "由 yuzhang.debugForceNudge 强制生成的 urgentAlert 候选：用于验收系统通知与分型深链。",
                priority: .p0, materiality: 0.95, interventionValue: 0.8,
                requiresAction: true, evidenceCount: 3, episodeKey: "debug-force-nudge"
            ))
        }
        // 注意力历史：**保留 channel**（此前 map 只留 episodeKey/at，把通道丢了，
        // 下游盲算——silent 留档被当成打扰，吃掉预算、又被去重误杀，task-2 根因）。
        // 两种口径都从这份 events 派生，见 AttentionHistory 的文件头注释。
        let events = pastInterventions.map {
            AttentionEvent(episodeKey: $0.episodeKey, at: $0.createdAt, channel: $0.channel)
        }
        // 触发原因如实入档：语义触发（记账/目标变更）合并进下一次全量评估（warrantsEvaluation 设计）
        let towerTrigger = pendingTowerTrigger ?? .appLaunch
        pendingTowerTrigger = nil
        let tower = ControlTower.evaluate(
            trigger: towerTrigger, candidates: candidates,
            budget: AttentionBudget(
                dailyLimit: PolicyRegistry.default.int(.attentionDailyBudget), highPriorityLimit: 2,
                // 打扰口径：silent 留档不吃预算（「留档不等于打扰」的消费侧落实）。
                consumed: AttentionHistory.consumedToday(events, now: Date(), calendar: calendar)
            ),
            // 打扰口径：只把真打扰喂给门槛——silent 记录既不占「今日上限」，
            // 也不冒充「同一话题已提醒过」（去重误杀的是用户根本没看过的留档）。
            notificationHistory: AttentionHistory.disturbanceOnly(events),
            notificationPolicy: NotificationPolicy.from(.default),
            now: Date(), calendar: calendar
        )
        controlTower = tower
        for plan in tower.plans {
            let decision = tower.decisions.first { $0.candidateID == plan.candidate.id }
            // 录制去重（口径分家，回归防点）：silent 计划查**全部**记录——
            // silent 话题每次启动评估都会再浮出，滤掉 silent 记录就会每次都
            // 「没见过」→ 重复落档刷爆 interventions 表（limit 50）→ 真实推送
            // 记录被挤出窗口 → 去重失效、重复推送；非 silent 计划只认非 silent
            // 记录——用户没看过的静默留档不能挡住一次真实推送的落档。
            let seenRecently = AttentionHistory.recentlyRecorded(
                episodeKey: plan.candidate.episodeKey, channel: plan.channel.rawValue,
                events: events, now: Date(),
                cooldownHours: PolicyRegistry.default.int(.notificationCooldownHours)
            )
            if let decision, !seenRecently {
                // 留档失败不阻断提醒本身，但要留痕（否则"它说过什么"的历史会悄悄缺一条）。
                do {
                    try await store.recordPriorityDecision(
                        candidateID: plan.candidate.id, episodeKey: plan.candidate.episodeKey,
                        rank: decision.rank, score: decision.score,
                        competingCount: decision.competingCandidates.count,
                        reason: decision.selectedReason, policyVersion: decision.policyVersion, at: Date()
                    )
                    let id = try await store.recordIntervention(
                        episodeKey: plan.candidate.episodeKey, title: plan.candidate.title,
                        channel: plan.channel.rawValue, priority: plan.priority.rawValue,
                        reason: plan.reason, at: Date()
                    )
                    interventionIDs[plan.candidate.episodeKey] = id
                } catch {
                    YuzhangLog.warning("注意力决策留档失败（提醒照常发出，历史会缺这一条）：\(error)")
                }
                // Episode 生命周期（A3 写侧）：有计划 = 已浮出水面，仅留档 = 还在评估。
                // 按 key 合并（store 层保证），状态不回退——重新浮现不会把状态机倒回去。
                do { try await store.upsertEpisode(EpisodeRecord(
                    id: UUID().uuidString, key: plan.candidate.episodeKey,
                    title: plan.candidate.title,
                    state: plan.channel == .silent ? "evaluating" : "surfaced",
                    priority: plan.priority.rawValue, updates: 1,
                    openedAt: Date(), lastTransitionAt: Date()
                )) } catch {
                    YuzhangLog.warning("Episode 留档失败（\(plan.candidate.episodeKey)）：\(error)")
                }
            }
        }
        // Silent 候选也要落 Episode 留档（"该说的话没说"同样是决策透明要展示
        // 的事实）。注意：干预记录对所有 plan 都写（含 silent——留档不等于
        // 打扰，见 recordIntervention 文档），消费侧（预算/推送门槛）由
        // AttentionHistory 排除 silent；此处只补 Episode 状态机的 evaluating 态。
        for plan in tower.plans where plan.channel == .silent {
            do { try await store.upsertEpisode(EpisodeRecord(
                id: UUID().uuidString, key: plan.candidate.episodeKey,
                title: plan.candidate.title, state: "evaluating",
                priority: plan.priority.rawValue, updates: 1,
                openedAt: Date(), lastTransitionAt: Date()
            )) } catch {
                YuzhangLog.warning("Episode 留档失败（\(plan.candidate.episodeKey)）：\(error)")
            }
        }
        for record in pastInterventions where interventionIDs[record.episodeKey] == nil {
            interventionIDs[record.episodeKey] = record.id
        }
        // 塔的决定 → 首页呈现（唯一口径，可测）：动作候选最多 1 张决策卡 + 次级 ≤2。
        let surface = AttentionSurfacing.surface(
            tower, actionCandidateIDs: Set(actionEnvelopeByCandidateID.keys)
        )
        homeDecisionEnvelope = surface.primaryActionCandidateID
            .flatMap { actionEnvelopeByCandidateID[$0] }
        attentionSecondaryPlans = surface.secondaryPlans
        #if DEBUG
        // QA/UI 自动化：种 2 条次级关注（验证「1 主 + 2 次」的首页收件箱形态；Release 恒不生效）。
        if DebugFlags.bool("yuzhang.debugSeedSecondaryPlans") {
            attentionSecondaryPlans = Self.debugSecondaryPlans()
        }
        #endif
        // 动作候选的 UI 是决策卡（不是队列行），避免同一件事出现两次。
        workQueue = tower.plans.filter {
            $0.channel != .silent && actionEnvelopeByCandidateID[$0.candidate.id] == nil
        }.map { plan in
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

        // U3 秘书开口：urgentAlert = 已过 NotificationGate 四问（P0+需动手+
        // materiality≥0.6+evidence≥2）。除进队列外，立即发真系统通知——
        // 此前控制塔的"唯一可推送"通道从未真正发过一条通知。
        if let urgent = tower.plans.first(where: { $0.channel == .urgentAlert }) {
            await pushUrgentInterventionIfAllowed(urgent)
        }

        // **待报销**（用户原话："买的东西可报销，我也是要记下来的**不然会忘**"）。
        // 这是"提醒"性质而不只是"统计"性质：所以把它做成首页待关注队列的**一等条目**，
        // 而不是藏在某个报表里。金额与笔数都由账本现算（`ReimbursementEngine`），不额外存状态。
        // 读失败保留上一次的待报销金额/笔数：把它变成 0 会让「不然会忘」这条提醒消失（B-39）。
        let outstandingReimbursements = await readLedgerOptional("待报销") { try await store.fetchOutstandingReimbursements() }
        if let outstandingReimbursements {
            reimbursementOutstandingMinor = outstandingReimbursements.reduce(0) { $0 + $1.amount.minorUnits }
            reimbursementOutstandingCount = outstandingReimbursements.count
        }
        if let latest = outstandingReimbursements?.first, reimbursementOutstandingCount > 0,
           shouldShowReimbursementCard {
            let total = YZMoney.format(minor: reimbursementOutstandingMinor)
            workQueue.insert(
                WorkItem(
                    id: "reimbursement-\(latest.id.rawValue.uuidString)",
                    icon: "doc.text.magnifyingglass",
                    tint: "orange",
                    title: "有 \(reimbursementOutstandingCount) 笔待报销",
                    detail: "合计 \(total)（最近一笔：\(latest.rawInput ?? latest.note ?? "支出")）。"
                        + "报下来后说一句「报销到账」就会自动冲抵。",
                    priority: "minor",
                    channel: "inbox",
                    episodeKey: "reimbursement"
                ),
                at: 0
            )
        }

        // 长期记忆与个人模型
        memories = await readLedger("记忆", fallback: []) { try await store.fetchMemoryItems() }
        let personalModelValue = PersonalModelEngine.build(
            transactions: transactions, accounts: accounts, goals: goals, recurring: recurring,
            incomeModel: incomeModel, forecast: forecast, profile: profile,
            memories: memories, ledgerVersion: ledgerVersion, reference: Date(),
            currency: .cny, timeZone: timeZone
        )
        personalModel = personalModelValue
        if lastSavedMaturity != personalModelValue.maturityStage {
            do {
                try await store.savePersonalModelSnapshot(
                    modelVersion: personalModelValue.predictive.modelVersion, ledgerVersion: ledgerVersion,
                    maturityStage: personalModelValue.maturityStage,
                    summaryJSON: "{\"patterns\":\(personalModelValue.patterns.count),\"preferences\":\(personalModelValue.preferences.count)}",
                    at: Date()
                )
            } catch {
                YuzhangLog.warning("个人模型快照落库失败（本次不更新成熟度记录）：\(error)")
            }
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
            forecastBacktest: ForecastEngine.backtest(
                transactions: transactions, reference: Date(), currency: .cny,
                windows: 7, windowDays: 30, lookbackDays: 30
            ),
            reference: Date(), timeZone: timeZone
        )
        personalModelModules = PersonalModelModulesBuilder.build(learningInput)   // 行为画像（画像页「行为画像」小节消费）
        let learningEvaluations = LearningRuntime.evaluate(
            candidates: LearningRuntime.mineCandidates(profile: profile, incomeModel: incomeModel, reference: Date()),
            existingActiveKeys: Set(memories.filter(\.isActive).map(\.key)),
            // 用户收回过的 key 不再自动学回来（撤销要"粘住"，否则"能收回"是空话）
            revokedKeys: Set(memories.filter(\.isRevoked).map(\.key)),
            reference: Date(), now: Date()
        )
        for evaluation in learningEvaluations {
            do {
                if let memory = evaluation.memory {
                    _ = try await store.saveMemoryItem(memory)
                }
                try await store.logLearningVerdict(
                    key: evaluation.key, value: evaluation.candidate.value,
                    accepted: evaluation.accepted,
                    gates: evaluation.decision.results.map { ($0.gate.rawValue, $0.passed, $0.reason) },
                    confidence: evaluation.decision.confidence, at: Date()
                )
            } catch {
                YuzhangLog.warning("学习裁决（\(evaluation.key)）落库失败：\(error)")
            }
        }
        if !learningEvaluations.isEmpty {
            memories = await readLedger("记忆", fallback: []) { try await store.fetchMemoryItems() }
        }

        // 学习防火墙日志（信任面）+ 账面刷新 + Spotlight 索引 + 学习映射
        learningLog = await readLedger("学习日志", fallback: []) { try await store.fetchLearningLog(limit: 12) }
        if eventsLoaded { sheet = balanceSheet() }
        let categoryNames = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })
        if spotlightIndexingEnabled {
            await SpotlightIndex.reindex(
                transactions: transactions, merchantNames: merchantNames, categoryNames: categoryNames
            )
        }
        learnedMappings = await readLedger("学到的分类映射", fallback: []) { try await store.fetchLearnedMappings() }
        didCompleteFirstRefresh = true

        // 统一财务智能快照 + 预测校准（审计 P1-1/P1-10）：财务页四层读这一份。
        rebuildIntelligenceSnapshot()
        await recordAndEvaluateForecast()

        // U5 秘书语气：云端可用时把「今天」前 3 条的措辞升级为贴心口吻。
        // 数字全部来自引擎（Numeric Firewall 验证，出现新数字即退回原文）；
        // 无 Key / 离线用户拿原文——措辞朴素但数字一样准（INV-18）。
        await upgradeSecretaryVoiceIfCloud()
    }

    // MARK: - 统一智能快照 + 预测校准（审计 P1-1 / P1-10）

    /// 由当前账本状态重建统一快照（纯确定性；不读库）。
    @MainActor
    private func rebuildIntelligenceSnapshot() {
        let now = Date()
        let aggregates = LedgerAggregates(transactions: transactions, currency: .cny, calendar: calendar)
        let context = LedgerIntelligenceSnapshot.Context(
            categories: categories,
            plans: recurringPlans,
            goals: goalProgress.map(\.progress),
            liabilities: liabilityPortfolio?.liabilities ?? [],
            liquidMinor: sheet?.liquidAssetsMinor
                ?? financialSnapshot.flatMap { ($0.ledgerVersion == ledgerVersion && $0.ledgerGeneration == ledgerGeneration) ? $0.cashTotalMinor : nil }
                ?? financialSnapshot?.cashTotalMinor ?? 0,
            bufferMinor: bufferMinor,
            merchantNames: merchantNames,
            horizonDays: 90
        )
        intelligenceSnapshot = LedgerIntelligenceSnapshot.build(
            aggregates: aggregates, context: context, ledgerVersion: ledgerVersion,
            ledgerGeneration: ledgerGeneration, integrity: integritySummary, reference: now, now: now
        )
        forecastScorecard = ForecastCalibrator.scorecard(records: forecastRecords)
        if let forecast {
            calibratedForecast = ForecastCalibrator.calibrate(
                p10Minor: forecast.p10Minor, p50Minor: forecast.p50Minor, p90Minor: forecast.p90Minor,
                scorecard: forecastScorecard
            )
        } else {
            calibratedForecast = nil
        }
    }

    /// 预测留痕生命周期：先回填到期记录（实际净支出，与预测同一口径），再记今天第一条。
    @MainActor
    private func recordAndEvaluateForecast() async {
        guard let store = readyStore() else { return }
        let now = Date()
        let existing = await readLedger("预测留痕", fallback: forecastRecords) { try await store.fetchForecastRecords(limit: 180) }
        for record in existing where !record.isEvaluated && record.isMatured(at: now) {
            let period = DateInterval(start: record.madeAt, duration: Double(record.horizonDays) * 86_400)
            let actual = ForecastEngine.actualNetExpense(transactions: transactions, currency: .cny, period: period)
            do {
                _ = try await store.markForecastEvaluated(id: record.id, actualMinor: actual, at: now)
            } catch {
                YuzhangLog.warning("预测回填失败（下次刷新重试）：\(error)")
            }
        }
        if let forecast, ledgerVersion > 0, let first = transactions.map(\.occurredAt).min() {
            let ageDays = Int(max(0, now.timeIntervalSince(first) / 86_400))
            let perDay = ageDays > 0 ? Double(transactions.count) / Double(ageDays) : Double(transactions.count)
            let segment = ForecastCalibrator.segmentKey(
                incomeRegularity: intelligenceSnapshot?.income.regularity,
                transactionsPerDay: perDay, ledgerAgeDays: ageDays
            )
            let prior = DateInterval(start: now.addingTimeInterval(-Double(forecast.days) * 86_400), duration: Double(forecast.days) * 86_400)
            let baseline = ForecastEngine.actualNetExpense(transactions: transactions, currency: .cny, period: prior)
            let record = ForecastRecord(
                id: ForecastRecordDay.key(for: now, calendar: calendar), madeAt: now,
                horizonDays: forecast.days, currency: "CNY",
                p10Minor: forecast.p10Minor, p50Minor: forecast.p50Minor, p90Minor: forecast.p90Minor,
                baselineMinor: baseline > 0 ? baseline : nil,
                ledgerVersion: ledgerVersion, inputSnapshot: forecast.inputSnapshot,
                modelVersion: forecast.modelVersion, segment: segment
            )
            do {
                _ = try await store.recordForecastIfAbsent(record)
            } catch {
                YuzhangLog.warning("预测留痕写入失败（下次刷新重试）：\(error)")
            }
        }
        forecastRecords = await readLedger("预测留痕", fallback: existing) { try await store.fetchForecastRecords(limit: 180) }
        forecastScorecard = ForecastCalibrator.scorecard(records: forecastRecords)
    }

    /// U5 秘书语气：重述「今天」队列条目（只动 title/detail 的说法，不动数字与身份字段）。
    private func upgradeSecretaryVoiceIfCloud() async {
        guard !workQueue.isEmpty, let gateway = buildAgentGateway() else { return }
        let voice = SecretaryVoice(gateway: gateway)
        for item in Array(workQueue.prefix(3)) {
            guard let wording = await voice.rephrase(title: item.title, detail: item.detail) else { continue }
            guard let idx = workQueue.firstIndex(where: { $0.id == item.id }) else { continue }
            workQueue[idx] = WorkItem(
                id: item.id, icon: item.icon, tint: item.tint,
                title: wording.title, detail: wording.detail,
                priority: item.priority, channel: item.channel, episodeKey: item.episodeKey
            )
        }
    }

    /// 周报顶部的一段秘书总结（U5）。同周只请求一次；无云端则保持 nil（周报本身已有数字）。
    private(set) var weeklyVoiceIntro: String?
    private var weeklyVoiceIntroWeek: String?

    func loadWeeklyVoiceIntro(_ review: WeeklyReview?) async {
        guard let review, weeklyVoiceIntroWeek != review.weekLabel else { return }
        guard let gateway = buildAgentGateway() else { return }
        let voice = SecretaryVoice(gateway: gateway)
        let summary = await voice.summarizeWeekly(
            weekLabel: review.weekLabel,
            sections: review.sections.map { ($0.title, $0.lines) }
        )
        if let summary {
            weeklyVoiceIntro = summary
            weeklyVoiceIntroWeek = review.weekLabel
        }
    }

    /// 分析页顶部 AI 概览 headline（U2 洞察中枢）。同周期只请求一次；
    /// 无云端/防火墙不过 → nil，UI 回落确定性模板（AnalysisOverviewCard 内）。
    private(set) var analysisAIHeadlines: [String: String] = [:]

    func analysisAIHeadline(for period: ReportPeriod) -> String? {
        analysisAIHeadlines[period.rawValue]
    }

    func loadAnalysisAIHeadline(for period: ReportPeriod) async {
        let snapshot = analysisSnapshot(for: period)
        guard snapshot.hasAnyMetric else { return }
        let key = period.rawValue
        guard analysisAIHeadlines[key] == nil, let gateway = buildAgentGateway() else { return }
        // 确定性 headline 作为 title，数字全部来自引擎；AI 只做措辞，防火墙在 SecretaryVoice 内。
        // detail 传指标上下文（SecretaryVoice.rephrase 要求非空；也是允许数字的来源）。
        let metrics = AnalysisMatrix.metrics(from: snapshot, periodName: periodName(for: period))
        let context = metrics.map { "\($0.label):\($0.value)" }.joined(separator: "；")
        let seed = AnalysisOverviewCard.deterministicHeadline(snapshot: snapshot, periodName: periodName(for: period))
        let voice = SecretaryVoice(gateway: gateway)
        if let wording = await voice.rephrase(title: seed, detail: context) {
            analysisAIHeadlines[key] = wording.title
        }
    }

    private func periodName(for period: ReportPeriod) -> String {
        switch period {
        case .month: return "本月"
        case .last30: return "近 30 天"
        case .year: return "今年"
        }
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
        let now = Date()
        let period = currentMonthToDateInterval(reference: now, calendar: calendar)
        let flow = CashflowEngine.cashflow(transactions: transactions, period: period, currency: .cny)

        // 上月流水：本月为 0 时卡片要能解释"为什么是 0"（月初/新装机的 ¥0·¥0 会被读成"数据没接上"）。
        let lastFlow: CashflowSummary? = {
            guard let thisMonthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now)),
                  let lastMonthStart = calendar.date(byAdding: .month, value: -1, to: thisMonthStart) else { return nil }
            let lastPeriod = DateInterval(start: lastMonthStart, end: thisMonthStart)
            let f = CashflowEngine.cashflow(transactions: transactions, period: lastPeriod, currency: .cny)
            return (f.expenseMinor > 0 || f.incomeMinor > 0) ? f : nil
        }()

        // Safe-to-Spend 输入装配走共享构建器（全项目唯一口径；首页/Siri/Agent 三处共用）
        // 余额来自快照（版本必须与本次发布一致；不一致视为不可信，交给引擎拒绝给数）
        let usableSnapshot = financialSnapshot.flatMap {
            ($0.ledgerVersion == version && $0.ledgerGeneration == ledgerGeneration) ? $0 : nil
        }
        let input = SafeToSpendInputBuilder.build(
            transactions: transactions, accounts: accounts, categories: categories,
            recurring: recurring, incomeModel: incomeModel, goals: goalProgress.map(\.goal),
            bufferMinor: bufferMinor, reference: now, currency: .cny, calendar: calendar,
            snapshot: usableSnapshot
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
            lastMonthExpenseMinor: lastFlow?.expenseMinor,
            lastMonthIncomeMinor: lastFlow?.incomeMinor,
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
        return try await api.draft(
            from: text, categories: categoryOptions, allowNewCategories: allowsAutoCategorization
        )
    }

    /// 从一句话里认出"给谁花的"（已存在的标签优先，否则用抽出的候选名**仅作展示**）。
    ///
    /// 展示与落库分开：这里只负责"界面上告诉用户我认出了什么"，
    /// 真正写库在 `RecordPipeline.confirm`（那里才有建标签的能力）。
    /// 两处用同一个 `BeneficiaryMatcher`，所以不会出现"显示的和写进去的不一样"。
    func matchedBeneficiaryName(in text: String) -> String? {
        let tags = beneficiaryTags
        let matched = BeneficiaryMatcher.match(text: text, tags: tags)
        return matched.tag?.name ?? matched.candidateName
    }

    /// 确认卡上手动选归属（覆盖自动认出的那个）。
    @MainActor
    func setPendingBeneficiary(_ id: UUID, tagID: BeneficiaryTagID?) {
        guard let index = pendingDraftIndex(id) else { return }
        pendingDrafts[index].beneficiaryTagID = tagID
        // 手动选过就不再算"用户想去掉"；选 nil 则明确表示"这笔不归属"
        pendingDrafts[index].suppressBeneficiary = tagID == nil
        pendingDrafts[index].beneficiaryName = tagID.flatMap { id in
            beneficiaryTags.first { $0.id == id }?.name
        }
    }

    /// 把这一期确认后的归属**写回重复计划**，让后续期次继承。
    ///
    /// 只在"用户明确表过态"时写回：手动选了标签、或明确取消。
    /// 自动认出来的（从原话）不写回——那可能只是这一次的说法，不代表计划属性。
    @MainActor
    private func syncBeneficiaryToRecurringPlan(for entry: PendingDraft, recorded: YuzhangDomain.Transaction) async {
        guard let store, let planID = entry.recurringPlanID else { return }
        let explicitlyChosen = entry.beneficiaryTagID != nil || entry.suppressBeneficiary
        guard explicitlyChosen else { return }
        guard var plan = await readLedgerOptional("重复计划", { try await store.fetchRecurringPlans().first(where: { $0.id == planID }) })
        else { return }
        let target = entry.suppressBeneficiary ? nil : recorded.beneficiaryTagID
        guard plan.beneficiaryTagID != target else { return }
        plan.beneficiaryTagID = target
        do { try await store.upsertRecurringPlan(plan) }
        catch {
            // 写回失败不影响账目；下次仍可在计划里设置——但要留痕，否则"设了归属没生效"无从解释。
            YuzhangLog.warning("归属写回重复计划失败：\(error)")
            return
        }
        await reloadRecurringPlans()
        if let tagID = target, let name = beneficiaryTags.first(where: { $0.id == tagID })?.name {
            notice("以后「\(plan.name)」都记成给「\(name)」的")
        } else {
            notice("以后「\(plan.name)」不再记归属")
        }
    }

    /// 用户去掉了归属标签 → 确认时不再写归属（"去掉"要真的生效）。
    @MainActor
    func suppressBeneficiary(_ id: UUID) {
        guard let index = pendingDraftIndex(id) else { return }
        pendingDrafts[index].suppressBeneficiary = true
    }

    /// 分类 ID → 名字（拆分明细要显示名字与徽标）。
    func categoryName(_ id: CategoryID) -> String {
        categories.first { $0.id == id }?.name ?? CategoryFallback.name
    }

    /// 喂给模型的**用户分类清单**（含收支口径与使用频次）。
    ///
    /// 频次让模型倾向复用常用的，而不是为同义概念再建一个（"有餐饮就别写吃饭"）。
    /// 只统计**已确认**的交易（`countsTowardTotals`），草稿不计入。
    var categoryOptions: [CategoryOption] {
        var usage: [String: Int] = [:]
        for transaction in transactions where transaction.countsTowardTotals {
            guard let id = transaction.categoryID else { continue }
            usage[id.rawValue.uuidString, default: 0] += 1
        }
        return categories.map { record in
            CategoryOption(
                name: record.name,
                kind: record.kind == .income ? "income" : "expense",
                usageCount: usage[record.id.rawValue.uuidString] ?? 0
            )
        }
    }

    /// 是否允许 AI 自动定分类（含建议新建分类）。
    ///
    /// 三个条件都要：
    ///   1. 有可用的 AI 层（用户配了云端 Key，或系统提供 Apple 免费云端模型）；
    ///   2. 「自动分类」档位允许它**不问就做**（走 `AutonomyGate`，不自己比较枚举）；
    ///   3. 与页面上那张自主授权表同源（`UserChosenAutonomyLevels`），
    ///      否则会出现"设置里调低了、记账时仍然自动定"的假设置。
    var allowsAutoCategorization: Bool {
        // 出网条件只在网关里判断一次（Pro 门控 + 开关 + PCC/转发/Key 的取舍）。
        guard cloudAIEnabled else { return false }
        return AutonomyGate(levels: UserChosenAutonomyLevels())
            .mayActWithoutAsking(.categorization)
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
        // **有界化**：原图可能是 4800 万像素的 HEIC，而这里会被"本机 Vision + 云端上传"
        // 各自消费一次。统一成一份有界 JPEG（最长边 2400px）：内存与上传体积都可控，
        // 识别精度不受影响（Vision 内部本来也会缩到这个量级）。失败则回落原图。
        let ocrImageData = ReceiptImageNormalizer.boundedJPEG(imageData) ?? imageData
        let sources = receiptTextSources
        var recognized: [(source: String, result: ReceiptOCR.Result)] = []
        var failures: [String] = []
        for source in sources {
            do {
                let result = try await source.recognize(imageData: ocrImageData)
                if result.text.isEmpty {
                    failures.append("\(source.sourceName)：没读到文字")
                } else {
                    recognized.append((source.sourceName, result))
                }
            } catch {
                failures.append("\(source.sourceName)：\(ErrorCopy.message(for: error))")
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
        if let dumpPath = DebugFlags.string("yuzhang.debugDumpReceiptText"), !dumpPath.isEmpty {
            var dump = "===== OCR text =====\n\(ocr.text)\n"
            dump += "===== lines (\(ocr.lines.count)) =====\n"
            for (index, line) in ocr.lines.enumerated() {
                let height = index < ocr.lineHeights.count ? ocr.lineHeights[index] : 0
                let amountHeight = index < ocr.lineAmountHeights.count ? ocr.lineAmountHeights[index] : 0
                dump += String(format: "%3d | h=%.4f aH=%.4f | %@\n", index + 1, height, amountHeight, line)
            }
            let note = extracted.map { "金额=\($0.amountMinor) 关键词=\($0.keyword) 置信=\($0.confidence.rawValue) 依据=\($0.line)" } ?? "未抽出金额"
            dump += "===== extraction =====\n\(note)\n"
            do {
                try dump.write(toFile: dumpPath, atomically: true, encoding: .utf8)
            } catch {
                YuzhangLog.warning("小票诊断 dump 写入失败（\(dumpPath)）：\(error)")
            }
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
        // 门控 receiptAI：付费墙宣传的「小票智能判读」必须真的有校验点；
        // 无权益 → 传 nil，走纯确定性抽取（诚实降级，不是假装成功）。
        let interpreter = ReceiptInterpreter(gateway: allows(.receiptAI) ? buildAgentGateway() : nil)
        let interpretation = await interpreter.interpret(
            lines: ocr.lines,
            deterministicTotalMinor: extracted?.amountMinor,
            deterministicEvidenceLine: extracted?.line,
            deterministicIsHighConfidence: extracted?.confidence == .high,
            deterministicKeyword: extracted?.keyword
        )
        // 说明文字统一来自判读层：它会在非高置信时**自己带上「（请核对）」**——
        // 这是界面上最直接的诚实标记，不能因为加了交叉验证那一行就把它丢掉。
        receiptScanNote = interpretation.note
        // LLM 判读是另一条独立证据链（它只能从票面数字里挑，且要过数字防火墙）
        if interpretation.source == .llm {
            receiptValueSource = "AI 判读"
        }
        if let totalMinor = interpretation.totalMinor {
            draft.resolvedAmount = Money(unchecked: totalMinor, currency: draft.resolvedAmount?.currency ?? .cny)
        }
        // **票面日期**：判读层一直会算它，此前**没有任何消费者**（`grep dateISO App/` 为 0）——
        // 于是"昨天买的东西今天才扫码"只能记成今天，而日期错了会让月度统计串期。
        // 采纳规则在 `ReceiptDateResolution`（可测）：未来日期与过于久远的一律不采纳，
        // 宁可退回今天（用户看得见、能自己改），也不静默写一个错的日期。
        if let ticketDate = ReceiptDateResolution.resolve(
            dateISO: interpretation.dateISO, now: clock.now(), calendar: appCalendar
        ) {
            draft.resolvedDate = ticketDate
            if let note = ReceiptDateResolution.note(
                dateISO: interpretation.dateISO, now: clock.now(), calendar: appCalendar
            ) {
                receiptScanNote = [receiptScanNote, note].compactMap { $0 }.joined(separator: " ")
            }
        }
        // extraction 是 let（AI 原始抽取结果不该被就地改写）→ 重建草稿。
        //
        // 判据不能是 `merchant == nil`：上面已经把**没读出店名时的兜底名**（餐厅/商店/商户）
        // 写进了 extraction，所以这个条件恒为假——整段成了死代码，用户永远只看到「餐厅」，
        // 哪怕模型其实认出了真实店名。真正的意思是"**票头没给出现实店名**时才让模型补"。
        if let merchant = interpretation.merchant, !merchant.isEmpty, headerMerchant == nil {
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
        if imageName == nil {
            // 写失败必须让用户知道：否则"每笔都能回看原图"这个承诺会静默失效，
            // 而用户是在**事后想核对时**才发现图没了——那时已经无从补救。
            notice("这张小票的图片没能存到本机（金额与明细不受影响，但以后无法回看原图）。", isError: true)
        }
        // **不静默丢弃重复小票**：内容相同也可能是**真的买了两份**。
        // 此前这里是 `if !pendingDrafts.contains(where: { $0.draft == draft })`——
        // 一样就静默丢掉，于是"两杯同款咖啡"的第二张**少记一笔**，而用户不会知道。
        // 现在照常入队，只在可能重复时提示一句，由用户决定是"真的两份"还是"重复拍了"。
        let dedupeDecision = ReceiptScanPolicy.decide(
            draft: draft, pendingDrafts: pendingDrafts, transactions: transactions
        )
        if let warning = ReceiptScanPolicy.warning(for: dedupeDecision) {
            receiptVerificationNote = [receiptVerificationNote, warning].compactMap { $0 }.joined(separator: "；")
        }
        // **小票分类拆分**（一笔支付 × 多个分类）。
            // 票种在这里真正生效：餐饮票不拆（吃了什么菜对分类归集没意义），零售票才拆。
            var outcome = ReceiptSplitsBuilder.Outcome.none
            if let amount = draft.resolvedAmount?.minorUnits {
                let kind = ReceiptOCR.receiptKind(in: ocr.lines)
                outcome = await ReceiptSplitsBuilder.build(
                    lines: ocr.lines,
                    totalMinor: amount,
                    isRetail: kind == .retail,
                    categories: categoryOptions,
                    // **不能**用 `Dictionary(uniqueKeysWithValues:)`：categories.name 在 schema
                    // 里没有 UNIQUE 约束（只有应用层去重），一旦库里出现同名分类就是
                    // "Fatal error: Duplicate values for key" 直接崩。保留第一个即可。
                    categoryIDsByName: Dictionary(
                        categories.map { ($0.name, $0.id) }, uniquingKeysWith: { first, _ in first }
                    ),
                    fallbackCategoryName: CategoryFallback.name,
                    gateway: buildAgentGateway(),
                    // LLM 判读出的行项作为**兜底**（确定性解析没读出行项时用）——
                    // 此前它被算出来（含逐项过防火墙）却无人消费。
                    llmItems: interpretation.items
                )
            }
            var entry = PendingDraft(
                draft: draft, raw: ocr.text, source: .receipt, receiptPath: imageName
            )
            entry.beneficiaryName = matchedBeneficiaryName(in: ocr.text)
            entry.splits = outcome.splits
            entry.splitItemCount = outcome.itemCount
            entry.splitsAbandoned = outcome.abandonedBecauseTotalMismatch
            // 主分类按"金额最大的一份"定（比硬写「购物」更不依赖假设）
            if let primary = outcome.primaryCategoryName,
               let id = categories.first(where: { $0.name == primary })?.id {
                entry.draft.resolvedCategoryID = id
            }
            pendingDrafts.append(entry)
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
        // 目标名用**意图专用**提取（去掉触发词/金额/日期的残余），商户抽取会把钱的事情说成店铺
        let name = Knowledge.goalName(from: text) ?? "储蓄目标"
        guard store != nil else { return "存储未就绪" }
        // **统一走执行信封**（INV-21）：用户的明确指令也算一次"代理动作"，
        // 必须有证据、有审计、可撤销——不再直接调 ActionKernel 绕过台账。
        guard let actionRunner else { return "动作执行器还没准备好，请稍后再试" }
        guard let candidate = ActionCandidateBuilder.goalCreateExplicit(
            name: name, targetMinor: amount.minorUnits,
            currency: amount.currency ?? .cny, requestText: text, at: clock.now()
        ) else { return "没识别到有效的目标金额" }
        do {
            let proposed = try await actionRunner.propose(try candidate.envelope(at: clock.now()), actor: "user")
            // 用户这句话就是授权（明确指令），不需要再弹一次确认。
            _ = try await actionRunner.authorize(id: proposed.envelope.id, at: clock.now(), actor: "user")
            let step = try await actionRunner.executeAuthorized(
                id: proposed.envelope.id, at: clock.now(), actor: "runtime"
            )
            await refresh()
            if step.envelope.state == .verified {
                return "已创建目标「\(name)」（可在「我的 → 它做过什么」里撤销）"
            }
            return "创建失败：\(step.envelope.failureReason ?? "原因未知")"
        } catch {
            return "创建失败：\(ErrorCopy.message(for: error))"
        }
    }

    /// 主动通知（Sprint 91 冻结门槛：仅 Primary 级洞察、每天最多 1 条、需用户已授权通知）。
    @MainActor
    /// 秘书开口的门（U3）：塔已过推送四问，这里只管"用户允许被打扰到什么程度"。
    /// 总开关（weeklyPushEnabled）+ 洞察档位（observe=只看不说 → 一次都不推）。
    private func pushUrgentInterventionIfAllowed(_ plan: InterventionPlan) async {
        guard weeklyPushEnabled else { return }
        guard autonomy.level(for: .insight) != .observe else {
            YuzhangLog.info("洞察档位=只看不说，urgentAlert 不推送（\(plan.candidate.episodeKey)）")
            return
        }
        let port = UserNotificationReminderPort()
        do {
            try await port.pushUrgentNow(
                title: plan.candidate.title,
                body: plan.candidate.detail,
                episodeKey: plan.candidate.episodeKey,
                route: NotificationRoute.forEpisodeKey(plan.candidate.episodeKey).rawValue
            )
            notificationPermissionDenied = false
        } catch {
            // 权限被拒要说出来（与每日简报同款处理）
            notificationPermissionDenied = await port.notificationAuthorizationDenied()
        }
    }

    /// 每日简报推送。
    ///
    /// - Parameter force: AI 洞察生成后要**覆盖**当天已排好的规则简报（同 identifier 覆盖），
    ///   否则用户收到的永远是阈值规则那句话，AI 等于白跑。
    private func maybeNotifyPrimaryInsight(force: Bool = false) async {
        guard weeklyPushEnabled, accounts.isEmpty == false else { return }
        // 档位驱动（U3）：洞察档 =「只看不说」→ 每日简报也不推。
        // 此前「自主授权」里的 insight/reminder 档位没有任何打扰路径读它。
        guard autonomy.level(for: .insight) != .observe else { return }
        let key = "yuzhang.lastNotify.day"
        let today = Int(Date().timeIntervalSince1970 / 86_400)
        if !force, UserDefaults.standard.integer(forKey: key) == today { return }

        // **发布门**（B-40/B-43）：通知里的一句话是"发布给用户的结论"，
        // 数据不完整时不该发确定性数字。放在最前面，AI 与规则两条路共用同一道门。
        let trustSnapshot = financialSnapshot.flatMap {
            ($0.ledgerVersion == ledgerVersion && $0.ledgerGeneration == ledgerGeneration) ? $0 : nil
        }
        let verdict = FinancialConclusionGate.verdict(for: trustSnapshot?.completeness ?? .unknown)
        guard verdict.allowsAnyConclusion else {
            YuzhangLog.info("账本数据不完整，今日提醒不发布数字")
            return
        }

        // 优先用 AI 洞察：它看过分类构成/目标/订阅/预测，可能发现规则阈值看不见的事；
        // 没有 AI（未配置/模型判断"没什么值得说"）才退回确定性简报。
        let message: (title: String, body: String?)
        if let insight = aiInsight {
            message = (insight.headline, insight.detail)
        } else {
            let recurring = RecurringEngine.detect(transactions: transactions, categories: categories, currency: .cny, reference: Date())
            let goals = (try? await store?.fetchGoals()) ?? []
            let brief = BriefEngine.brief(
                transactions: transactions, goals: goals, recurring: recurring,
                // 每日简报的"本月"同样走唯一实现（手写会漏掉此刻，与首页/Ask 不一致）
                current: currentMonthToDateInterval(reference: Date(), calendar: calendar),
                baseline: DateInterval(start: calendar.date(byAdding: .month, value: -1, to: calendar.date(from: calendar.dateComponents([.year, .month], from: Date())) ?? Date()) ?? Date(), duration: 30 * 86_400),
                currency: .cny, timeZone: timeZone, reference: Date()
            )
            // 规则简报没有重点就不打扰（"今天没什么事"不值得推一条通知）。
            guard let primary = brief.items.first(where: { $0.tier == .primary }) else { return }
            message = (primary.headline, primary.detail)
        }
        // 数据不完整时不给确定的断言（"（数据不完整）"前缀比不推更诚实）。
        let headline = verdict.allowsAssertiveNumbers ? message.title : "（数据不完整）" + message.title
        let port = UserNotificationReminderPort()
        do {
            // 推在下一次 9:00，而不是"用户打开 App 后 60 秒"——
            // 后者会在用户正看着屏幕时打扰他（首页同一张卡上已经有这条内容），
            // 深夜打开也会立刻弹。固定时点 + 固定标识符（同一天只留一条，重开覆盖）。
            let fireDate = DailyBriefSchedule.nextFireDate(from: Date(), calendar: calendar)
            try await port.scheduleDailyBrief(
                title: headline,
                body: verdict.allowsAssertiveNumbers ? message.body : nil,
                at: fireDate, identifier: "yuzhang.daily-brief"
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
    /// 事件表是否已随刷新（一致读）进入内存；`private(set)` 便于 @testable 测试观察。
    private(set) var eventsLoaded = false

    // MARK: - 智能快照（引擎 → 产品的可见层）

    /// 首页 AI 发现（BriefEngine）
    private(set) var brief: Brief?

    /// 每日洞察（AI reasoning pass 的产物）：**AI 自己挑的那一件**最值得说的事。
    /// nil = 没有 AI 通道 / 模型认为"没什么值得打扰" / 防火墙拒了 → 回落 `brief`。
    private(set) var aiInsight: DailyInsight?
    /// 洞察引用的事实包（供"依据"展开；也是审计时回答"它当时看到了什么"）。
    private(set) var aiInsightFacts: InsightFacts?
    /// 已生成洞察的缓存键（日期 + 账本版本）：同一天同一版本不重复调模型。
    /// 免费额度 rpm=10，这个缓存不是优化，是可用性。
    private var aiInsightCacheKey: String?

    /// 可执行提议（ActionProposal）：AI 措辞 + 确定性候选。
    /// 只有用户点「冲销这笔」才会写账本；AI 从不直接改账。
    private(set) var aiProposal: ActionProposalMessage?
    /// 候选全集（界面据此找到 target/keep 的 id，AI 只给 proposalID）。
    private(set) var aiProposalCandidates: [ProposedAction] = []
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
    /// 展开了明细的那几笔草稿（用户点"看明细"才展开——默认折叠，
    /// 因为记账主路径要快，明细是**想核对时**才看的东西）。
    var expandedSplitDraftIDs: Set<UUID> = []
    /// 待报销合计与笔数（账本现算；用于首页提示"不然会忘"）。
    /// 联通测试状态（真实发一次最小请求，不是配置检查）。
    private(set) var connectionTestInFlight = false
    private(set) var connectionTestVerdict: String?
    private(set) var connectionTestPassed = false
    private(set) var reimbursementOutstandingMinor: Int64 = 0
    private(set) var reimbursementOutstandingCount: Int = 0
    /// 本轮 Control Tower 结果（候选/判决/注意力消耗/Negative Assurance）
    private(set) var controlTower: ControlTowerResult?
    /// 下一次评估的**真实触发原因**（审计用）。warrantsEvaluation=false 的触发
    /// （transactionRecorded/goalChanged 等）按冻结设计合并进下一次全量评估——
    /// 这里记下语义原因，评估时消费并落进塔的决策留档。
    private var pendingTowerTrigger: ControlTowerTrigger?
    /// 无值得打扰之事时的明确结论
    private(set) var noActionHeadline: String?
    /// Episode → 干预记录 ID（结果回流用）
    private var interventionIDs: [String: String] = [:]

    /// 实现已抽到 `AppPresentation`（Product 层，可测）——
    /// 那里有测试**遍历全部真实来源**，断言每个都有自己独立的图标
    /// （实测抓到过：`budget` 没映射，落到与"未知来源"相同的默认图标）。
    static func icon(for source: String) -> String {
        AppPresentation.icon(forCandidateSource: source)
    }

    /// 实现已抽到 `AppPresentation`（那里**穷举 enum、不用 default**，
    /// 以后加优先级档位时编译器会提醒，而不是静默落进默认色）。
    static func tint(for priority: PriorityLevel) -> String {
        AppPresentation.tintName(for: priority)
    }

    /// 实现已抽到 `AppPresentation`（那里注入时区，跨时区不会显示成前一天）。
    static func shortLabel(_ date: Date) -> String {
        AppPresentation.shortDateLabel(date)
    }

    /// 改目标（名称/金额/截止日）。此前目标**只能创建**——写错金额就永远卡住，
    /// 而错误的目标会持续参与决策硬门槛与"每月需存"。
    @MainActor
    func updateGoal(_ goal: GoalDefinition, name: String, targetYuan: Int64, deadline: Date?) async {
        guard let store = readyStore() else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            notice("目标名不能为空", isError: true)
            return
        }
        guard targetYuan > 0 else {
            notice("目标金额要大于 0", isError: true)
            return
        }
        // 键盘输入可以是任意长度：整数 `* 100` 溢出会 trap（Release 真崩溃）。
        guard let targetMinor = YuanConversion.minorUnits(fromYuanInt: targetYuan) else {
            notice("金额太大了，请输入一个实际的目标金额。", isError: true)
            return
        }
        do {
            _ = try await store.updateGoal(
                id: goal.id, name: trimmed, targetMinor: targetMinor, deadline: deadline
            )
        } catch {
            notice("保存目标失败：\(ErrorCopy.message(for: error))", isError: true)
            return
        }
        notice("已更新「\(trimmed)」")
        pendingTowerTrigger = .goalChanged
        await refresh()
    }

    /// 删除目标。
    @MainActor
    func deleteGoal(_ goal: GoalDefinition) async {
        guard let store = readyStore() else { return }
        do { try await store.deleteGoal(id: goal.id) }
        catch {
            notice("删除目标失败：\(ErrorCopy.message(for: error))", isError: true)
            return
        }
        notice("已删除目标「\(goal.name)」")
        pendingTowerTrigger = .goalChanged
        await refresh()
    }

    /// 用户对一条干预的回应（记录结果回流：Intervention Precision 的度量基础）。
    @MainActor
    func respond(to item: WorkItem, outcome: InterventionOutcome) async {
        // **不要再 `guard … else { return }`**：那是"点了没反应"的直接原因。
        // 有些条目（例如"待报销"提示）是**由账本现算出来的**，没有对应的干预记录，
        // 于是旧写法在第一个 guard 就静默返回——用户点了两个按钮都毫无变化。
        // 现在把"该做什么"交给可测的纯函数（`WorkQueueResponder`），
        // 它保证任何一次回应**至少做一件用户能感知的事**。
        let actions = WorkQueueResponder.actions(
            for: item.id, episodeKey: item.episodeKey,
            interventionID: interventionIDs[item.episodeKey], outcome: outcome
        )
        for action in actions {
            switch action {
            case .recordOutcome(let id, let outcome):
                // 这是用户亲自表达的反馈（"知道了/不用了"）——失败必须说话，
                // 否则"我点过了它又来问"（回流数据缺失会让精确度指标失真）
                do {
                    try await store?.recordInterventionOutcome(id: id, outcome: outcome.rawValue, at: Date())
                } catch {
                    notice("这条反馈没记上：\(ErrorCopy.message(for: error))", isError: true)
                }
            case .removeFromQueue(let itemID):
                workQueue.removeAll { $0.id == itemID }
                // 由账本现算的提醒（"待报销"）要**记住这次表态**，
                // 否则刷新一次它又冒出来——用户会以为"点了根本没用"。
                if item.episodeKey == "reimbursement" { dismissReimbursementCard() }
            case .acknowledgeWithoutRecord:
                break   // 提示在下面统一给（避免同一动作说两遍）
            case .advanceEpisode(let episodeKey, let state):
                // 用户表态 = 这件事有了结论 → Episode 落到终态（审计事实）。
                // 决策透明页据此显示「已处理 / 已忽略」，而不是永远停在"在观察"。
                try? await store?.upsertEpisode(EpisodeRecord(
                    id: UUID().uuidString, key: episodeKey, title: item.title,
                    state: state.rawValue, priority: item.priority, updates: 1,
                    openedAt: Date(), lastTransitionAt: Date()
                ))
            }
        }
        if outcome == .dismissed {
            notice("好，不再提醒这一条。")
        } else if outcome == .acted {
            notice("记下了。")
        }
    }

    /// 用户已经看过并处理了"待报销"提示 → 在待报销集合变化之前不再重复弹出。
    ///
    /// 为什么必须持久化：这个提示是**每次刷新时由账本现算**再插入队列的，
    /// 不记住表态的话，下一次 `refresh()` 就会把它重新插回来——
    /// 表现就是"我点了「不用了」，它又出现了"。
    private func dismissReimbursementCard() {
        let key = "yuzhang.reimbursement.dismissedSignature"
        UserDefaults.standard.set(reimbursementSignature, forKey: key)
    }

    /// 当前待报销集合的"指纹"（实现与判定都在 `ReimbursementCardVisibility`，那里可测）。
    var reimbursementSignature: String {
        ReimbursementQuery.signature(of: transactions)
    }

    private var outstandingReimbursementIDs: [UUID] {
        // 口径收敛到 `ReimbursementQuery`（唯一实现），与存储层同一份。
        ReimbursementQuery.outstanding(in: transactions).map { $0.id.rawValue }
    }

    /// 这次该不该显示"待报销"提示。
    var shouldShowReimbursementCard: Bool {
        ReimbursementCardVisibility.shouldShow(
            outstandingIDs: outstandingReimbursementIDs,
            dismissedSignature: UserDefaults.standard.string(
                forKey: "yuzhang.reimbursement.dismissedSignature"
            )
        )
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
    /// 行为画像标签（PersonalModelModulesBuilder：消费弹性 / 风险姿态 / 财务身份 /
    /// 注意力偏好 / 储蓄行为 / 预测校准度）。此前算完即弃（`_ =`）——用户永远看不到
    /// 这 11 个模块。数据不足的模块本身不产出 label（nil 语义），不编造。
    private(set) var personalModelModules: [String: String] = [:]
    /// 商户名查表（账本页「消费去向」排行用）
    private(set) var merchantNames: [MerchantID: String] = [:]
    /// 分类预算（记录 + 执行状态）
    private(set) var categoryBudgets: [CategoryBudget] = []
    private(set) var budgetStatuses: [CategoryBudgetStatus] = []
    /// **自动建议的预算**（按你的历史消费 + 目标月供算出）。
    ///
    /// 为什么默认就有：此前每个分类的上限都要用户手填——而用户既不知道合理数是多少
    /// （填高了没约束、填低了天天报警），又得逐个填一遍。
    /// 现在默认给建议，用户只需核对与采纳；写入仍走唯一的 `setCategoryBudget`。
    private(set) var budgetSuggestionPlan: BudgetSuggestionPlan?
    /// **主动提醒**（分类环比异常 / 额度撑不到月底 / 垫款该报了）。
    ///
    /// 与"工作队列"不同：这些是**当前事实**，不需要用户确认——
    /// 条件消失（月底过了、报了销、调了额度）它自己就不见了。
    /// 所以刻意**不给"知道了"按钮**：给了又会变成"点了没反应"那类问题。
    private(set) var proactiveNudges: [ProactiveNudge] = []

    /// 采纳一条预算建议（写入仍走唯一的 `setCategoryBudget`）。
    @MainActor
    func adoptBudgetSuggestion(_ suggestion: BudgetSuggestion) async {
        await setCategoryBudget(categoryID: suggestion.categoryID, monthlyMinor: suggestion.suggestedMinor)
        notice("已采纳「\(suggestion.categoryName)」每周期的 \(MoneyText.format(minor: suggestion.suggestedMinor)) 额度")
    }

    /// 一键采纳全部建议。
    ///
    /// 这是把"逐个手填"变成"核对一次"的关键动作；采纳的数量如实报告，
    /// 而不是笼统说"已设置"（用户要知道到底动了几项）。
    @MainActor
    func adoptAllBudgetSuggestions() async {
        guard let plan = budgetSuggestionPlan, !plan.suggestions.isEmpty else {
            notice("现在还没有可采纳的建议——多记一两个月消费，或先设一个目标。")
            return
        }
        for suggestion in plan.suggestions {
            await setCategoryBudget(categoryID: suggestion.categoryID, monthlyMinor: suggestion.suggestedMinor)
        }
        notice("已按建议设置 \(plan.suggestions.count) 个分类的额度（合计 \(MoneyText.format(minor: plan.totalSuggestedMinor))）")
    }

    /// 设置分类预算。用**分**为单位（避免"元"与"分"在调用方来回换算出错）。
    func setCategoryBudget(categoryID: CategoryID, monthlyMinor: Int64?) async {
        await setCategoryBudget(categoryID, monthlyYuan: monthlyMinor.map { $0 / 100 })
    }

    /// 设置/清除某分类的月预算（账本页交互入口）。
    func setCategoryBudget(_ categoryID: CategoryID, monthlyYuan: Int64?) async {
        guard let store = readyStore() else { return }
        // 用户发起的写入**不许 try? 吞失败**：失败要说话（曾因静默吞掉，出现"我明明设了预算"的投诉）
        do {
            try await store.setCategoryBudget(categoryID: categoryID, monthlyMinor: monthlyYuan.map { $0 * 100 })
        } catch {
            notice("保存预算失败：\(ErrorCopy.message(for: error))", isError: true)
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
    /// V5 已验证节省（订阅停止扣款且账本证实）。
    private(set) var verifiedSavings: [VerifiedSaving] = []
    /// 收入建模（IncomeModelEngine）
    private(set) var incomeModel: IncomeModel?
    /// 统一财务智能快照（审计 P1-1）：财务页四层只读这一份（收入 / 支出结构 / 承诺 /
    /// 三条现金路径 / 风险 / 多目标），绑定账本版本与完整性。
    private(set) var intelligenceSnapshot: LedgerIntelligenceSnapshot?
    /// 预测校准记分卡（审计 P1-10）：只吃**已到期并回填**的留痕。
    private(set) var forecastScorecard: ForecastScorecard?
    /// 校准后的支出预测（区间按覆盖率放宽、中位数按偏差收缩）。
    private(set) var calibratedForecast: CalibratedForecast?
    /// 预测留痕（最近 180 条）。
    private(set) var forecastRecords: [ForecastRecord] = []
    /// 债务优化对比（审计 P1-9）：雪崩 / 雪球 / 只还最低，省多少利息、早几个月。
    private(set) var debtOptimization: DebtEngine.DebtOptimizationOutcome?
    /// 本周回顾（WeeklyReviewEngine，按需拉取）
    ///
    /// 返回 nil = **账本不完整**，不给周报（周报里有真金额，和情景/时间线一样
    /// 必须走已验证视图）。界面据此显示"数据不完整"，而不是一份残缺账本算出的错周报。
    func weeklyReview() -> WeeklyReview? {
        guard let view = verifiedLedgerView else { return nil }
        return WeeklyReviewEngine.weekly(
            view: view, goals: goalProgress.map(\.goal),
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
                merchantNames: backup.merchantNames ?? [:],
                personalization: backup.personalization
            )
            await refresh()
            // 恢复语义会作废旧留痕（含 import_batches）——记录要跟着变，别显示已失效的历史
            await loadImportHistory()
            // 文案下沉 Product（RestoreOutcomeCopy，可测）：多分支 + 诚实口径
            // （部分恢复不许说"恢复完成"、静默副作用必须报）——原来零测试。
            return RestoreOutcomeCopy.message(RestoreOutcomeCopy.Input(
                isPartial: report.isPartial,
                insertedTotal: report.insertedTotal,
                skippedTotal: report.skippedTotal,
                transactionsInserted: report.transactionsInserted,
                transactionsExisting: report.transactionsExisting,
                backupTransactionCount: backup.transactions.count,
                inconsistencies: report.inconsistencies,
                staleTracesCleared: report.staleTracesCleared,
                personalizationRestored: report.personalizationRestored
            ))
        } catch {
            return "恢复失败：\(error)"
        }
    }

    /// 编辑一笔交易（金额/类型/分类/账户/日期/备注）。
    /// 语义：原子地「冲销原记录 + 按新值重记一笔」——用户看到一次编辑，
    /// 账本历史保持可追溯（不是原地改写）。
    @MainActor
    func amendTransaction(_ transactionID: TransactionID, to amendment: TransactionAmendment) async {
        guard let store = readyStore() else { return }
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

    /// U5 校正外币入账金额（银行实际入账 ≠ 中间价折算时）。
    /// 效应金额变了 = 账本事实变了 → 推进金融版本，统计与余额随之刷新。
    func correctEffectAmount(_ transactionID: TransactionID, correctedMinor: Int64) async {
        guard let store = readyStore() else { return }
        do {
            try await store.correctEffectAmount(transactionID: transactionID, correctedMinor: correctedMinor)
            detailTransaction = nil
            cachedEvents = []
            eventsLoaded = false
            await refresh()
            await ensureFinancialStateLoaded()
            notice("已校正入账金额")
        } catch {
            session.fail("校正失败：\(error)")
        }
    }

    /// 更正一笔记录（删除/冲销）。更正会推进 LedgerVersion → 触发全量刷新
    /// （统计、曲线、预算、控制塔全部随之更新）。
    @MainActor
    func correct(transactionID: TransactionID, mode: CorrectionMode, reason: String) async {
        guard let store = readyStore() else { return }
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
        // **账本不干净 → 只写降级快照**（C-45/B-43）：小组件不发布金额。
        guard verifiedLedgerView != nil else {
            WidgetSnapshotStore.write(WidgetSnapshot.degraded(
                ledgerVersion: ledgerVersion, ledgerGeneration: ledgerGeneration,
                updatedAt: clock.now()
            ))
            return
        }
        guard let state = homeState else { return }
        let safeText: String
        var safeIsApproximate: Bool?
        switch state.safeToSpend {
        case .exact(let minor):
            // 确定值**不加"约"**（C-04）：估算与事实在小组件上必须可区分。
            safeText = YZMoney.format(minor: minor, approximate: false)
            safeIsApproximate = false
        case .approximate(let minor):
            safeText = YZMoney.format(minor: minor, approximate: true)
            safeIsApproximate = true
        case .unavailable:
            safeText = "—"
            safeIsApproximate = nil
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
        // 完整性随快照一起写出去（B-43）：小组件据此标注"暂定/数据不完整"，
        // 而不是把不完整账本算出来的数字当现状展示。
        let widgetTrustSnapshot = financialSnapshot.flatMap {
            ($0.ledgerVersion == ledgerVersion && $0.ledgerGeneration == ledgerGeneration) ? $0 : nil
        }
        let snapshot = WidgetSnapshot(
            safeToSpendText: safeText,
            monthSpentText: YZMoney.format(minor: state.monthSpentMinor),
            monthProgressPercent: progress,
            healthText: sheet.map { sheet in
                // 与财务状态卡同口径：有外币折算就显示"含外币折算"的合计，
                // 否则卡片和小组件会显示两个不同的净值（用户会以为其中一个错了）。
                let includesForeign = sheet.foreignConvertedAssetsMinor > 0
                    || sheet.foreignConvertedLiabilitiesMinor > 0
                return "净值 " + YZMoney.format(
                    minor: includesForeign ? sheet.netWorthIncludingForeignMinor : sheet.netWorthMinor
                )
            } ?? "数据不足",
            updatedAt: clock.now(),
            budgetAlert: alert,
            dataCompleteness: widgetTrustSnapshot?.completeness.rawValue,
            safeToSpendIsApproximate: safeIsApproximate,
            ledgerVersion: ledgerVersion,
            ledgerGeneration: ledgerGeneration
        )
        // **7 天趋势**（scheme v2）：沿用历史点 + 追加/覆盖当天点。
        // 只在有确定数字时记录（"—"不该进趋势）；读旧快照用"不设保鲜期"，
        // 因为趋势就是跨天历史，不能因为它"旧"就丢掉。
        var withTrend = snapshot
        if let previousTrend = WidgetSnapshotStore.read(freshnessWindow: .infinity).snapshot?.safeToSpendTrend {
            withTrend = withTrend.replacingTrend(previousTrend)
        }
        if let approximate = safeIsApproximate {
            let day = appCalendar.startOfDay(for: clock.now())
            withTrend = withTrend.appendingTrendPoint(
                WidgetSnapshot.TrendPoint(day: day, text: safeText, approximate: approximate),
                calendar: appCalendar
            )
        }
        WidgetSnapshotStore.write(withTrend)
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
        // 刷新已把事件带回来了（见 refresh），正常路径不会进这里；
        // 进入条件仍按 `eventsLoaded` 判断（而不是"缓存为空"）——否则读取失败无法被标记（B-39）。
        guard let store, !eventsLoaded else { return }
        do {
            cachedEvents = try await store.fetchEvents()
            eventsLoaded = true
            eventsLoadFailed = false
        } catch {
            // **读取失败不能变成"没有事件"**（B-39）：资产负债表/净值历史会静默归零。
            // 保留上一次成功的事件表，并标记失败——界面据此提示"数字不完整"。
            eventsLoadFailed = true
            notice("账目明细读取失败，资产负债表暂用上次成功的数据（不是空的）。", isError: true)
        }
    }

    /// 账目明细读取是否失败（失败时资产负债表/净值历史不是最新，也可能为空）。
    private(set) var eventsLoadFailed = false

    /// 启动自检发现的不一致摘要（nil = 干净）。设置页/诊断页可展示。
    private(set) var integrityIssueSummary: String?

    /// **本次刷新里没读出来的数据**（审计：读失败不能变成"看似正常"）。
    /// 非空时数据质量一栏如实说"有 N 项数据没能读出来"，而不是显示"未发现问题"。
    private(set) var dataReadFailures: Set<String> = []

    /// 读账本/智能层数据——失败时**不假装为空**：记日志 + 登记（数据质量一栏可见），返回 fallback 只为不崩。
    /// 与各处原有的"保留上一份成功值"回退（B-39）兼容：回退照旧，但失败不再无声。
    @MainActor
    func readLedger<T>(_ what: String, fallback: T, _ body: () async throws -> T) async -> T {
        do {
            return try await body()
        } catch {
            YuzhangLog.warning("读取「\(what)」失败：\(error)")
            dataReadFailures.insert(what)
            return fallback
        }
    }

    /// 同上，可选版本（失败 → nil，由调用方决定保留旧值还是跳过）。
    @MainActor
    func readLedgerOptional<T>(_ what: String, _ body: () async throws -> T?) async -> T? {
        do {
            return try await body()
        } catch {
            YuzhangLog.warning("读取「\(what)」失败：\(error)")
            dataReadFailures.insert(what)
            return nil
        }
    }

    /// **仅供 @testable 测试**：强制下次 `loadEventsIfNeeded()` 重新读（模拟"重新进账本页"）。
    /// **不清缓存**：失败路径的契约是"保留上一次成功的事件表"（B-39），
    /// 清空会让"失败后仍是旧数据而不是空"这条无法验证。
    func reloadEventsForTesting() {
        eventsLoaded = false
    }

    /// 资产负债表就绪后计算（首页/我的页共用；事件表是重活，只在需要时加载）。
    private(set) var sheet: BalanceSheet?

    // MARK: - S1 执行信封（PRD v3：代理的"手"）

    /// 待决决策卡（最多 1 张 —— 注意力预算，INV-19/23）。
    private(set) var actionInbox: [ActionEnvelope] = []
    /// 最近动作历史（含已办/失败/过期/撤销），Me 的"它做过什么"用。
    private(set) var actionHistory: [ActionEnvelope] = []
    /// 最近一次"已办"（首页给「可撤销」入口）。
    private(set) var lastVerifiedAction: ActionEnvelope?
    /// 最近一个"待核对"的动作（结果未知：读回异常 / 进程中断后恢复）。
    /// 首页必须给它一张卡——这是账务上唯一还需要人动手结案的东西，不能只在日志里。
    private(set) var actionNeedingReview: ActionEnvelope?
    /// 首页决策卡（**经 ControlTower 仲裁后**选出的那 1 个动作候选；nil = 今天不说）。
    private(set) var homeDecisionEnvelope: ActionEnvelope?
    /// 首页「本周关注」：塔已仲裁、非动作候选，最多 2 条（INV-19：1 主 + ≤2 次）。
    private(set) var attentionSecondaryPlans: [InterventionPlan] = []
    /// 候选 id → 信封（把塔的决定映射回动作，渲染成决策卡）。
    private var actionEnvelopeByCandidateID: [String: ActionEnvelope] = [:]
    /// S5：数据质量 / 代理可靠性 / 财务改善 三个面板（全部可复核）。
    private(set) var dataQuality: DataQualityReport?
    private(set) var agentReliability: AgentReliabilityReport?
    private(set) var financialImprovement: FinancialImprovementReport?
    /// YuZhang 2.0：财务阶段（决定代理"下一步"优先级）与成长等级（非游戏化）。
    private(set) var financialStage: FinancialStageAssessment?
    private(set) var journeyProgress: JourneyProgress?
    /// 动作结果统计（S3 回流：降权/降级/周结算的数据源）。
    private(set) var actionOutcomeStats = ActionOutcomeStats(byCapability: [:])
    /// C12-B：负债条款、组合快照与还债规划（负债是一等实体，账本仍是现金流真相）。
    private(set) var liabilityTerms: [LiabilityTerms] = []
    private(set) var liabilityPortfolio: LiabilityPortfolioSnapshot?
    /// 每张负债卡最近的已归档账单（C12-B v3）。
    private(set) var liabilityStatements: [AccountID: [LiabilityStatement]] = [:]
    private(set) var debtPayoffPlan: DebtPayoffPlan?
    /// 每月可拿出来还债的预算（分；0 = 未设置）。
    private(set) var debtBudgetMinor: Int64 = Int64(UserDefaults.standard.integer(forKey: "yuzhang.debt.budget.v1"))
    private(set) var debtStrategy: DebtPayoffStrategy = DebtPayoffStrategy(
        rawValue: UserDefaults.standard.string(forKey: "yuzhang.debt.strategy.v1") ?? ""
    ) ?? .avalanche
    /// C1：换汇成本归因（银行实际入账 vs 参考汇率折算的差额）。
    private(set) var fxCostAttribution: FXCostAttribution?
    /// C2：授权升降级建议（仅建议；一键应用可撤销）。
    private(set) var autonomyTierSuggestions: [AutonomyTierSuggestion] = []
    /// S6：财务教育推荐（阶段化、可执行、不推销；已读不再推）。
    private(set) var educationLessons: [EducationLesson] = []
    private(set) var educationDisclaimer: String = FinancialEducationCatalog.disclaimer
    /// 已读课程（UserDefaults 持久化；换设备不迁移）。
    private static let educationReadKey = "yuzhang.education.read.v1"
    /// S6：事件队列 + 常驻运行时（写入后的事件先落库，崩了下次启动继续）。
    private var eventRuntime: DomainEventRuntime?
    /// 已入队过事件的账本版本（去重；防止同一版本重复发布）。
    private var publishedLedgerVersion: Int64 = -1
    /// 本周运营结算（S3：代理做了什么/省了多少/错在哪）。
    private(set) var weeklyOpsReview: WeeklyOpsReview?
    /// "为什么这次不问你了"的可解释条目（收回的记忆 + 被降级的能力）。
    private(set) var actionExplanations: [String] = []
    /// 被用户硬偏好否决、因此没有出现的提议原因（诚实展示"我没提"）。
    private(set) var suppressedActionReasons: [String] = []
    /// 已验证取消的订阅年化总省下（账本证实；S2 结果导向）。
    private(set) var cancellationVerifiedAnnualMinor: Int64 = 0
    /// 取消后又出现扣款的订阅（"取消没生效"要提醒）。
    private(set) var chargedAgainCancellations: [SubscriptionCancellation] = []
    /// 最近信封的审计链（Me 的"它做过什么"用；key = 信封 id）。
    private(set) var actionAuditByEnvelope: [UUID: [ActionAuditEntry]] = [:]
    private var actionRunner: ActionEnvelopeRunner?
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
        Task { await refreshForeignRatesForNetWorth() }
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
                    monthlyMinor: SafeInt64.convertingSaturating(monthly.rounded()),
                    nextCharge: series.nextExpectedAt)
        }
        .sorted { $0.nextCharge < $1.nextCharge }
    }

    /// 收回一条**长期记忆**（偏好/行为模式）。撤销标注 revoked 而不是物理删除——
    /// 审计要能回答"曾学到过什么、何时被收回"；同时它会进 revokedKeys，避免被重新学回来。
    @MainActor
    func revokeMemory(_ item: MemoryItem) async {
        guard let store = readyStore() else { return }
        do { try await store.revokeMemoryItem(key: item.key) }
        catch { notice("收回失败：\(ErrorCopy.message(for: error))", isError: true); return }
        notice("已收回「\(item.value)」，以后不会再自动学它")
        await refresh()
    }

    /// 撤销一条学习（Trust：用户可收回 AI 学到的东西）。
    ///
    /// 与 `revokeMemory` 一样必须**失败即说话**：此前这里用 `try?` 吞掉写失败，
    /// 用户点了"撤销"、界面刷新后映射还在，只会认为"这个功能是假的"——
    /// 而"能收回 AI 学到的东西"是本产品对用户的核心承诺之一。
    @MainActor
    func forgetMapping(_ merchant: String) async {
        guard let store = readyStore() else { return }
        do {
            try await store.clearMerchantMapping(named: merchant)
        } catch {
            notice("撤销失败：\(ErrorCopy.message(for: error))", isError: true)
            return
        }
        notice("已撤销「\(merchant)」，下次会重新按内容判断")
        await refresh()
    }

    /// 单账户当前余额的展示串；nil = 算不出来（账本不完整/事件未加载）。
    ///
    /// **不再退回期初余额**（C-45/B-23）：期初是"记账起点的假设"，不是"现在有多少钱"。
    /// 拿它冒充当前余额，用户会以为账户里真有这些钱。
    ///
    /// 按账户自己的币种渲染（`minorUnitScale`）：此前换算成元再套 ¥，
    /// 于是日元账户 150,000 最小单位（= ¥150,000）在「我的」页显示成「¥1,500」——
    /// 既是错的数字，也是错的符号（人民币符号冒充日元）。
    @MainActor
    func formattedBalance(for account: Account) -> String? {
        guard let verifiedEvents,
              let state = try? FinancialStateEngine.replayVerified(verifiedEvents, accounts: accounts),
              let balance = state.balance(of: account.id) else {
            return nil
        }
        return MoneyText.format(
            minor: balance.minorUnits,
            currencyCode: account.currency.rawValue,
            minorUnitScale: account.currency.minorUnitScale
        )
    }

    /// 账户余额分布（Ledger 重放派生，刷新时缓存）。
    @MainActor
    struct AccountBalanceView: Identifiable {
        let id: AccountID
        let name: String
        let yuan: Double
    }

    func accountBalances() -> [AccountBalanceView] {
        guard let verifiedEvents,
              let state = try? FinancialStateEngine.replayVerified(verifiedEvents, accounts: accounts)
        else {
            return []
        }
        return accounts.compactMap { account in
            guard let balance = state.balance(of: account.id) else { return nil }
            return AccountBalanceView(id: account.id, name: account.name, yuan: Double(balance.minorUnits) / 100)
        }
    }

    /// 对账入口：用户只声明"这个账户实际余额是多少"，差额方向由系统算。
    /// 返回给界面的一句话必须区分「记了」「本来就对」「没记成」三种结局。
    @MainActor
    func calibrateBalance(accountID: AccountID, expectedYuanText: String) async -> String {
        guard let api else { return "存储未就绪，稍后再试" }
        guard let yuan = Double(expectedYuanText.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)),
              yuan > 0 else {
            return "实际余额要填一个大于 0 的数"
        }
        guard let expectedMinor = YuanConversion.minorUnits(fromYuan: yuan) else {
            return "余额数字太大了，请检查是否输错"
        }
        do {
            switch try await api.calibrateBalance(accountID: accountID, expectedMinor: expectedMinor) {
            case .alreadyAccurate(let balance):
                await refresh()
                return "已对平（系统算的就是 \(MoneyText.format(minor: balance))，没有记新账）"
            case .recorded(let delta, _, _):
                await refresh()
                let signed = MoneyText.format(minor: abs(delta))
                return delta > 0
                    ? "已按实际余额校准：补记 \(signed)（账本里是一笔「余额校准」，不算支出）"
                    : "已按实际余额校准：核减 \(signed)（账本里是一笔「余额校准」，不算收入）"
            }
        } catch {
            return "校准没记成：\(ErrorCopy.message(for: error))"
        }
    }

    /// V10：拉取外币账户的折算汇率（1 单位原币 = ? 单位人民币），供资产负债表折算。
    ///
    /// 只发**货币对**、不含任何账目（与外币记账时的隐私口径一致）。
    /// 拿不到汇率的币种就不折算——`BalanceSheet` 会把它列进 `foreignUnconvertedCurrencies`，
    /// 编一个汇率等于制造第二个真相（INV-02）。
    @MainActor
    func refreshForeignRatesForNetWorth() async {
        guard let fxProvider, !foreignRateRefreshInFlight else { return }
        let currencies = Set(
            accounts.filter { $0.status == .active && $0.currency != .cny }.map(\.currency)
        )
        guard !currencies.isEmpty else {
            if !foreignRatesForNetWorth.isEmpty {
                foreignRatesForNetWorth = [:]
                sheet = balanceSheet()
            }
            return
        }
        foreignRateRefreshInFlight = true
        defer { foreignRateRefreshInFlight = false }
        var table: [CurrencyCode: Decimal] = [:]
        for currency in currencies {
            if let rate = await fxProvider.rate(from: currency, to: .cny), rate > 0 {
                table[currency] = rate
            }
        }
        guard table != foreignRatesForNetWorth else { return }
        foreignRatesForNetWorth = table
        // 汇率到位后**重算报表**：否则卡片会一直显示"不含外币"的净值直到下次刷新。
        sheet = balanceSheet()
        // 小组件快照也要跟着重写：否则卡片（含外币）与小组件（不含）会显示两个净值。
        writeWidgetSnapshot()
    }

    // MARK: - C12-B 负债（条款 → 快照 → 还债规划）

    @MainActor
    private func refreshLiabilities() async {
        guard let store else { return }
        let terms = await readLedger("负债条款", fallback: []) { try await store.fetchLiabilityTerms() }
        liabilityTerms = terms
        let balances = financialSnapshot?.balances ?? [:]
        let currencies = Dictionary(
            accounts.map { ($0.id, $0.currency) }, uniquingKeysWith: { first, _ in first }
        )
        let portfolio = LiabilityEngine.portfolio(
            terms: terms, balances: balances, now: clock.now(), calendar: calendar,
            currencies: currencies
        )
        liabilityPortfolio = portfolio
        // 账单留档：把最近两个已结束周期落库（只补缺，不覆盖已归档期）
        var statementsByAccount: [AccountID: [LiabilityStatement]] = [:]
        for item in terms where item.statementDay != nil {
            let existing = await readLedger("负债账单", fallback: [LiabilityStatement]()) {
                try await store.fetchLiabilityStatements(accountID: item.accountID, limit: 24)
            }
            let existingStarts = Set(existing.map(\.periodStart))
            let built = LiabilityStatementArchiver.buildStatements(
                terms: item, transactions: transactions,
                now: clock.now(), calendar: calendar, count: 2
            )
            for statement in built where !existingStarts.contains(statement.periodStart) {
                do {
                    try await store.saveLiabilityStatement(statement)
                } catch {
                    // 派生数据写失败不阻断刷新；但要留痕，下次刷新会重试。
                    YuzhangLog.warning("账单留档写入失败（下次刷新重试）：\(error)")
                }
            }
            statementsByAccount[item.accountID] = await readLedger("负债账单", fallback: existing) {
                try await store.fetchLiabilityStatements(accountID: item.accountID, limit: 6)
            }
        }
        liabilityStatements = statementsByAccount
        await scheduleLiabilityReminders()
        let aprByAccount = Dictionary(
            terms.map { ($0.accountID, $0.aprBps) }, uniquingKeysWith: { first, _ in first }
        )
        // 债务优化对比（审计 P1-9）：雪崩 / 雪球 / 只还最低——省多少利息、早几个月。
        // 没有预算也照算（额外还款 0 = 只还最低的基线），只是不显示"省多少"。
        let obligations = portfolio.liabilities.filter { $0.outstandingMinor > 0 && $0.currency == .cny }.map { snapshot in
            DebtEngine.DebtObligation(
                name: accountNameForSnapshot(snapshot.accountID),
                balanceMinor: snapshot.outstandingMinor,
                annualRatePercent: Double(aprByAccount[snapshot.accountID] ?? 0) / 100,
                minimumPaymentMinor: snapshot.minimumPaymentDueMinor
            )
        }
        let minimums = obligations.reduce(Int64(0)) { $0 + max(0, $1.minimumPaymentMinor) }
        debtOptimization = obligations.isEmpty ? nil : DebtEngine.optimize(
            debts: obligations, extraMonthlyMinor: max(0, debtBudgetMinor - minimums)
        )
        if debtBudgetMinor > 0 {
            let inputs = portfolio.liabilities.map { snapshot in
                DebtPayoffInput(
                    accountID: snapshot.accountID,
                    outstandingMinor: snapshot.outstandingMinor,
                    aprBps: aprByAccount[snapshot.accountID] ?? 0,
                    minimumPaymentMinor: snapshot.minimumPaymentDueMinor
                )
            }
            debtPayoffPlan = DebtPayoffPlanner.plan(
                liabilities: inputs, monthlyBudgetMinor: debtBudgetMinor, strategy: debtStrategy
            )
        } else {
            debtPayoffPlan = nil
        }
        rebuildIntelligenceSnapshot()
    }

    /// 负债账户显示名（用于优化方案的"先还哪笔"）。
    private func accountNameForSnapshot(_ accountID: AccountID) -> String {
        accounts.first { $0.id == accountID }?.name ?? "负债账户"
    }

    @MainActor
    func saveLiabilityTerms(_ terms: LiabilityTerms) async {
        guard let store else {
            notice("账本还没准备好，请稍后再试。", isError: true)
            return
        }
        do {
            try await store.saveLiabilityTerms(terms)
            await refresh()
            notice("负债条款已保存：\(terms.kind.displayName)")
        } catch {
            notice("负债条款保存失败：\(ErrorCopy.message(for: error))", isError: true)
        }
    }

    @MainActor
    func deleteLiabilityTerms(accountID: AccountID) async {
        guard let store else {
            notice("账本还没准备好，请稍后再试。", isError: true)
            return
        }
        do {
            try await store.deleteLiabilityTerms(accountID: accountID)
            await refresh()
            notice("已删除这条负债条款")
        } catch {
            notice("删除失败：\(ErrorCopy.message(for: error))", isError: true)
        }
    }

    @MainActor
    func setDebtBudgetMinor(_ minor: Int64) {
        debtBudgetMinor = max(0, minor)
        UserDefaults.standard.set(Int(debtBudgetMinor), forKey: "yuzhang.debt.budget.v1")
        Task { await refreshLiabilities() }
    }

    @MainActor
    func setDebtStrategy(_ strategy: DebtPayoffStrategy) {
        debtStrategy = strategy
        UserDefaults.standard.set(strategy.rawValue, forKey: "yuzhang.debt.strategy.v1")
        Task { await refreshLiabilities() }
    }

    /// C12-B v6：把还款日提醒排进通知（复用通知总开关；同一卡同一到期日固定标识符，重复刷新是覆盖）。
    @MainActor
    private func scheduleLiabilityReminders() async {
        guard weeklyPushEnabled, let portfolio = liabilityPortfolio else { return }
        let names = Dictionary(
            accounts.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }
        )
        let plan = LiabilityAttention.reminderPlan(
            portfolio: portfolio, accountNames: names, now: clock.now(), calendar: calendar
        )
        guard !plan.isEmpty else { return }
        let port = UserNotificationReminderPort()
        for reminder in plan {
            do {
                try await port.scheduleDailyBrief(
                    title: reminder.title, body: reminder.body,
                    at: reminder.fireDate, identifier: reminder.identifier
                )
            } catch {
                // 权限被拒：如实记录（界面据此说明"通知不会响"），不静默。
                notificationPermissionDenied = await port.notificationAuthorizationDenied()
                break
            }
        }
    }

    /// 省钱准备：把当前固定/订阅支出转成议价准备包（最多 2 个，避免变成负担）。
    var billNegotiationPlans: [BillNegotiationPlan] {
        recurringPlans
            .filter { !$0.isPaused }
            .prefix(2)
            .map { plan in
                BillNegotiationPlanner.plan(
                    merchantName: plan.name,
                    amountMinor: plan.amountMinor,
                    currency: plan.currency
                )
            }
    }

    /// 用动作结果统计 + 当前授权档位，算出"可以减少确认 / 应该更保守"的建议。
    @MainActor
    private func refreshAutonomySuggestions() {
        var levels: [Capability: AutonomyLevel] = [:]
        let settings = AutonomySettings()
        for capability in Capability.allCases {
            levels[capability] = settings.level(for: capability)
        }
        autonomyTierSuggestions = AutonomyEscalationAdvisor.suggest(
            stats: actionOutcomeStats, levels: levels
        )
    }

    /// 应用一条授权档位建议（用户显式点按；沿用既有设置写入，因此可随时再改回）。
    @MainActor
    func applyAutonomyTierSuggestion(_ suggestion: AutonomyTierSuggestion) {
        setAutonomy(suggestion.suggested, for: suggestion.capability)
        notice("已把「\(suggestion.capability.displayName)」调整为「\(AutonomySettings.label(suggestion.suggested))」")
        autonomyTierSuggestions.removeAll { $0 == suggestion }
    }

    /// QA/UI 测试：种一张决策卡（Debug 构建；用于端到端验证 批准 → 可撤销）。
    /// 为什么需要：决策卡是 PRD v3 的旗舰交互，此前只有单元/集成测试，没有 UI 走通。
    @MainActor
    private func seedDebugActionEnvelopeIfNeeded() async {
        #if DEBUG
        guard DebugFlags.bool("yuzhang.debugSeedActionEnvelope"), let store, let runner = actionRunner else { return }
        let existing = await readLedger("动作信封", fallback: []) { try await store.fetchActionEnvelopes(limit: 1, state: .proposed) }
        guard existing.isEmpty else { return }
        // 文案带时间戳：多次 QA 运行会累积多封已办信封，文案唯一才能断言"这一封已撤销"。
        let stamp = { () -> String in
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            return formatter.string(from: clock.now())
        }()
        let preview = "建一个「旅行基金·\(stamp)」目标（¥5,000）"
        let envelope = try? ActionEnvelope.propose(
            capability: .goalCreate,
            intent: preview,
            evidence: [EvidenceRef(kind: .fact, id: "debug-seed", label: "近 3 个月月均结余（调试数据）")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: 500_000, summary: "目标 5,000 元"),
            previewText: preview,
            autonomyLevel: "confirm",
            payloadJSON: """
            {"name":"旅行基金","targetMinor":500000,"currency":"CNY"}
            """,
            // 幂等键带时间戳：否则第二次启动会命中上一轮已办的那封（propose 幂等返回旧信封），
            // 界面上就永远不再出现决策卡——UI 测试实测踩到。
            idempotencyKey: "debug-seed-envelope-\(Int(clock.now().timeIntervalSince1970))",
            at: clock.now()
        )
        if let envelope {
            _ = try? await runner.propose(envelope)
            YuzhangLog.info("QA：已种入一张调试决策卡（\(preview)）")
        }
        #endif
    }

    /// QA/截图：种入一个"待核对"信封——完整复现崩溃恢复场景：
    /// 真实执行一笔批量改分类（改动生效）→ 附上撤销数据 → 模拟进程在读回前被杀
    /// （executing → 启动清扫 → needsReview）。首页应出现「待核对」卡。
    private func seedDebugReviewEnvelopeIfNeeded() async {
        #if DEBUG
        guard DebugFlags.bool("yuzhang.debugSeedActionReview"), let store, let runner = actionRunner else { return }
        let pending = await readLedger("动作信封", fallback: []) { try await store.fetchActionEnvelopes(limit: 5, state: .needsReview) }
        guard pending.isEmpty else { return }
        do {
            // 注意：`??` 右侧是 autoclosure，不能 await——分成两段写。
            let account: Account
            if let first = try await store.fetchAccounts().first {
                account = first
            } else {
                account = try await store.createAccount(
                    name: "QA 现金", type: .cash, currency: .cny, initialBalanceMinor: 0
                )
            }
            let category: CategoryRecord
            if let first = try await store.fetchCategories().first(where: { $0.kind == .expense }) {
                category = first
            } else {
                category = try await store.createCategory(name: "QA 待核对分类", kind: .expense)
            }
            let transaction = try await store.record(LedgerRecordCommand(
                id: TransactionID(), idempotencyKey: IdempotencyKey("debug-review-\(Int(clock.now().timeIntervalSince1970))"),
                type: .expense, amount: Money(unchecked: 3_800, currency: .cny), accountID: account.id,
                occurredAt: clock.now(), note: "QA：待核对场景", source: .manual
            ))
            let preview = "把 1 笔改成「\(category.name)」（QA 待核对）"
            let envelope = try ActionEnvelope.propose(
                capability: .categorizeBatch, intent: preview,
                evidence: [EvidenceRef(kind: .fact, id: "debug-review", label: "调试数据")],
                impact: ActionImpact(affectedCount: 1, amountMinorDelta: 0, summary: "批量归类"),
                previewText: preview, autonomyLevel: "confirm",
                payloadJSON: """
                {"transactionIDs":["\(transaction.id.rawValue.uuidString)"],"categoryID":"\(category.id.rawValue.uuidString)"}
                """,
                idempotencyKey: "debug-review-\(Int(clock.now().timeIntervalSince1970))", at: clock.now()
            )
            let proposed = try await runner.propose(envelope)
            _ = try await runner.authorize(id: proposed.envelope.id, at: clock.now(), actor: "user")
            _ = try await store.transitionActionEnvelope(id: proposed.envelope.id, to: .executing, at: clock.now(), actor: "runtime")
            let executed = try await BatchCategorizeExecutor(ledger: store, metadata: store)
                .execute(payloadJSON: proposed.envelope.payloadJSON, envelopeID: proposed.envelope.id)
            try await store.attachActionEnvelopeUndoJSON(
                id: proposed.envelope.id, undoJSON: executed.undoJSON ?? "{}", at: clock.now()
            )
            _ = try await store.transitionActionEnvelope(
                id: proposed.envelope.id, to: .needsReview, at: clock.now(), actor: "runtime",
                failureReason: "执行被中断（进程退出）：结果未知——改动可能已生效，可尝试撤销或手动核对"
            )
            YuzhangLog.info("QA：已种入一个待核对动作（\(preview)）")
        } catch {
            YuzhangLog.warning("QA：种入待核对动作失败：\(error)")
        }
        #endif
    }

    /// QA/UI 测试：确保测试账户/条款存在（Debug 构建）。
    /// **按账户逐个补齐**（不是"有任一条款就整体跳过"）：否则第二次运行只补了第一张卡，
    /// 消费贷永远种不进去——UI 测试实测踩到。
    @MainActor
    private func seedDebugLiabilityIfNeeded() async {
        #if DEBUG
        guard DebugFlags.bool("yuzhang.debugSeedLiability"), let store else { return }
        do {
            func ensureAccount(name: String) async throws -> Account {
                if let existing = try await store.fetchAccounts().first(where: { $0.name == name }) {
                    return existing
                }
                return try await store.createAccount(
                    name: name, type: .creditCard, currency: .cny,
                    initialBalanceMinor: 0, isDefault: false
                )
            }
            let card = try await ensureAccount(name: "测试信用卡")
            if try await store.fetchLiabilityTerms(accountID: card.id) == nil {
                _ = try await store.record(LedgerRecordCommand(
                    idempotencyKey: IdempotencyKey("debug-liability-expense"),
                    type: .expense,
                    amount: Money(unchecked: 350_000, currency: .cny),
                    accountID: card.id,
                    occurredAt: clock.now().addingTimeInterval(-10 * 86_400),
                    source: .manual
                ))
                try await store.saveLiabilityTerms(LiabilityTerms(
                    accountID: card.id, kind: .creditCard,
                    creditLimitMinor: 1_000_000, aprBps: 1824,
                    statementDay: 5, dueDay: 25,
                    minimumPaymentBps: 1000, minimumPaymentMinor: 10_000,
                    createdAt: clock.now()
                ))
            }
            let loan = try await ensureAccount(name: "测试消费贷")
            if try await store.fetchLiabilityTerms(accountID: loan.id) == nil {
                try await store.saveLiabilityTerms(LiabilityTerms(
                    accountID: loan.id, kind: .consumerLoan,
                    creditLimitMinor: nil, aprBps: 1200,
                    statementDay: nil, dueDay: nil,
                    minimumPaymentBps: nil, minimumPaymentMinor: nil,
                    originalPrincipalMinor: 1_200_000,
                    monthlyInstallmentMinor: 200_000,
                    createdAt: clock.now()
                ))
            }
            YuzhangLog.info("QA：负债测试数据已就绪（信用卡 + 消费贷）")
        } catch {
            YuzhangLog.warning("QA：种入负债测试数据失败：\(error)")
        }
        #endif
    }

    // MARK: - C6 学习结果自动应用（安全子集，每日最多一次）

    private static let learningAutoAdoptedAtKey = "yuzhang.learning.autoAdoptedAt.v1"

    /// 只有：学习档位 = auto、安全策略通过、且提案已接线（当前=narrowLearnedMapping）才自动应用。
    /// 频控：每日最多一次（20k 事件挖矿不便宜，且不需要每次刷新都跑）。
    @MainActor
    private func autoAdoptSafeLearningIfDue() async {
        guard AutonomySettings().level(for: .learning) == .auto, let store else { return }
        let last = UserDefaults.standard.object(forKey: Self.learningAutoAdoptedAtKey) as? Date
        let now = clock.now()
        if let last, now.timeIntervalSince(last) < 86_400 { return }
        let report = await SelfEvolutionEngine.report(observer: store, now: now)
        let policy = LearningAutoAdoptionPolicy()
        var adopted = 0
        for insight in report.insights where policy.mayAutoAdopt(insight) {
            let alreadyApplied = report.backtests.contains { $0.insightID == insight.id }
            guard !alreadyApplied else { continue }
            await applyLearning(insight, announce: false)
            adopted += 1
        }
        UserDefaults.standard.set(now, forKey: Self.learningAutoAdoptedAtKey)
        if adopted > 0 {
            YuzhangLog.info("自动应用了 \(adopted) 条安全学习改动（可回测撤销）")
        }
    }

    // MARK: - S6 领域事件（常驻运行时：幂等消费 / 失败重试 / 崩溃恢复）

    /// 排空待处理事件；每条事件的处理 = 重新评估候选与订阅验证（只读评估，不写账本）。
    @MainActor
    @discardableResult
    private func drainDomainEvents() async -> DomainEventDrainReport {
        guard let eventRuntime else { return DomainEventDrainReport(processed: 0, failed: 0) }
        var registry = DomainEventHandlerRegistry()
        registry.register(for: [.ledgerChanged, .budgetChanged, .subscriptionDetected]) { [weak self] _ in
            guard let self else { return }
            await self.refreshActionInbox()
            await self.refreshSubscriptionVerifications()
        }
        registry.register(for: [.goalChanged]) { [weak self] _ in
            guard let self else { return }
            await self.refreshActionInbox()
        }
        let report = await eventRuntime.drain(handler: registry.makeDrainHandler())
        if report.failed > 0 {
            // 失败保留在队列里等下次启动/回前台重试；不弹给用户（不是用户能处理的事）
            YuzhangLog.warning("领域事件处理失败（可重试）：\(report.lastError ?? "未知原因")")
        }
        return report
    }


    // MARK: - YuZhang 2.0：财务阶段与成长等级（产品随用户成长）

    /// 用账本与既有派生数据判定"用户处在哪个阶段、下一级还差什么"。
    ///
    /// 判定全部来自确定性数据（交易/预算/目标/净值/流动性），不需要模型；
    /// 只影响**呈现与建议优先级**，不改账本（INV-15）。
    @MainActor
    private func refreshJourneyAndStage() async {
        guard let store else { return }
        let now = clock.now()
        let recent = transactions.filter { $0.occurredAt >= now.addingTimeInterval(-90 * 86_400) }
        let recordedDays = Set(recent.map { calendar.startOfDay(for: $0.occurredAt) }).count
        let categorized = transactions.filter { $0.countsTowardTotals && $0.categoryID != nil }.count
        let budgets = await readLedger("预算", fallback: []) { try await store.fetchCategoryBudgets() }
        let expense = profile?.monthlyAverageExpenseMinor
        let liquid = sheet?.liquidAssetsMinor ?? 0
        let debt = sheet?.totalLiabilitiesMinor ?? 0
        // 应急缓冲口径：可动用现金 ≥ 3 个月平均支出
        let hasEmergencyBuffer: Bool = {
            guard let expense, expense > 0 else { return false }
            return liquid >= expense * 3
        }()
        // "在管资产/负债"：有负债，或除现金外还有银行/电子钱包账户（真实在管账户）
        let managesDebtOrAssets = debt > 0 || accounts.contains { $0.type == .bank || $0.type == .eWallet }
        let earliest = transactions.map(\.occurredAt).min()
        let historyMonths = earliest.map {
            max(0, Int(now.timeIntervalSince($0) / (30 * 86_400)))
        } ?? 0

        journeyProgress = FinancialJourneyEngine.assess(JourneySignals(
            recordedDays: recordedDays,
            categorizedTransactions: categorized,
            hasBudget: !budgets.isEmpty,
            hasGoal: !goalProgress.isEmpty,
            hasEmergencyBuffer: hasEmergencyBuffer,
            managesDebtOrAssets: managesDebtOrAssets,
            netWorthTrendMonths: min(historyMonths, 12)
        ))
        financialStage = FinancialStageEngine.assess(FinancialStageSignals(
            monthlyIncomeMinor: profile?.monthlyIncomeMinor,
            monthlyExpenseMinor: expense,
            liquidAssetsMinor: liquid,
            totalDebtMinor: debt,
            hasBudget: !budgets.isEmpty,
            hasEmergencyBuffer: hasEmergencyBuffer
        ))
        refreshEducationRecommendation()
    }

    /// 按「当前阶段 + 成长等级 + 已读」重算推荐（数据不足不给建议，教育内容不受此限）。
    @MainActor
    private func refreshEducationRecommendation() {
        guard let journey = journeyProgress, let stage = financialStage else { return }
        let read = Set(UserDefaults.standard.stringArray(forKey: Self.educationReadKey) ?? [])
        let recommendation = FinancialEducationEngine.recommend(
            stage: stage.stage, journey: journey.level, readIDs: read
        )
        educationLessons = recommendation.lessons
        educationDisclaimer = recommendation.disclaimer
    }

    /// 标记一条课程已读（用户主动；失败不回滚——它只是学习记录，不是财务事实）。
    @MainActor
    func markEducationLessonRead(_ lesson: EducationLesson) {
        var read = Set(UserDefaults.standard.stringArray(forKey: Self.educationReadKey) ?? [])
        read.insert(lesson.id)
        UserDefaults.standard.set(Array(read), forKey: Self.educationReadKey)
        refreshEducationRecommendation()
        notice("已读：\(lesson.title)")
    }

    // MARK: - S1 动作（决策卡：刷新 / 批准 / 不做 / 撤销）

    /// 刷新决策卡与动作历史。
    ///
    /// 注意力预算（INV-19/23）：待决卡**同时只留 1 张**；有卡时不再生成新候选。
    /// 候选来自确定性引擎（预算建议），不依赖云端 Key（INV-18/24）。
    @MainActor
    func refreshActionInbox() async {
        await refreshSubscriptionVerifications()
        guard let store, let actionRunner else { return }
        do {
            let all = try await store.fetchActionEnvelopes(limit: 100)
            actionHistory = all
            actionInbox = Array(all.filter { $0.state == .proposed }.prefix(1))
            lastVerifiedAction = all.first { $0.state == .verified }
            actionNeedingReview = all.first { $0.state == .needsReview }
            var audits: [UUID: [ActionAuditEntry]] = [:]
            for envelope in all.prefix(10) {
                audits[envelope.id.rawValue] = try await store.fetchActionAudit(envelopeID: envelope.id)
            }
            actionAuditByEnvelope = audits
            actionOutcomeStats = ActionOutcomeStats.compute(from: all)
            // S3：本周运营结算（代理做了什么/省了多少/错在哪）
            let cancellations = await readLedger("订阅取消记录", fallback: []) { try await store.fetchSubscriptionCancellations() }
            let week = WeeklyOpsReview.currentWeekInterval(
                reference: clock.now(), calendar: calendar
            )
            weeklyOpsReview = WeeklyOpsReview.compose(
                period: week, envelopes: all, cancellations: cancellations,
                transactions: transactions, currency: .cny, now: clock.now(), calendar: calendar
            )
            // S5：信任面板（数据质量 / 代理可靠性 / 财务改善）——失败不打扰，只留日志。
            agentReliability = AgentReliabilityReport.compose(
                stats: actionOutcomeStats, envelopes: all
            )
            refreshDataQuality()
            refreshFinancialImprovement()
            refreshAutonomySuggestions()
            await refreshLiabilities()
            guard actionInbox.isEmpty else { return }
            let usedKeys = Set(all.map(\.idempotencyKey))
            guard let candidate = await buildNextActionCandidate(excludingKeys: usedKeys) else { return }
            // S3：记忆是一等上下文 —— 相关记忆进证据；用户说过的硬偏好可以否决提议。
            let memoryItems = await readLedger("记忆", fallback: []) { try await store.fetchMemoryItems() }
            let memoryContext = ActionMemoryContext(memories: memoryItems, now: clock.now())
            actionExplanations = memoryContext.explanations() + actionOutcomeStats.explanations()
            var finalCandidate = candidate
            switch ActionCandidateMemory.enrich(candidate, memories: memoryContext) {
            case .vetoed(let reason):
                suppressedActionReasons = [reason]
                return
            case .enriched(let enriched):
                suppressedActionReasons = []
                finalCandidate = enriched
            }
            let proposed = try await actionRunner.propose(try finalCandidate.envelope(at: clock.now()))
            // S2：若该动作在用户授权范围内（如「分类」被显式设为自动）→ 无人确认直接执行。
            // 自动执行同样留审计、可撤销；不推通知（不新增打扰）。
            if (try? await actionRunner.autoExecuteIfAllowed(
                id: proposed.envelope.id, at: clock.now(), stats: actionOutcomeStats
            )) != nil {
                YuzhangLog.info("动作已按授权自动完成：\(proposed.envelope.previewText)")
            }
            let refreshed = try await store.fetchActionEnvelopes(limit: 100)
            actionHistory = refreshed
            actionInbox = Array(refreshed.filter { $0.state == .proposed }.prefix(1))
        } catch {
            // 决策卡是增强功能：失败不打扰用户（但留日志，便于诊断为什么没出现）
            YuzhangLog.warning("决策卡刷新失败：\(error)")
        }
    }

    /// 确定性候选（按优先级尝试；每次最多产出 1 条——注意力预算）：
    /// 1) 预算建议（近几个月有稳定支出、预算缺失或明显不符）；
    /// 2) 批量改分类（未分类交易 + 学到的商户映射攒够 2 笔）。
    @MainActor
    private func buildNextActionCandidate(excludingKeys: Set<String>) async -> ActionCandidate? {
        if let budget = await buildBudgetCandidate(excludingKeys: excludingKeys) { return budget }
        if let categorize = buildCategorizeCandidate(excludingKeys: excludingKeys) { return categorize }
        return await buildSubscriptionCancellationCandidate(excludingKeys: excludingKeys)
    }

    /// 批量改分类候选：用学习映射确定性归集（证据可解释）。
    @MainActor
    private func buildCategorizeCandidate(excludingKeys: Set<String>) -> ActionCandidate? {
        guard let candidate = ActionCandidateBuilder.batchCategorizeFromLearnedMappings(
            transactions: transactions,
            merchantNames: merchantNames,
            learnedMappings: learnedMappings,
            categories: categories
        ) else { return nil }
        guard !excludingKeys.contains(candidate.idempotencyKey) else { return nil }
        return candidate
    }

    /// 漏扣订阅候选：检测器认为"该扣却没扣"的订阅 → 提议确认已取消并记录验证。
    ///
    /// 证据门槛：周期明确、金额明确、下一次扣款日已过 + 7 天宽限、账本里没有同额扣款。
    @MainActor
    private func buildSubscriptionCancellationCandidate(
        excludingKeys: Set<String>
    ) async -> ActionCandidate? {
        guard let store else { return nil }
        let cancellations = await readLedger("订阅取消记录", fallback: []) { try await store.fetchSubscriptionCancellations() }
        let recordedMerchants = Set(cancellations.map(\.merchantID))
        let now = clock.now()
        for series in recurring where series.kind == .subscription {
            guard !recordedMerchants.contains(series.merchantID) else { continue }
            let deadline = series.nextExpectedAt.addingTimeInterval(7 * 86_400)
            guard now >= deadline else { continue }
            let tolerance = max(1, series.medianAmountMinor / 4)
            let stillCharging = transactions.contains { transaction in
                transaction.countsTowardTotals && transaction.type == .expense
                    && transaction.merchantID == series.merchantID
                    && transaction.occurredAt > series.lastOccurredAt
                    && abs(transaction.amount.minorUnits - series.medianAmountMinor) <= tolerance
            }
            guard !stillCharging else { continue }
            let name = merchantNames[series.merchantID] ?? "订阅"
            guard let candidate = ActionCandidateBuilder.subscriptionMarkCancelled(
                series: series, merchantName: name, now: now
            ) else { continue }
            guard !excludingKeys.contains(candidate.idempotencyKey) else { continue }
            return candidate
        }
        return nil
    }

    /// S5：数据质量面板（阻断级问题会关闭"确定性建议"）。
    @MainActor
    private func refreshDataQuality() {
        let integrity = integritySummary
        let badRows = integrity.skippedAccounts + integrity.skippedTransactions
            + integrity.skippedEvents + integrity.skippedEffects
            + integrity.unknownEventTypes + integrity.eventsWithoutEffects
            + integrity.unknownTransactionTypes + integrity.eventsWithPartialEffects
        // 缺重放余额的账户：快照里没有该账户余额 = 用期初兜底（报表标"不完整"）
        let missingBalances: Int = {
            guard let snapshot = financialSnapshot else { return accounts.isEmpty ? 0 : accounts.count }
            return accounts.filter { snapshot.balances[$0.id] == nil }.count
        }()
        let observedDays: Int = {
            guard let earliest = transactions.map(\.occurredAt).min() else { return 0 }
            return max(0, Int(clock.now().timeIntervalSince(earliest) / 86_400))
        }()
        dataQuality = FinancialDataQualityEngine.assess(DataQualitySignals(
            transactionCount: transactions.filter(\.countsTowardTotals).count,
            uncategorizedCount: transactions.filter {
                $0.countsTowardTotals && $0.categoryID == nil && $0.type == .expense
            }.count,
            duplicateSuspectCount: FinancialDataQualityEngine.duplicateSuspectCount(in: transactions),
            missingBalanceAccountCount: missingBalances,
            badRowCount: badRows,
            daysObserved: observedDays
        ))
    }

    /// S5：财务改善（储蓄率/应急缓冲/净资产变化 + 免责声明，不做虚假归因）。
    @MainActor
    private func refreshFinancialImprovement() {
        let now = clock.now()
        let cal = calendar
        let currentStart = currentMonthToDateInterval(reference: now, calendar: cal)
        let lastStart: Date? = {
            guard let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: now)),
                  let previous = cal.date(byAdding: .month, value: -1, to: monthStart) else { return nil }
            return previous
        }()
        let lastInterval: DateInterval? = lastStart.map {
            guard let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: now)) else {
                return DateInterval(start: $0, duration: 0)
            }
            return DateInterval(start: $0, end: monthStart)
        }
        func savingsRate(_ interval: DateInterval) -> Double? {
            let flow = CashflowEngine.cashflow(
                transactions: transactions, period: interval, currency: .cny
            )
            guard flow.incomeMinor > 0 else { return nil }
            return Double(flow.netMinor) / Double(flow.incomeMinor) * 100
        }
        let currentRate = savingsRate(currentStart)
        let previousRate = lastInterval.flatMap { savingsRate($0) }
        let bufferMonths: Double? = {
            guard let expense = profile?.monthlyAverageExpenseMinor, expense > 0,
                  let sheet else { return nil }
            return Double(sheet.liquidAssetsMinor) / Double(expense)
        }()
        let netWorthDelta: Int64? = {
            guard netWorthHistory.count >= 2,
                  let first = netWorthHistory.first?.netWorthMinor,
                  let last = netWorthHistory.last?.netWorthMinor else { return nil }
            return SafeInt64.subtracting(last, first)
        }()
        fxCostAttribution = FXCostAttributionEngine.assess(
            transactions: transactions, referenceCurrency: .cny
        )
        financialImprovement = FinancialImprovementEngine.assess(FinancialImprovementSignals(
            currentSavingsRatePercent: currentRate,
            previousSavingsRatePercent: previousRate,
            bufferCoverageMonths: bufferMonths,
            netWorthDeltaMinor: netWorthDelta,
            currency: .cny
        ))
    }

    /// 回算已记录的取消：awaiting → verified / chargedAgain，并把结果写回存储。
    ///
    /// 这里是"结果导向"的数据来源：verified 的年化金额才有资格进"已验证节省"。
    @MainActor
    func refreshSubscriptionVerifications() async {
        guard let store else { return }
        guard let records = await readLedgerOptional("订阅取消记录", { try await store.fetchSubscriptionCancellations() })
        else { return }
        guard !records.isEmpty else {
            cancellationVerifiedAnnualMinor = 0
            chargedAgainCancellations = []
            return
        }
        // 重算口径与后台任务共用 Finance 的 `SubscriptionVerificationRefresh`（避免分叉）
        let refresh = SubscriptionVerificationRefresh.run(
            records: records, transactions: transactions, now: clock.now()
        )
        for updated in refresh.updatedRecords {
            do {
                try await store.updateSubscriptionCancellation(updated)
            } catch {
                // 状态写回失败：下次刷新会按账本重新判定并重试；不能静默（留日志可诊断）。
                YuzhangLog.warning("订阅取消状态写回失败（会在下次刷新重试）：\(error)")
            }
        }
        let verifiedTotal = refresh.verifiedAnnualMinor
        let chargedAgain = refresh.chargedAgain
        cancellationVerifiedAnnualMinor = verifiedTotal
        chargedAgainCancellations = chargedAgain
    }

    /// 确定性候选：预算建议（只挑"与现状明显不同"的一条）。
    @MainActor
    private func buildBudgetCandidate(excludingKeys: Set<String>) async -> ActionCandidate? {
        guard let store else { return nil }
        let budgets = await readLedger("预算", fallback: []) { try await store.fetchCategoryBudgets() }
        let goals = await readLedger("目标", fallback: []) { try await store.fetchGoals() }
        let plan = BudgetSuggestionEngine.plan(
            transactions: transactions, categories: categories, goals: goals,
            incomeModel: incomeModel, now: clock.now(), calendar: calendar, currency: .cny
        )
        for suggestion in plan.suggestions {
            let current = budgets.first { $0.categoryID == suggestion.categoryID }?.monthlyMinor
            guard let candidate = ActionCandidateBuilder.budgetAdjust(
                suggestion: suggestion, currentBudgetMinor: current
            ) else { continue }
            guard !excludingKeys.contains(candidate.idempotencyKey) else { continue }
            return candidate
        }
        return nil
    }

    /// 用户批准：授权 → 执行 → 读回验证（四段分离的最后一段由 runner 完成）。
    @MainActor
    func approveAction(_ envelope: ActionEnvelope) async {
        guard let actionRunner else {
            notice("动作执行器还没准备好，请稍后再试。", isError: true)
            return
        }
        do {
            _ = try await actionRunner.authorize(id: envelope.id, at: clock.now(), actor: "user")
            let step = try await actionRunner.executeAuthorized(
                id: envelope.id, at: clock.now(), actor: "runtime"
            )
            // 用 refresh()：homeDecisionEnvelope/已办卡由 buildIntelligenceSnapshot 产出，
            // 只调 refreshActionInbox 会让旧决策卡常驻、看不到「已办 → 撤销」。
            await refresh()
            let n = ActionOutcomeCopy.approve(
                state: step.envelope.state, preview: envelope.previewText, failureReason: step.envelope.failureReason
            )
            notice(n.text, isError: n.isError)
        } catch {
            notice("动作执行失败：\(ErrorCopy.message(for: error))", isError: true)
            await refresh()
        }
    }

    /// 用户结案一个"待核对"的动作：核对无误（须读回通过）/ 确认未生效。
    @MainActor
    func resolveActionReview(_ envelope: ActionEnvelope, decision: ActionReviewDecision) async {
        guard let actionRunner else {
            notice("动作执行器还没准备好，请稍后再试。", isError: true)
            return
        }
        do {
            let step = try await actionRunner.resolveNeedsReview(
                id: envelope.id, decision: decision, at: clock.now(), actor: "user"
            )
            await refresh()
            let n = ActionOutcomeCopy.resolve(state: step.envelope.state, preview: envelope.previewText)
            notice(n.text, isError: n.isError)
        } catch let error as ActionRunnerError {
            notice(ActionOutcomeCopy.resolveFailure(error, message: ErrorCopy.message(for: error)), isError: true)
        } catch {
            notice("核对失败：\(ErrorCopy.message(for: error))", isError: true)
        }
    }

    /// 用户选择"不做"：留档为过期，避免同一提议反复出现。
    @MainActor
    func dismissAction(_ envelope: ActionEnvelope) async {
        guard let actionRunner else {
            notice("动作执行器还没准备好，请稍后再试。", isError: true)
            return
        }
        do {
            _ = try await actionRunner.dismiss(id: envelope.id, at: clock.now())
        } catch {
            // "不做"没留档 = 同一提议下次还会再来打扰——要如实说，不能静默。
            notice("没能记下「不做」：\(ErrorCopy.message(for: error))", isError: true)
        }
        await refresh()
    }

    /// 撤销已完成的动作（INV-22：撤销必达；失败要如实告知）。
    @MainActor
    func undoAction(_ envelope: ActionEnvelope) async {
        guard let actionRunner else {
            notice("动作执行器还没准备好，请稍后再试。", isError: true)
            return
        }
        do {
            let step = try await actionRunner.undo(id: envelope.id, at: clock.now(), actor: "user")
            await refresh()
            let n = ActionOutcomeCopy.undo(revoked: step.envelope.state == .revoked, preview: envelope.previewText)
            notice(n.text, isError: n.isError)
        } catch {
            notice("撤销失败：\(ErrorCopy.message(for: error))", isError: true)
        }
    }

    /// 资产负债表（净值 / 流动性 / 负债 / 健康度）。Ledger 重放派生，纯只读。
    @MainActor
    func balanceSheet() -> BalanceSheet? {
        // **与首页/决策/情景同源**（C-09 剩余项）：优先用财务快照里的余额，
        // 不再在 App 层做第 4 次独立重放。只有快照不可信（版本/世代不符）时才回退重放，
        // 且回退路径仍带"缺余额即不完整"的标记（B-23）。
        let trustSnapshot = financialSnapshot.flatMap {
            ($0.ledgerVersion == ledgerVersion && $0.ledgerGeneration == ledgerGeneration) ? $0 : nil
        }
        var balances: [AccountID: SignedAmount] = [:]
        if let trustSnapshot {
            for (accountID, minor) in trustSnapshot.balances {
                let currency = accounts.first(where: { $0.id == accountID })?.currency ?? .cny
                balances[accountID] = SignedAmount(minorUnits: minor, currency: currency)
            }
        } else {
            // 快照不可信时才回退；回退也必须**已验证**（C-45 严格版）：
            // 没有 VerifiedEvents 就说明账本不完整 → 不算报表，而不是算个残缺的。
            guard let verifiedEvents,
                  let state = try? FinancialStateEngine.replayVerified(verifiedEvents, accounts: accounts)
            else { return nil }
            for account in accounts {
                if let balance = state.balance(of: account.id) { balances[account.id] = balance }
            }
        }
        return BalanceSheetEngine.sheet(
            accounts: accounts, balances: balances,
            monthlyAverageExpenseMinor: profile?.monthlyAverageExpenseMinor,
            bufferMinor: bufferMinor,
            // 空表 = 还没有汇率（或没有外币账户）→ 保持纯本币口径
            foreignRates: foreignRatesForNetWorth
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

    /// 分析页洞察中枢快照（AnalysisHub 门面）：把散落在引擎里的多维度指标
    /// 聚成一份，供「账本 → 分析」页顶部展示（波动/贡献/储蓄率/现金流/预测）。
    /// 门面不重复计算——所有输入都来自现成引擎；冷启动守卫沿用各引擎的 nil 语义。
    @MainActor
    func analysisSnapshot(for period: ReportPeriod) -> AnalysisSnapshot {
        let interval = period.interval
        let reference = Date()
        let baseline = DateInterval(
            start: interval.start.addingTimeInterval(-interval.duration),
            end: interval.start
        )
        let trends = categoryTrends(for: period)
        return AnalysisHub.build(
            cashflow: cashflow(for: period),
            savings: savings(),
            dailyExpense: Int64(SpendingPace.dailyExpense(
                transactions: transactions, reference: reference, currency: .cny
            ).rounded()),
            volatility: SpendingPace.dailyExpenseVolatility(
                transactions: transactions, reference: reference, currency: .cny
            ),
            forecast: forecast,
            timeline: cashTimeline,
            profile: profile,
            contribution: SpendingEngine.contribution(
                transactions: transactions, categories: categories,
                current: interval, baseline: baseline, currency: .cny
            ),
            topGrowth: AnalysisHub.largestGrowth(in: trends),
            trends: trends,
            currency: .cny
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
        return SavingsEngine.summary(
            transactions: transactions,
            period: currentMonthToDateInterval(reference: Date(), calendar: calendar),
            currency: .cny
        )
    }

    /// Ledger Tab：本月分类分布（金额降序前 8）。
    var categoryDistribution: [(name: String, yuan: Double)] {
        guard api != nil else { return [] }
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
    func addAccount(name: String, currency: CurrencyCode = .cny) async {
        guard let store = readyStore() else { return }
        guard let trimmed = validatedName(name, current: nil) else { return }
        do {
            let account = try await store.createAccount(name: trimmed, type: .bank, currency: currency)
            let currencySuffix = currency != .cny
                ? "（\(CurrencyCatalog.chineseName(for: currency) ?? "外币")）"
                : ""
            notice("已添加账户「\(account.name)」" + currencySuffix)
        } catch {
            // 用户手输的写入：失败要说清（此前 try? 静默，出现"点了添加没反应"）
            notice("添加账户失败：\(ErrorCopy.message(for: error))", isError: true)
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
            notice("导出失败：\(ErrorCopy.message(for: error))", isError: true)
        }
    }

    /// 分类 id→名（导出用；复用刷新时建好的表，避免每次重算）
    @MainActor
    var categoryNamesForExport: [CategoryID: String] { categoryNameByID }

    /// 读导入记录（最近 5 次）。`import_batches` 一直在写，但此前**没有任何界面读**——
    /// 注释承诺的"用户之后能查到"落空了；我的页「导入记录」与导入完成后的刷新都走这里。
    @MainActor
    func loadImportHistory() async {
        guard let store else { return }
        importHistory = await readLedger("导入记录", fallback: [ImportBatch]()) { try await store.fetchImportBatches(limit: 5) }
    }

    /// 账单文件导入（升级 2：支付宝/微信账单自动探测解析）。
    @MainActor
    func importBillFile(_ data: Data) async -> String {
        guard let store else { return "存储未就绪" }
        guard let text = BillTextDecoder.decode(data) else { return "文件编码无法识别（需 UTF-8 或 GBK）" }
        let (rows, errors, platform) = BillImporter.parse(text: text)
        guard platform != nil, !rows.isEmpty else {
            // 文案下沉 Product（ImportOutcomeCopy，可测）：带行号的原因取样 + 跳过总数
            return ImportOutcomeCopy.parseFailureMessage(
                skippedLines: errors.map { (line: $0.line, reason: $0.reason) }
            )
        }
        // **导入批次留痕**（B-35）：先落一行 running，进程被杀时启动流程会诚实收尾。
        // 用户之后能查到"上次导入进了多少、失败多少"，而不必整份重导去猜。
        // 批次记录写失败不阻断导入，但必须留痕（"上次导入进了多少"会缺这一条）。
        var batch: ImportBatch?
        do {
            batch = try await store.beginImportBatch(sourceKind: platform ?? "unknown", startedAt: Date())
        } catch {
            YuzhangLog.warning("导入批次留痕写入失败（本次导入将不出现在导入记录里）：\(error)")
        }
        do {
            let result = try await CSVImporter.confirm(rows: rows, ledger: store, merchants: store, categories: store)
            if var recorded = batch {
                recorded.finishedAt = Date()
                recorded.totalRows = rows.count + errors.count
                recorded.imported = result.imported
                recorded.duplicatesSkipped = result.duplicatesSkipped
                recorded.failedCount = result.failed.count
                recorded.categoriesCreated = result.categoriesCreated
                recorded.accountsCreated = result.accountsCreated
                recorded.status = .completed
                do {
                    try await store.finishImportBatch(recorded)
                } catch {
                    YuzhangLog.warning("导入批次收尾写入失败（导入记录可能显示为进行中）：\(error)")
                }
                batch = recorded
            }
            await refresh()
            // 刚写完一批：立刻刷新"导入记录"（我的页可见），兑现"之后能查到"
            await loadImportHistory()
            // 文案下沉 Product（ImportOutcomeCopy，可测）：如实说明跳过多少、失败多少、
            // **新建了几个分类/账户**（文件里的分类/账户列会被建进本机，用户有权知道）
            // 以及解析阶段跳过的行（静默丢行 = 少了几笔钱用户还不知道）。
            return ImportOutcomeCopy.message(ImportOutcome(
                platform: platform ?? "",
                imported: result.imported,
                duplicatesSkipped: result.duplicatesSkipped,
                categoriesCreated: result.categoriesCreated,
                accountsCreated: result.accountsCreated,
                failedCount: result.failed.count,
                skippedLineReasons: errors.map(\.reason)
            ))
        } catch {
            if var failedBatch = batch {
                failedBatch.finishedAt = Date()
                failedBatch.totalRows = rows.count + errors.count
                failedBatch.status = .failed
                do {
                    try await store.finishImportBatch(failedBatch)
                } catch {
                    YuzhangLog.warning("失败批次收尾写入失败：\(error)")
                }
            }
            await loadImportHistory()   // 失败批次也要在记录里可见（含"整批失败"标记）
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
        guard let store = readyStore() else { return }
        Task { @MainActor in
            do {
                // 三次抓取要尽量落在**同一版账本**上：抓完比对版本，变了就重抓一次。
                // 否则备份里会出现"事件指向不在备份里的交易"这种撕裂（恢复后余额与事实不符）。
                var attempt = 0
                var accounts: [Account] = []
                var transactionRows: [YuzhangDomain.Transaction] = []
                var events: [EconomicEvent] = []
                var version: Int64 = 0
                var consistent = false
                while true {
                    attempt += 1
                    let before = try await store.currentLedgerVersion()
                    accounts = try await store.fetchAccounts()
                    transactionRows = try await store.fetchTransactions()
                    events = try await store.fetchEvents()
                    let after = try await store.currentLedgerVersion()
                    version = after
                    consistent = (before == after)
                    if consistent || attempt >= 3 { break }
                }
                // **三次仍不一致就不产文件**（A-18）：
                // 修前这里会继续走校验，校验只查引用完整性，抓不到"账户/分类/个人化数据来自不同版本"
                // 的撕裂——用户拿到一个"看起来完整、恢复后不对"的备份，比没有备份更糟。
                guard consistent else {
                    notice("备份未生成：账本一直在变化（导出需要一份一致的快照）。等手头操作结束再试。", isError: true)
                    return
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
                    ledgerVersion: version,
                    // **个人化数据也要备份**：标签、学到的词、小票拆分。
                    // 不带它们，换机后这些会**静默丢失**（账目却看起来完好）。
                    // 读失败不能静默成"没有个人化数据"（A-18）——那会让备份看起来完整。
                    personalization: try await store.personalizationPayload()
                )
                exportFileURL = try ExportNaming.write(data, kind: .fullBackup, date: clock.now())
            } catch {
                notice("备份导出失败：\(ErrorCopy.message(for: error))", isError: true)
            }
        }
    }

    @MainActor
    func submitRecord(_ text: String) async {
        guard readyAPI() != nil else { return }
        // S4：**口头硬约束**（"以后别自动改我的预算/别动应急金"）→ 记忆，不记账。
        // 记忆写入失败要说话（失败即不继续当账记，避免把约束记成一笔支出）。
        if let constraint = ActionConstraintParser.parse(text) {
            guard let store else { return }
            do {
                _ = try await store.saveMemoryItem(constraint.memory(at: clock.now()))
                await refresh()
                notice(constraint.confirmation)
            } catch {
                notice("没记住这条约束：\(ErrorCopy.message(for: error))", isError: true)
            }
            return
        }
        // **意图路由**：建目标类的话（"存 3 万旅行基金"）不该走记账——
        // 用户实测语音说这句话被记成了一笔 30000 的支出。目标意图优先。
        if Knowledge.detectGoalIntent(in: text) {
            let reply = await createGoal(from: text)
            session.fail(reply)   // 借会话横幅展示结果（成功/失败都一句话）
            return
        }
        session.beginDrafting(input: text)
        // 入队逻辑走**可测的编排**（`RecordOrchestration.submit`）：
        // 此前这段散在这里，于是"提交后归属有没有一起认出来"只能靠手测。
        routingRecordErrorsToSession = true
        let before = pendingDrafts.count
        await RecordOrchestration.submit(text, to: self)
        routingRecordErrorsToSession = false
        if pendingDrafts.count > before, let entry = pendingDrafts.last {
            session.showDraft(entry.draft)
        }
        // 失败时：编排已经通过 `notice(_, isError: true)` 说话，
        // 而那个提示在提交期间会被路由到 `session.fail`（见 `notice`）——
        // 于是"记账这一步失败了"既有会话内的一行字，也不会静默。
    }

    // MARK: - RecordOrchestrationHost（把编排接上真实依赖）

    /// 提交期间的错误路由开关（见 `notice`）。
    private var routingRecordErrorsToSession: Bool = false

    /// **确认进行中**（防双击）。
    ///
    /// 为什么必须有：账本写入有内容幂等键挡着双击，但**旁路动作没有**——
    /// `establishRecurringPlanIfNeeded` 建的 `RecurringPlanID` 是每次新 UUID、
    /// 按 id upsert，双击就会建出两个重复计划；拆分落库同理。
    /// 三个确认入口（逐笔/全部/会话）共用这一把锁。
    private var isConfirming: Bool = false

    /// 说一句话 → 草稿。**与生产原有的调用完全一致**
    /// （同一套分类、同一个"是否允许新建分类"判定）。
    /// 一句话记多笔：经门面拿多笔草稿（单句时与 makeDraft 完全一致）。
    func makeDrafts(from text: String) async throws -> [TransactionDraft] {
        guard let api else { throw RecordPipelineError.notReady }
        let result = try await api.draftsReporting(from: text)
        // **没解析出来的句子必须说出来**（B-01）：静默丢掉等于"用户以为记下了"。
        if !result.skippedSegments.isEmpty {
            let sample = result.skippedSegments.prefix(2).joined(separator: "；")
            notice("有 \(result.skippedSegments.count) 句没读出金额，没有加入待确认：\(sample)", isError: true)
        }
        // 云端智能分类（默认承载；失败/未配置回落规则——绝不挡记账）
        // 走独立通路：归类不受 Pro 门控，配好 Key 就生效（含免费用户）。
        var drafts = result.drafts
        if smartCategorizationActive, let gateway = buildSmartCategorizationGateway() {
            let names = categories.map(\.name)
            let segments = ChineseRuleParser.splitIntoEntrySegments(text)
            func segmentText(_ index: Int) -> String {
                drafts.count == 1 ? text
                    : (index < segments.count ? segments[index] : drafts[index].extraction.merchant ?? text)
            }
            // 学习命中的（`matchedLearnedKeyword`）不再问模型：那是用户自己教过的答案，
            // 问一次既浪费额度又可能把正确答案覆盖掉。
            let needsAI = drafts.indices.filter { drafts[$0].matchedLearnedKeyword == nil }
            if !names.isEmpty, !needsAI.isEmpty {
                do {
                    let results = try await SmartCategorizer(gateway: gateway).categorizeBatch(
                        texts: needsAI.map(segmentText),
                        ruleHints: needsAI.map { drafts[$0].extraction.category },
                        categories: names
                    )
                    var guessesByIndex: [Int: ([CategoryGuess], String?)] = [:]
                    for (offset, draftIndex) in needsAI.enumerated() where offset < results.count {
                        drafts[draftIndex] = applyCloudCategorization(results[offset], to: drafts[draftIndex])
                        if !results[offset].guesses.isEmpty {
                            guessesByIndex[draftIndex] = (results[offset].guesses, results[offset].reason)
                        }
                    }
                    refinedGuesses = guessesByIndex.isEmpty ? nil : guessesByIndex
                } catch {
                    // 整批失败 → 全部保留规则结果（绝不挡记账）。批量把 N 次失败收成 1 次。
                    YuzhangLog.info("云端分类批量回落规则：\(String(describing: error))")
                    refinedGuesses = nil
                }
            }
        }
        return drafts
    }

    /// 本批草稿的云端分类候选（index → guesses），供一步确认卡展示「也可能是 Y」。
    /// 批次键：RecordOrchestration 入队后按顺序对齐 pendingDrafts 尾部。
    var refinedGuesses: [Int: ([CategoryGuess], String?)]?

    /// 把一次云端分类结果落到草稿上——逻辑在 `SmartCategorizer.apply`（可测的唯一实现）。
    /// 关键不变量：auto-adopt 同步 `presentedCategoryName`（学习 before 的来源）。
    @MainActor
    private func applyCloudCategorization(
        _ result: SmartCategorization, to draft: TransactionDraft
    ) -> TransactionDraft {
        do {
            return try SmartCategorizer.apply(result, to: draft, categories: categories)
        } catch {
            // 应用不了（如模型给了不存在的分类名）→ 保留原草稿，但要留痕：否则表现为"AI 时灵时不灵"。
            YuzhangLog.warning("云端分类应用失败（保留原分类）：\(error)")
            return draft
        }
    }

    func categoryReason(forDraftAt index: Int, total: Int) -> String? {
        refinedGuesses?[index]?.1
    }
    func categoryGuesses(forDraftAt index: Int, total: Int) -> [CategoryGuess]? {
        refinedGuesses?[index]?.0
    }

    func makeDraft(from text: String) async throws -> TransactionDraft {
        guard let api else { throw RecordPipelineError.notReady }
        return try await api.draft(
            from: text, categories: categoryOptions, allowNewCategories: allowsAutoCategorization
        )
    }

    /// 确认入账。
    func record(
        _ draft: TransactionDraft, raw: String, source: TransactionSource,
        receiptPath: String?, beneficiary: FinancialAPI.BeneficiaryOverride
    ) async throws -> YuzhangDomain.Transaction {
        guard let api else { throw RecordPipelineError.notReady }
        let outcome = try await api.confirmDetailed(
            draft, rawInput: raw, source: source, receiptPath: receiptPath, beneficiary: beneficiary
        )
        // 账已记下，但用户选的「归属」没写进去 → 必须说出来。
        // 静默丢弃等于否认用户刚刚做出的事实判断（审计 A-25）。
        if case .failed = outcome.enrichment {
            notice("账已记下，但这笔的「归属」没保存。可以再点一次归属重试。", isError: true)
        }
        return outcome.transaction
    }

    /// 执行一条旁路动作。
    ///
    /// **两个确认入口共用这里**（逐笔 / 全部确认）——此前"全部确认"漏做旁路，
    /// 导致同一批草稿两个入口结果不一致。
    func apply(_ effect: PendingSideEffect, entry: PendingDraft) async {
        switch effect {
        case .saveSplits(let transactionID, let splits, _):
            // 存储层会再校验"合计 == 交易金额"，不成立就抛错、不写。
            // 这里**吞掉**错误：拆分只是"解释"，交易本身已经记好了，
            // 不该因为明细没读准就让用户以为记账失败。
            do {
                try await store?.saveCategorySplits(transactionID: transactionID, splits: splits)
            } catch {
                notice("小票明细与总额对不上，这笔已按单一分类记下（明细没写入）。", isError: true)
            }
        case .noteSplitsAbandoned:
            notice("小票明细合计与总额对不上，已按单一分类记下。可以手动改分类。", isError: true)
        case .writeBeneficiaryBackToPlan(let planID, let tagID):
            await writeBeneficiaryBackToPlan(planID: planID, tagID: tagID)
        }
    }

    /// 把归属写回重复计划（含给用户一句话）。
    private func writeBeneficiaryBackToPlan(planID: RecurringPlanID, tagID: BeneficiaryTagID?) async {
        guard let store,
              var plan = await readLedgerOptional("重复计划", { try await store.fetchRecurringPlans().first(where: { $0.id == planID }) })
        else { return }
        guard plan.beneficiaryTagID != tagID else { return }
        plan.beneficiaryTagID = tagID
        do { try await store.upsertRecurringPlan(plan) }
        catch {
            YuzhangLog.warning("归属写回重复计划失败：\(error)")
            return   // 写回失败不影响账目；下次仍可在计划里设置
        }
        await reloadRecurringPlans()
        if let tagID, let name = beneficiaryTags.first(where: { $0.id == tagID })?.name {
            notice("以后「\(plan.name)」都记成给「\(name)」的")
        } else {
            notice("以后「\(plan.name)」不再记归属")
        }
    }

    func beneficiaryName(in text: String) -> String? { matchedBeneficiaryName(in: text) }

    func beneficiaryTagID(named name: String) -> BeneficiaryTagID? {
        beneficiaryTags.first { $0.name == name }?.id
    }

    func refreshAfterChange() async { await refresh() }

    var pendingDraftCount: Int { pendingDrafts.count }

    /// 待确认队列里某一笔（编辑器用）。
    func pendingDraft(_ id: UUID) -> PendingDraft? {
        pendingDrafts.first { $0.id == id }
    }

    /// 修改队列里某一笔（金额/分类/账户/日期/备注）——不确认就不进账本。
    @MainActor
    func updatePendingDraft(
        _ id: UUID, amountMinor: Int64?, categoryID: CategoryID?, accountID: AccountID?,
        date: Date? = nil, currency: CurrencyCode? = nil
    ) {
        guard let index = pendingDraftIndex(id) else { return }
        var draft = pendingDrafts[index].draft
        if let amountMinor, amountMinor > 0 {
            draft.resolvedAmount = Money(unchecked: amountMinor, currency: currency ?? draft.resolvedAmount?.currency ?? .cny)
        }
        // 币种独立更新（金额没变但用户改了币种也要生效）
        if let currency, draft.resolvedAmount != nil {
            draft.resolvedAmount = Money(unchecked: draft.resolvedAmount!.minorUnits, currency: currency)
        }
        // 注意：extraction 是 let（AI 原始抽取结果，不该被改写）。
        // 展示名由 resolvedCategoryID 反查，见 draftCategoryName。
        if let categoryID { draft.resolvedCategoryID = categoryID }
        if let accountID { draft.resolvedAccountID = accountID }
        // **日期可以改**：补记昨天忘了的账是刚需（用户反馈原话：
        // "我昨天忘记停车费了，今天补记，应该自动日期到昨天，或者输出后我可以改日期"）。
        // 说得出"昨天"时解析器已经会落到昨天；说不出来时就要靠这里改。
        if let date { draft.resolvedDate = date }
        pendingDrafts[index].draft = draft
    }

    /// 采纳 AI 建议分类（建议行 / 备选行共用）：走 `SmartCategorizer.adoptSuggested`
    /// 唯一实现——同步展示预测（学习 before 来源）+ 清空建议。
    @MainActor
    func adoptSuggestedCategory(_ id: UUID, suggested: CategoryID, name: String) {
        guard let index = pendingDraftIndex(id) else { return }
        pendingDrafts[index].draft = SmartCategorizer.adoptSuggested(
            pendingDrafts[index].draft, categoryName: name
        )
        // adoptSuggested 用 pendingAIRecommendation 作为落库分类；备选行没有挂建议时
        // （"也可能是 Y"来自云端第二猜测）需要显式设置。
        if pendingDrafts[index].draft.resolvedCategoryID != suggested {
            var draft = pendingDrafts[index].draft
            draft.resolvedCategoryID = suggested
            pendingDrafts[index].draft = draft
        }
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
        guard !isConfirming else { return }   // 双击：第二次直接忽略（见 isConfirming 注释）
        isConfirming = true
        defer { isConfirming = false }
        guard let api = readyAPI() else { return }
        // 草稿不在了要**说话**：用户点了"确认"，而它可能刚被"全部确认"或丢弃处理掉了，
        // 静默返回会让他以为"我点了确认但没记上"。
        guard let entry = pendingDrafts.first(where: { $0.id == id }) else {
            notice("这笔草稿已经不在待确认里了（可能刚记下或被丢掉）。", isError: true)
            return
        }
        do {
            let outcome = try await api.confirmDetailed(
                entry.draft, rawInput: entry.raw, source: entry.source, receiptPath: entry.receiptPath,
                // 用户去掉了标签 → 明确告诉管线"这笔不归属"，否则它会从原话再认一次
                beneficiary: {
                    if let chosen = entry.beneficiaryTagID {
                        return .assign(chosen)   // 手动选的具体标签优先，且按 ID 精确落
                    }
                    return entry.suppressBeneficiary ? .cleared : .auto
                }()
            )
            let recorded = outcome.transaction
            // 账记下了，但用户手选的归属没写进去 → 不能静默（审计 A-25）。
            if case .failed = outcome.enrichment {
                notice("账已记下，但这笔的「归属」没保存。可以再点一次归属重试。", isError: true)
            }
            // 旁路动作（拆分落库 / 明细对不上的提示 / 归属写回计划）走**共用清单**——
            // 与「全部确认」同一处实现，避免两个入口行为不一致。
            await applyConfirmSideEffects(for: entry, recorded: recorded)
            warnIfSuspectedDuplicate(rawInput: entry.raw, recorded: recorded)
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

    /// 确认一笔之后的**全部旁路动作**（两个确认入口共用这一处）。
    ///
    /// 为什么必须共用：此前「全部确认」只做了记账 + 建重复计划，
    /// **漏掉了拆分落库、归属写回计划、以及明细对不上的如实提示**——
    /// 于是同一批草稿，逐笔确认与全部确认的结果不一样，而用户看不出为什么。
    ///
    /// 动作清单由 `RecordFlow.sideEffects`（可测）给出，这里只负责执行。
    @MainActor
    private func applyConfirmSideEffects(
        for entry: PendingDraft, recorded: YuzhangDomain.Transaction
    ) async {
        let flowEntry = RecordFlow.PendingDraft(
            id: entry.id, draft: entry.draft, raw: entry.raw, source: entry.source,
            receiptPath: entry.receiptPath, splits: entry.splits,
            splitItemCount: entry.splitItemCount, splitsAbandoned: entry.splitsAbandoned,
            beneficiaryName: entry.beneficiaryName, beneficiaryTagID: entry.beneficiaryTagID,
            suppressBeneficiary: entry.suppressBeneficiary,
            recurringPlanID: entry.recurringPlanID, periodKey: entry.periodKey
        )
        let effects = RecordFlow.sideEffects(
            for: flowEntry, recordedTransactionID: recorded.id,
            recordedBeneficiary: recorded.beneficiaryTagID
        )
        for effect in effects {
            switch effect {
            case .saveSplits(let transactionID, let splits, _):
                // 存储层会再校验"合计 == 交易金额"，不成立就抛错、不写。
                // 这里**吞掉**那个错误：拆分只是"解释"，交易本身已经记好了，
                // 不该因为明细没读准就让用户以为记账失败。
                do {
                    try await store?.saveCategorySplits(transactionID: transactionID, splits: splits)
                } catch {
                    notice("小票明细与总额对不上，这笔已按单一分类记下（明细没写入）。", isError: true)
                }
            case .noteSplitsAbandoned:
                notice("小票明细合计与总额对不上，已按单一分类记下。可以手动改分类。", isError: true)
            case .writeBeneficiaryBackToPlan:
                // 归属写回计划的实现在 `syncBeneficiaryToRecurringPlan`（它还要给用户一句提示）
                await syncBeneficiaryToRecurringPlan(for: entry, recorded: recorded)
            }
        }
    }

    /// 批量确认（PRD §9.2：连续多笔语音输入堆叠，可批量确认）。
    /// 批量确认。稳定性：逐笔收集失败原因，绝不「吞掉失败还报成功」——
    /// 未写进账本的草稿保留在队列里，用户可以重试。
    @MainActor
    func confirmAll() async {
        guard !isConfirming else { return }   // 双击"全部确认"会把整批跑两遍，旁路动作翻倍
        isConfirming = true
        defer { isConfirming = false }
        guard let api = readyAPI() else { return }
        var failed: [PendingDraft] = []
        var reasons: [String] = []
        for entry in pendingDrafts {
            do {
                let outcome = try await api.confirmDetailed(
                    entry.draft, rawInput: entry.raw, source: entry.source, receiptPath: entry.receiptPath,
                    beneficiary: {
                        if let chosen = entry.beneficiaryTagID { return .assign(chosen) }
                        return entry.suppressBeneficiary ? .cleared : .auto
                    }()
                )
                let recorded = outcome.transaction
                if case .failed = outcome.enrichment {
                    // 归属失败不阻断整批，但不能静默：混进失败原因里一起告诉用户。
                    reasons.append("有一笔的「归属」没保存（账已记下），可以再点一次归属重试")
                }
                // 与逐笔确认走**同一套旁路**：否则"全部确认"会漏掉拆分落库、
                // 归属写回计划、明细对不上的提示（此前就是这样漏的）。
                await applyConfirmSideEffects(for: entry, recorded: recorded)
                warnIfSuspectedDuplicate(rawInput: entry.raw, recorded: recorded)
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
    /// 把一次 Agent 运行与工具结果落库（P1-4）。
    ///
    /// 写失败**不阻断回答**（留痕是审计数据，不是用户要的结果），但必须留日志——
    /// 不能用 `try?` 静默吞掉（项目红线）。
    @MainActor
    private func persistAgentRun(question: String, outcome: AgentRunOutcome, runID: UUID) async {
        guard let store else { return }
        let digest = SHA256.hash(data: Data(question.utf8))
        let questionHash = digest.map { String(format: "%02x", $0) }.joined()
        let run = AgentRunRecord(
            id: runID,
            questionHash: questionHash,
            startedAt: Date().addingTimeInterval(-outcome.trace.elapsedSeconds),
            elapsedSeconds: outcome.trace.elapsedSeconds,
            planningRetries: outcome.trace.planningRetries,
            resumedFromCheckpoint: outcome.trace.resumed,
            degradedReason: outcome.trace.degradedReason,
            usedAI: outcome.turn.usedAI,
            toolNames: outcome.turn.toolCalls.map(\.tool),
            ledgerVersion: ledgerVersion
        )
        do {
            try await store.recordAgentRun(run)
            for result in outcome.turn.toolResults {
                let argumentsJSON = (try? JSONSerialization.data(
                    withJSONObject: result.call.arguments, options: [.sortedKeys]
                )).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                try await store.recordAgentToolResult(AgentToolResultRecord(
                    runID: runID, tool: result.call.tool,
                    argumentsJSON: argumentsJSON, resultJSON: result.output,
                    createdAt: Date()
                ))
            }
        } catch {
            YuzhangLog.warning("Agent 运行留痕写入失败：\(error)")
        }
    }

    /// 记下之后检查"是不是又记了一遍"（A-13）：只提示，不替用户删。
    @MainActor
    private func warnIfSuspectedDuplicate(rawInput: String, recorded: YuzhangDomain.Transaction) {
        guard let suspect = DuplicateDetector.suspectedDuplicate(
            rawInput: rawInput, recorded: recorded, candidates: transactions
        ) else { return }
        let when = suspect.occurredAt.formatted(date: .omitted, time: .shortened)
        notice(
            "这笔和 \(when) 记的「\(rawInput)」很像（\(YZMoney.format(minor: suspect.amountMinor))），"
            + "可能是重复。可在明细里删掉一笔。",
            isError: false
        )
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
    /// 队列里的待确认草稿。
    ///
    /// **直接用 `RecordFlow.PendingDraft`**（已抽到 Product 且被测试覆盖），
    /// 而不是在 App 层再定义一份：两份状态载体迟早漂移，
    /// 而漂移的表现是"某条路径少带了一个字段"——正是这几轮反复出现的静默缺陷。
    typealias PendingDraft = RecordFlow.PendingDraft

    /// 队列里待确认的草稿。
    ///
    /// **可写**：确认/丢弃要出队，而 `RecordOrchestrationHost` 协议要求 setter
    /// （编排自己负责出队，界面只读）。此前是 `private(set)`，符合协议时编译报错。
    var pendingDrafts: [PendingDraft] = []
    /// 票据识别的原文（可展开自查，识别不准时用户能立刻看到读到了什么）
    private(set) var receiptRawText: String?
    /// 正在编辑的草稿（点队列任一笔打开）
    var editingDraftID: UUID?
    /// 正在选币种的草稿（U4：确认卡币种胶囊点开 → 弹 CurrencyPickerSheet）。
    var currencyPickerDraftID: UUID?

    @MainActor
    func showCurrencyPicker(for draftID: UUID) {
        currencyPickerDraftID = draftID
    }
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
            notice("保存重复计划失败：\(ErrorCopy.message(for: error))", isError: true)
            return false
        }
        await reloadRecurringPlans()
        notice("已设为\(cadence.summary)自动记账（这一笔算本期，下期起自动生成）")
        return true
    }

    @MainActor
    func setRecurringPlanPaused(_ plan: RecurringPlan, paused: Bool) async {
        guard let store = readyStore() else { return }
        do { try await store.setRecurringPlanPaused(id: plan.id, paused: paused) }
        catch { notice("操作失败：\(ErrorCopy.message(for: error))", isError: true); return }
        await reloadRecurringPlans()
        notice(paused ? "已暂停「\(plan.name)」" : "已恢复「\(plan.name)」")
    }

    @MainActor
    func deleteRecurringPlan(_ plan: RecurringPlan) async {
        guard let store = readyStore() else { return }
        do { try await store.deleteRecurringPlan(id: plan.id) }
        catch { notice("删除失败：\(ErrorCopy.message(for: error))", isError: true); return }
        await reloadRecurringPlans()
        notice("已删除「\(plan.name)」")
    }

    @MainActor
    func reloadRecurringPlans() async {
        guard let store else { return }
        recurringPlans = await readLedger("重复计划", fallback: []) { try await store.fetchRecurringPlans() }
    }

    /// 到期生成待确认草稿。**只生成草稿，不动账本**（Draft ≠ Transaction）。
    /// 幂等靠 `recurring_occurrences.period_key` 唯一约束，不靠"记得别重复跑"。
    @MainActor
    func materializeRecurringPlans() async {
        guard let store = readyStore() else { return }
        let plans = await readLedger("重复计划", fallback: []) { try await store.fetchRecurringPlans() }
        recurringPlans = plans
        guard !plans.isEmpty else { return }
        let existing = await readLedger("已生成的周期", fallback: Set<String>()) { try await store.generatedPeriodKeys() }
        let materialization = RecurringPlanEngine.materialize(
            plans: plans, now: clock.now(), existingPeriodKeys: existing, calendar: appCalendar,
            periodKeyFor: { RecurringPlanEngine.periodKey(planID: $0, dueDate: $1, calendar: self.appCalendar) }
        )

        // 草稿构造与"跳过已在队列的期次"走**可测的纯函数**
        // （`RecurringMaterialization`）：那里的契约有测试守着——
        // 尤其是"继承计划归属"（曾经静默丢失）与"同一期不重复生成"。
        let specs = RecurringMaterialization.draftSpecs(
            for: materialization.occurrences, plans: plans,
            queuedPeriodKeys: Set(pendingDrafts.compactMap(\.periodKey))
        )
        pendingDrafts.append(contentsOf: RecurringMaterialization.entries(from: specs))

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
                notice("重复计划「\(occurrence.planID.rawValue.prefix(8))…」这一期没记上，下次可能再提示一次：\(ErrorCopy.message(for: error))", isError: true)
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
        guard !isConfirming else { return }
        isConfirming = true
        defer { isConfirming = false }
        guard let api, let draft = session.draft else { return }
        do {
            _ = try await api.confirm(draft, rawInput: session.lastInput, source: .text)
            session.markRecorded()
            pendingTowerTrigger = .transactionRecorded   // 下次评估的触发原因如实入档
            await refresh()
        } catch {
            session.fail(RecordErrorCopy.message(for: error, input: session.lastInput))
        }
    }

    /// Ask = 三路智能入口（冻结设计：Ask 是「我想知道/决定什么」）：
    /// 决策问题 → DecisionEngine；假设问题（如果…）→ ScenarioEngine；其余 → AskEngine 分析。
    @MainActor
    /// 清空对话（U2）：内存操作，零副作用。**刻意不清 lastAskResult/lastGrounded**——
    /// Ask 页空态还要靠它们渲染「上次回答的证据」（重启后回看"那个数怎么来的"）。
    func clearAskHistory() {
        askHistory.removeAll()
        notice("已开始新对话。")
    }

    func ask(_ questionOverride: String? = nil) async {
        let question = (questionOverride ?? askInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else {
            notice("先写个问题再问。", isError: true)
            return
        }
        askInput = ""
        askInFlight = true
        defer { askInFlight = false }

        // 快照口径：版本必须与当前账本一致，否则视为不可信（门控会拦成 blocked）。
        let trustSnapshot = financialSnapshot.flatMap {
            ($0.ledgerVersion == ledgerVersion && $0.ledgerGeneration == ledgerGeneration) ? $0 : nil
        }
        // 路由下沉 Product（AskRouter，可测——App target 没有测试入口）：决策 > 假设 > 债务 > 分析。
        var route = AskRouter.route(question: question, hasVerifiedLedger: verifiedLedgerView != nil)
        if case .scenario(let questionModel) = route, let view = verifiedLedgerView {
            let result = ScenarioEngine.simulate(
                question: questionModel, view: view,
                goals: goalProgress.map(\.goal), bufferMinor: bufferMinorValue() ?? 0,
                reference: Date(), currency: .cny,
                availableCashMinor: trustSnapshot?.cashTotalMinor
            )
            if let result {
                lastAskResult = .scenario(result, questionModel)
                askHistory.append(AskExchange(question: question, result: .scenario(result, questionModel), grounded: nil, at: Date()))
                return
            }
            // 假设问题没算出结果（数据不足）→ 往下走到债务/分析（与旧行为一致）
            route = AskRouter.route(question: question, hasVerifiedLedger: false)
        }
        if route == .decision {
            let answer = DecisionEngine.evaluate(
                question: question, transactions: transactions, accounts: accounts,
                recurring: recurring, constitutionBufferMinor: bufferMinorValue(),
                reference: Date(), currency: .cny, timeZone: timeZone,
                availableCashMinor: trustSnapshot?.cashTotalMinor,
                dataCompleteness: trustSnapshot?.completeness ?? .unknown
            )
            lastAskResult = .decision(answer)
            askHistory.append(AskExchange(question: question, result: .decision(answer), grounded: nil, at: Date()))
            return
        }
        // 贷款/债务问题：确定性引擎直接答（离线可用；云端开启时 Agent 还会用 calculate_debt 工具复核）
        if route == .debt, let debtAnswer = AskEngine.debtAnswer(question: question) {
            lastGrounded = AnswerGrounding.ground(
                debtAnswer, ledgerVersion: ledgerVersion, transactions: transactions, reference: Date(),
                engine: "DebtEngine"
            )
            lastAskResult = .analysis(debtAnswer)
            var exchange = AskExchange(question: question, result: .analysis(debtAnswer), grounded: lastGrounded, at: Date())
            askHistory.append(exchange)
            if cloudAIEnabled {
                exchange.isPending = true
                Self.replace(&askHistory, with: exchange)
                await explainIfCloudEnabled(debtAnswer, question: question, exchange: &exchange)
                exchange.isPending = false
                Self.replace(&askHistory, with: exchange)
            }
            return
        }

        if let api {
            let answer = api.ask(
                question, transactions: transactions, categories: categories,
                // 与首页卡片同一个数（口径一致）
                safeToSpendMinor: homeState?.safeToSpend.minorValue
            )
            // Trust Plane：答案必须变成「主张 + 证据链」才允许离开引擎（INV-16，coverage 100%）
            let grounded = AnswerGrounding.ground(
                answer, ledgerVersion: ledgerVersion, transactions: transactions, reference: Date()
            )
            lastGrounded = grounded
            lastAskResult = .analysis(answer)
            var exchange = AskExchange(question: question, result: .analysis(answer), grounded: grounded, at: Date())
            // 证据链不完整/有主张未支持 → 必须让用户看见（C-12：证据链必须控制输出）
            exchange.qualification = grounded.qualification
            // V4 方案式建议：问"怎么省/降/减"时给出 A/B/C 选项（确定性算出，推荐影响最小）。
            // 接线口径（关键词表/当期区间/目标钳制）已下沉 Product——
            // AskReductionSupport（可测，App target 没有测试入口）。
            exchange.reductionOptions = AskReductionSupport.options(
                question: question, view: verifiedLedgerView, timeZone: timeZone, now: Date()
            )
            askHistory.append(exchange)
            // 云端解释（最长 12s）期间把这一轮标成"正在算"——否则屏幕上没有任何进度迹象
            if cloudAIEnabled {
                exchange.isPending = true
                Self.replace(&askHistory, with: exchange)
                await explainIfCloudEnabled(answer, question: question, exchange: &exchange)
                exchange.isPending = false
                Self.replace(&askHistory, with: exchange)
            }
        }
    }

    /// 按 id 覆盖历史里的那一轮（AskExchange 是值类型，改完要写回）。
    static func replace(_ history: inout [AskExchange], with exchange: AskExchange) {
        guard let index = history.firstIndex(where: { $0.id == exchange.id }) else { return }
        history[index] = exchange
    }

    /// 云端解释/Agentic 编排（确定性答案已产出后调用；未开启云端则不做任何事，INV-18）。
    ///
    /// 结果**写回这一轮自己的 `exchange`**（而不是全局量）：`askHistory` 会把所有轮次
    /// 都渲染出来，解释是"这一轮"的属性。写全局会让旧卡片显示新内容。
    @MainActor
    private func explainIfCloudEnabled(
        _ answer: FinancialAnswer, question: String, exchange: inout AskExchange
    ) async {
        do {
            // 解释层：确定性答案先出。开启云端 AI 时升级为 **Agentic 编排**——
            // LLM 决定查哪些确定性工具 → 工具执行（唯一数字来源）→ LLM 综合作答 →
            // 数字防火墙（工具结果之外的数字 = 整体拒绝）。任何失败都退回纯确定性路径（INV-18）。
            if let gateway = buildAgentGateway() {
                // 与首页/Ask 同一口径：工具里的推演也用快照现金 + 完整性门（B-19/B-43）。
                let agentTrustSnapshot = financialSnapshot.flatMap {
                    ($0.ledgerVersion == ledgerVersion && $0.ledgerGeneration == ledgerGeneration) ? $0 : nil
                }
                let snapshot = AgentSnapshot(
                    verifiedView: verifiedLedgerView,
                    goals: goalProgress, recurring: recurring,
                    incomeModel: incomeModel, forecast: forecast, profile: profile,
                    sheet: sheet, timeline: cashTimeline, bufferMinor: bufferMinorValue(),
                    budgetStatuses: budgetStatuses, merchantNames: merchantNames,
                    reference: Date(), timeZone: timeZone,
                    availableCashMinor: agentTrustSnapshot?.cashTotalMinor,
                    dataCompleteness: agentTrustSnapshot?.completeness ?? .unknown
                )
                // 用 AgentRuntime（带租期/断点/重试）而不是裸 AgentLoop：
                // 规划+作答是两次推理模型调用，可能很慢——租期到了就快速降级，
                // 让用户拿到确定性答案，而不是长时间干等（此前正是这个问题）。
                // 先把"当前运行 ID"放进上下文：这次运行里的每次模型调用都会带上它，
                // 于是 ai_runs 与 agent_runs 能对上（追溯"某次回答用了哪些调用"）。
                let agentRunID = UUID()
                currentAgentRunID.withLock { $0 = agentRunID }
                defer { currentAgentRunID.withLock { $0 = nil } }
                // 统一编排器（审计 P2-2）：有边界的多轮循环——拿到第一轮证据后，模型可以
                // 决定再补查（最多 2 轮 / 6 次工具调用 / 12 秒墙钟），每轮后落检查点。
                let orchestrated = await AgentOrchestrator.run(
                    question: question,
                    availableTools: AgentTools.registry(for: snapshot),
                    // 上下文预算按**实际作答的模型**给：
                    //   · 云端（用户自填 Key）窗口通常远大于端侧 → 给一个宽裕值，不必为省 token 丢信息；
                    //   · 端侧模型在 OS 26 / M1-M2 上只有 4,096 token → 必须收紧。
                    // 两者的共同意义不是省钱，而是**不超窗**：超窗的表现是"AI 没回答"，用户看不到原因。
                    planner: LLMAgentPlanner(gateway: gateway, contextTokens: Self.plannerContextTokens(), ledgerVersion: ledgerVersion),
                    config: AgentOrchestratorConfig(
                        maxRounds: 2, maxToolCalls: 6, perRoundMaxCalls: 4,
                        maxElapsedSeconds: 12, perCallTimeoutSeconds: 8, maxPlanningRetries: 1
                    ),
                    checkpointKey: "ask-\(question.hashValue)",
                    checkpointStore: agentCheckpoints
                )
                let outcome = AgentRunOutcome(turn: orchestrated.turn, trace: orchestrated.trace)
                let turn = outcome.turn
                // **运行留痕**（P1-4）：检查点已落盘，这里补"AI 查了什么、拿到什么"。
                // 出问题时能复现"模型看到了什么"，而不是只剩一句最终文本。
                await persistAgentRun(question: question, outcome: outcome, runID: agentRunID)
                // 证据面板的数据源：工具明细来自本轮 turn，模型名来自 ai_runs（按运行 ID 关联）。
                exchange.agentRunID = agentRunID
                exchange.agentToolDetails = turn.toolResults.map { result in
                    AgentToolDetail(
                        tool: result.call.tool,
                        argumentsJSON: (try? JSONSerialization.data(
                            withJSONObject: result.call.arguments, options: [.sortedKeys]
                        )).flatMap { String(data: $0, encoding: .utf8) } ?? "{}",
                        resultJSON: result.output
                    )
                }
                if let store {
                    do {
                        let runs = try await store.fetchAIRuns(agentRunID: agentRunID)
                        exchange.agentModels = Array(Set(runs.map(\.model))).sorted()
                    } catch {
                        YuzhangLog.warning("读取模型调用失败：\(error)")
                    }
                }
                // 结果应用下沉 Product（AgentOutcomeApplication，可测）：内核答案 / 被拦 / 降级 三分。
                switch AgentOutcomeApplication.presentation(for: turn, trace: outcome.trace) {
                case .kernelAnswer(let text, let toolNames):
                    exchange.explanation = text
                    exchange.explanationIsAI = true
                    exchange.agentTools = toolNames
                case .blocked(let toolNames):
                    // 走了编排但被防火墙拦下：如实告知，证据链仍在
                    exchange.agentTools = toolNames
                case .degraded(let reason):
                    // Agentic 没答上来：如实记录原因（区分"连不上/超时"与"问法没学会"）。
                    // 原因可能是英文常量（"deadline"），显示前统一走 degradedReasonText 转写。
                    exchange.degradedReason = reason
                    let explained = await ExplanationAgent(gateway: gateway).explain(answer)
                    if explained != answer.headline {
                        exchange.explanation = explained
                        exchange.explanationIsAI = true
                    }
                }
            }
        }
    }

    /// 当前答案的可信度标注与证据链（Ask 结果卡展示「来源」与「为什么」）。
    ///
    /// 只保留"最近一次"用于**非历史**场景（例如刚答完还没入历史时的过渡）。
    /// 解释层/工具轨迹/降级原因**不再放全局**——它们是每一轮自己的属性，
    /// 放全局会让旧卡片显示新内容（见 `AskExchange` 的注释）。
    private(set) var lastGrounded: GroundedAnswer?
    /// **落盘**断点：进程被杀后 Ask 的进度还能恢复（P1-4）。
    /// 放在 Application Support 下，与账本同目录族；TTL 10 分钟（问答不会跑这么久）。
    private let agentCheckpoints = FileAgentCheckpointStore(
        directory: AppDataDirectory.url.appending(path: "agent-checkpoints")
    )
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

    // what-if 路由（原 static parseWhatIf）已下沉 Product：AskOrchestrationSupport
    // 的 AskWhatIf.parse——行为逐字迁移，测试见 AskOrchestrationSupportTests。

    @MainActor
    func bufferMinorValue() -> Int64? {
        let stored = UserDefaults.standard.object(forKey: "yuzhang.cashBufferMinor") as? Int
        return stored.map(Int64.init)
    }

    /// 安全底线（现金缓冲宪法）配置
    @MainActor
    func setCashBuffer(yuan: Int64?) async {
        if let yuan {
            // 整数溢出会 trap；超范围明确告知，不静默当 0。
            guard let minor = YuanConversion.minorUnits(fromYuanInt: yuan) else {
                notice("金额太大了，请输入一个实际的金额。", isError: true)
                return
            }
            UserDefaults.standard.set(minor, forKey: "yuzhang.cashBufferMinor")
        } else {
            UserDefaults.standard.removeObject(forKey: "yuzhang.cashBufferMinor")
        }
        await refresh()
    }
}

/// S2：把用户在「自主授权」里的选择接到执行层（PRD v3 §六）。
///
/// 保守边界（写死，不随设置放宽）：
/// - 只有「批量改分类」可能自动执行——它不改金额、可一键撤销、最坏结果是分类不对；
/// - 预算/目标/订阅取消永远要求确认（项目上限本身也把动钱能力锁在 confirm）；
/// - 阈值：最多 10 笔、金额影响为 0，超出就回到"请你确认"。
private struct AppAutonomyPolicy: ActionAutonomyPolicy {
    func allowsAutomaticExecution(capability: ActionCapability, impact: ActionImpact) -> Bool {
        guard capability == .categorizeBatch else { return false }
        let settings = AutonomySettings()
        guard settings.level(for: .categorization) == .auto else { return false }
        return impact.affectedCount > 0 && impact.affectedCount <= 10 && impact.amountMinorDelta == 0
    }
}

// MARK: - 根视图（Home = State，首卡 Safe-to-Spend）

/// sheet(item:) 需要 Identifiable：包一层。
struct GoalBox: Identifiable {
    let value: GoalDefinition
    var id: UUID { value.id.rawValue }
}

struct RootView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
        guard let raw = DebugFlags.string("yuzhang.debugTab") else { return -1 }
        switch raw {
        case "home": return 0
        case "ledger": return 1
        case "finance": return 2
        case "ask": return 2   // Ask 已全局化：打开财务页并弹出助理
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
    // 「最近上新」卡：已看条目 id（\u{1F} 分隔）持久化在 UserDefaults——
    // 看过即隐，不与主流程抢位；格式编解码归 ReleaseHighlights（有单测）。
    @AppStorage("yuzhang.releaseHighlights.seen.v1") private var highlightSeenRaw: String = ""
    /// QA/截图：语音自动开始聆听（`yuzhang.debugVoice`，直接读沙盒 plist）。由输入条消费后置回 false。
    @State private var voiceAutoStartRequested = DebugFlags.bool("yuzhang.debugVoice")
    /// 正在编辑的目标（点目标卡进入；此前目标只能创建）
    @State private var editingGoal: GoalDefinition?
    @State private var goalNameInput = ""
    @State private var goalAmountInput = ""
    @State private var goalDeadlineInput: Date?

    /// QA/截图：把证据链默认展开（`yuzhang.debugExpandEvidence`）。
    /// 证据链藏在折叠里是刻意的，但要核验它渲染成什么样，就得先能看到它。
    @State private var evidenceChainExpanded = DebugFlags.bool("yuzhang.debugExpandEvidence")

    /// 选择绑定：debugTab 存在时 getter 恒返回目标 Tab。
    /// 这样即便系统在首帧后恢复了上次的 Tab，视图也不会跟随（QA/截图专用；正常用户走系统恢复）。
    private var tabSelection: Binding<Int> {
        Binding(
            get: { RootView.debugTabOverride ?? selectedTab },
            set: { selectedTab = $0 }
        )
    }
    @State private var showWeeklyReview = false
    /// IA 方案 B：AI 助手改为**全局弹层**（不再占 Tab）；各页都能唤起。
    @State private var showAskSheet: Bool = RootView.initialAskSheet

    private static var initialAskSheet: Bool {
        DebugFlags.string("yuzhang.debugTab") == "ask"
    }
    /// 深链希望账本页落在哪个视角（U2）：通知/队列「去看看」说的可能是预算（概览）
    /// 也可能是账本明细。`LedgerScreen` 自己的 scope 是局部 @State，RootView 改不到，
    /// 所以走这个"一次性期望值"：子视图读到即消费（置 nil），不持久、不覆盖用户手动切换。
    /// 一次性深链入口：id 随每次请求变化，同一个 scope 连点两次也要重新生效。
    @State private var requestedLedgerChangeID = UUID()
    @State private var requestedLedgerScope: String?
    @State private var showGoalCreator = false
    @State private var goalInput = ""

    var body: some View {
        @Bindable var model = model
        return TabView(selection: tabSelection) {
            homeTab
                .tabItem { Label { Text("首页") } icon: { BrandTabIcon(kind: .home) } }
                // U2 徽标：待确认 + 干预队列是**跨 Tab**的待办，此前只在首页可见——
                // 用户在别的 Tab 无从得知有事待办。数字为 0 时不显示徽标（iOS 自动隐藏）。
                .badge(model.pendingDrafts.count + model.workQueue.count)
                .tag(0)
            LedgerScreen(
                requestedScope: requestedLedgerScope.flatMap(LedgerScreen.LedgerScope.init(rawValue:)),
                requestedScopeID: requestedLedgerChangeID,
                // IA 方案 B：账本 = 交易与核对（概览/明细）；分析归财务页
                availableScopes: [.overview, .details],
                // 全局助手统一入口（docs/47 §3）：账本页也能打开同一个「问语账」
                onOpenAssistant: { showAskSheet = true }
            )
                // 账本 = 手绘小票（与 App 图标同源，品牌化识别）
                .tabItem { Label { Text("账本") } icon: { BrandTabIcon(kind: .ledger) } }
                .tag(1)
            financeTab
                .tabItem { Label { Text("财务") } icon: { BrandTabIcon(kind: .finance) } }
                .tag(2)
            MeScreen()
                .tabItem { Label { Text("我的") } icon: { BrandTabIcon(kind: .me) } }
                .tag(3)
        }
        // 全局助手（docs/47 §3）：Tell / Ask / Delegate 的统一入口——首页 / 账本 / 财务
        // 三个主 Tab 的同一个「问语账」按钮打开同一个全屏助手（不在各 Tab 的导航栈里各推一份）。
        .fullScreenCover(isPresented: $showAskSheet) {
            NavigationStack {
                askContent
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("关闭") { showAskSheet = false }
                                .accessibilityIdentifier("closeAskAssistant")
                        }
                    }
            }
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
                        withAnimation(YZMotion.respectingReduceMotion(reduceMotion, .snappy)) { model.userNotice = nil }
                    }
            }
            // **常驻的"账本不完整"提示**（不是临时提示条）：坏行被隔离时，
            // 预算/预测/画像/统计都会从残缺数据算出**偏低**的数字。
            // 与其让用户以为那是真值，不如一直说清"这里有一部分账目没算进来"。
            // 用琥珀色而不是红色：这是"数据不全"，不是"出错了"。
            if model.ledgerDataIsIncomplete {
                Label(
                    "部分账目暂时读不出来，下面的统计可能偏低",
                    systemImage: YZGlyph.exclamationmarkTriangle.symbol
                )
                .font(YZTypography.meta.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(AnyShapeStyle(Color.orange.gradient), in: Capsule())
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                .padding(.horizontal, YZSpacing.large)
                .padding(.top, model.userNotice != nil ? 62 : 0)
                .accessibilityAddTraits(.isStaticText)
                .accessibilityLabel("账本数据不完整：部分账目暂时读不出来，统计可能偏低")
            }
        }
        .onChange(of: selectedTab) { _, _ in
            Haptics.selection() // 切换触觉（iOS 原生手感）
        }
        .onChange(of: scenePhase) { _, phase in
            // 退到后台即落盘（WAL checkpoint）：下次启动更快，崩溃恢复成本更小
            if phase != .active {
                Task { await model.persistOnBackground() }
            } else {
                // 回前台刷新订阅状态：后台期间可能发生了退款/家庭共享变更/别的设备上的购买。
                // Transaction.updates 只覆盖运行中的事件，不覆盖"App 不在场的这段时间"。
                Task { await model.refreshEntitlement() }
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
                        } label: { Label("删除这个目标", systemImage: YZGlyph.trash.symbol) }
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
        // U4 币种选择：首次打开按设备区域推荐；搜索支持中文名/英文名/国家/ISO 代码。
        .sheet(isPresented: Binding(
            get: { model.currencyPickerDraftID != nil },
            set: { if !$0 { model.currencyPickerDraftID = nil } }
        )) {
            CurrencyPickerSheet(
                recommended: CurrencyCatalog.option(forRegion: DeviceRegion.currentRegionCode ?? "CN")
            ) { option in
                if let draftID = model.currencyPickerDraftID {
                    model.updatePendingDraft(draftID, amountMinor: nil, categoryID: nil, accountID: nil, currency: option.code)
                }
                model.currencyPickerDraftID = nil
            }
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

    /// 成长条：当前财务阶段 + 代理认为的"下一步" + 离下一级还差什么。
    ///
    /// 刻意只放一行两行——这是"轻指引"，不是第二张仪表盘（渐进披露 / 注意力预算）。
    @ViewBuilder
    private var growthStrip: some View {
        if let stage = model.financialStage, let journey = model.journeyProgress {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Label("下一步", systemImage: YZGlyph.flagPatternCheckered.symbol)
                        .font(YZTypography.sectionHeader)
                        .foregroundStyle(.green)
                    Spacer()
                    Text("L\(journey.level.rawValue) · \(journey.level.title)")
                        .font(YZTypography.micro)
                        .foregroundStyle(.secondary)
                }
                if let priority = stage.priorities.first {
                    Text("\(stage.stage.title)：\(priority)")
                        .font(YZTypography.meta)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let requirement = journey.nextRequirements.first {
                    Text("离下一级：\(requirement)")
                        .font(YZTypography.micro)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, YZSpacing.large)
            .accessibilityIdentifier("home.nextStep")
        }
    }

    // MARK: - S1 决策卡（代理提建议 → 人批准 → 执行 → 可撤销）

    /// 待决决策卡：最多少量信息 + 三个动作（批准 / 不做 / 看依据）。
    /// 依据默认折叠——用户不关心时不被淹没，关心时能点开（INV-16）。
    private func actionDecisionCard(_ envelope: ActionEnvelope) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Label("语账想替你办一件事", systemImage: YZGlyph.sparkles.symbol)
                    .font(YZTypography.sectionHeader)
                    .foregroundStyle(.teal)
                Spacer()
                Text(envelope.capability.displayName)
                    .font(YZTypography.micro)
                    .foregroundStyle(.secondary)
            }
            Text(envelope.previewText)
                .font(YZTypography.primary)
                .fixedSize(horizontal: false, vertical: true)
            if !envelope.impact.summary.isEmpty {
                Text(envelope.impact.summary)
                    .font(YZTypography.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(envelope.evidence.enumerated()), id: \.offset) { _, evidence in
                        Text("• \(evidence.label)")
                            .font(YZTypography.meta)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 4)
            } label: {
                Text("依据（\(envelope.evidence.count) 条）")
                    .font(YZTypography.meta)
                    .foregroundStyle(.teal)
            }
            // C1：订阅取消类动作给出"怎么取消"的操作指引（我们不代取消，但说清步骤）
            if envelope.capability == .subscriptionMarkCancelled {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(SubscriptionCancelGuidance.steps.enumerated()), id: \.offset) { _, step in
                            Text("• \(step)")
                                .font(YZTypography.micro)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, 2)
                } label: {
                    Text("怎么取消？").font(YZTypography.micro)
                        .foregroundStyle(.teal)
                }
            }
            HStack(spacing: 10) {
                Button {
                    Task { await model.approveAction(envelope) }
                } label: {
                    Text("批准").frame(minWidth: 88, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                Button(role: .destructive) {
                    Task { await model.dismissAction(envelope) }
                } label: {
                    Text("不做").frame(minWidth: 72, minHeight: 44)
                }
                .buttonStyle(.bordered)
                Spacer()
            }
        }
        .padding(YZSpacing.large)
        .background(.teal.opacity(0.08), in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous)
                .strokeBorder(.teal.opacity(0.25))
        )
    }

    /// "待核对"卡：动作可能已生效但没被确认。给出**结案入口**：撤销 / 核对无误 / 确认未生效。
    /// 文案全部来自 `ActionReviewCardModel`（纯函数、有测试），View 只负责画。
    private func actionReviewCard(_ envelope: ActionEnvelope, card: ActionReviewCardModel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: YZGlyph.questionmarkCircleFill.symbol)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(card.title)
                        .font(YZTypography.meta.weight(.semibold))
                    Text(card.preview)
                        .font(YZTypography.meta)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(card.reason)
                .font(YZTypography.micro)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(card.guidance)
                .font(YZTypography.micro)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    Task { await model.resolveActionReview(envelope, decision: .kept) }
                } label: {
                    Text("核对无误").frame(minWidth: 88, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                Button {
                    Task { await model.resolveActionReview(envelope, decision: .didNotApply) }
                } label: {
                    Text("未生效").frame(minWidth: 72, minHeight: 44)
                }
                .buttonStyle(.bordered)
                if card.canUndo {
                    Button(role: .destructive) {
                        Task { await model.undoAction(envelope) }
                    } label: {
                        Text("撤销").frame(minWidth: 72, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
            }
        }
        .padding(YZSpacing.large)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous)
                .strokeBorder(.orange.opacity(0.25))
        )
        .accessibilityIdentifier("action-review-card")
    }

    /// "已办"卡：确认它真的做了，并给出**撤销入口**（INV-22）。
    private func actionDoneCard(_ envelope: ActionEnvelope) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: YZGlyph.checkmarkSealFill.symbol)
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 4) {
                Text("已办：\(envelope.previewText)")
                    .font(YZTypography.meta)
                    .fixedSize(horizontal: false, vertical: true)
                if !envelope.impact.summary.isEmpty {
                    Text(envelope.impact.summary)
                        .font(YZTypography.micro)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            Button("撤销") {
                Task { await model.undoAction(envelope) }
            }
            .font(YZTypography.meta)
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, YZSpacing.large)
        .padding(.vertical, YZSpacing.medium)
        .background(.green.opacity(0.06), in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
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
                    // 账本打不开时要**说清楚**（否则用户看到空白首页，只能以为 App 坏了）
                    if let failure = model.bootstrapFailureCopy {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(failure.headline, systemImage: YZGlyph.exclamationmarkTriangleFill.symbol)
                                .font(YZTypography.primary).foregroundStyle(.orange)
                            Text(failure.detail)
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if failure.isRetryable {
                                Button {
                                    Task { await model.retryBootstrap() }
                                } label: {
                                    Label("重试", systemImage: YZGlyph.arrowClockwise.symbol)
                                        .frame(minHeight: 44)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(YZSpacing.large)
                        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
                    }
                    // AI 全局入口在导航栏右上（工具栏按钮可稳定点中；内联按钮实测被上层命中拦截）

                    // Agent Command Center（docs/47 §2）：顺序与显隐由 Product 的 HomeCommandCenter 仲裁——
                    // 今日简报 → 已验证成果 → 待决策 → 关注事项 → 可放心使用 → 最近记录。
                    // 没有内容的区块不占位；今日简报永远在（安静状态由它自己说清楚）。
                    // 所有输入仍来自 ControlTower 仲裁后的既有状态，不新建第二套候选来源。
                    todayBriefSection
                        .id("attention")

                    verifiedOutcomeSection

                    decisionInboxSection

                    if homeCommandCenterInput.hasWatchItems {
                        watchlistSection
                    }

                    // 静态财务指标（可放心使用）排在代理工作之后，不与简报抢首屏主位
                    if homeCommandCenterInput.hasSafeToSpend, let state = model.homeState {
                        SafeToSpendCard(state: state)
                            .onAppear { LaunchMetrics.mark("home-first-frame") }
                    }

                    // **一步确认**：识别完成立即在输入条正下方给主卡——
                    // 大号「确认记账」+「不记」+「改细节」，不用去队列里找（用户实测反馈）。
                    if model.session.phase == .pendingConfirmation,
                       let draft = model.session.draft {
                        // 一句话多笔：同批草稿（"午饭 30，晚饭 55"）**翻页式逐笔确认**——
                        // 主卡一次只看一笔，确认/不记自动翻到下一张，最后一张自动收卡。
                        if let firstIndex = model.pendingDrafts.firstIndex(where: { $0.draft == draft }) {
                            QuickConfirmCard(entries: Array(model.pendingDrafts[firstIndex...]))
                        }
                    }

                    RecordInputView(
                        session: $model.session,
                        // 统一输入框的意图路由（docs/47 §3.1）：Tell → 记账草稿；
                        // Ask / Delegate → 全局助手（同一个输入框，用户不必先选模式）。
                        onSubmit: { text in
                            switch GlobalAssistantRouter.intent(for: text) {
                            case .tell:
                                Task { await model.submitRecord(text) }
                            case .ask, .delegate:
                                Task {
                                    showAskSheet = true
                                    await model.ask(text)
                                }
                            }
                        },
                        autoStartListening: $voiceAutoStartRequested,
                        // QA/截图：把语音的各个状态直接摆出来（模拟器无法授予语音识别权限）
                        debugSpeechState: DebugFlags.string("yuzhang.debugSpeechState")
                    ) {
                        // 票据识别：用户只做「选一张图」，OCR/解析/容错在设备端完成。
                        // 外观走 yzBarControl()（与语音同尺寸、描边层级），否则会和条内其他控件脱节。
                        // PhotosPicker 的 label 闭包按 SDK 声明是**非隔离**的——先把状态读成
                        // 局部值（此处是 MainActor），闭包内只捕获 Sendable 的 Bool。
                        let isBusy = modelRef.isScanningReceipt
                        PhotosPicker(selection: $receiptPickerItem, matching: .images, photoLibrary: .shared()) {
                            Group {
                                if isBusy {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: YZGlyph.docTextViewfinder.symbol)
                                        // 与条内语音图标同一口径（.body.weight(.semibold)）：
                                        // 随 Dynamic Type 缩放；条容器由 yzBarControl 的 ScaledMetric 控制，
                                        // 两者一起变大变小，不会出现"框变大图标不变"。
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                        // 外观修饰挂在外层（而非 label 闭包内）——
                        // PhotosPicker 的 label 闭包是非隔离上下文，MainActor 修饰符不能在里面求值。
                        .yzBarControl(isBusy: modelRef.isScanningReceipt)
                        .disabled(modelRef.isScanningReceipt)
                        .accessibilityLabel("识别小票记账")
                        .tipIfEnabled(model.onboardingDone, ScanReceiptTip())
                        // 选中图片后自动识别（task(id:) 语义比 onChange 更贴切：一次选择 = 一次处理）
                        .task(id: receiptPickerItem) {
                            guard let item = receiptPickerItem else { return }
                            do {
                                guard let data = try await item.loadTransferable(type: Data.self) else {
                                    throw CocoaError(.fileReadCorruptFile)
                                }
                                await modelRef.submitReceipt(imageData: data)
                            } catch {
                                // 读不出图片不能"点了没反应"。
                                modelRef.notice("读取这张图片失败，换一张试试。", isError: true)
                            }
                            receiptPickerItem = nil
                        }
                    }
                    .tipIfEnabled(model.onboardingDone, VoiceRecordTip())

                    // 票据识别的依据 + 识别原文（可展开自查：识别不准时用户能立刻看出读到了什么）
                    if let note = model.receiptScanNote {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Label(note, systemImage: YZGlyph.docTextMagnifyingglass.symbol)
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
                                Label(merchantNote, systemImage: YZGlyph.storefront.symbol)
                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                            }
                            // 双源交叉验证的结论：只有本机识别 vs 本机+云端都确认过，
                            // 决定了用户敢不敢直接点确认，所以要单独摆出来而不是混在依据里。
                            if let verification = model.receiptVerificationNote {
                                Label(verification, systemImage: YZGlyph.checkmarkSeal.symbol)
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
                                    VStack(alignment: .leading, spacing: 4) {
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
                        .animation(YZMotion.respectingReduceMotion(reduceMotion, .snappy(duration: 0.3)), value: model.pendingDrafts.count)

                    // 「最近上新」卡（2026-10-31 用户反馈「做了这么久看不出差别」）：
                    // 新能力不再指望用户自己撞见——主动亮相一次，看过即隐。
                    // 放在首页后段（不占「今天代理做了什么」的首屏）：新能力是通知，不是今天的主叙事。
                    let unseenHighlights = ReleaseHighlights.unseen(
                        all: ReleaseHighlights.all,
                        seen: ReleaseHighlights.parseSeen(highlightSeenRaw)
                    )
                    if !unseenHighlights.isEmpty {
                        ReleaseHighlightsCard(
                            items: unseenHighlights,
                            onOpen: { item in
                                var seen = ReleaseHighlights.parseSeen(highlightSeenRaw)
                                seen.insert(item.id)
                                highlightSeenRaw = ReleaseHighlights.encodeSeen(seen.sorted())
                                if let tab = item.tab, (0...3).contains(tab) {
                                    selectedTab = tab
                                }
                            },
                            onDismissAll: {
                                // 只记当前这批已看：日后上新条目仍会再亮相，不连坐
                                var seen = ReleaseHighlights.parseSeen(highlightSeenRaw)
                                unseenHighlights.forEach { seen.insert($0.id) }
                                highlightSeenRaw = ReleaseHighlights.encodeSeen(seen.sorted())
                            }
                        )
                    }

                    // 当前阶段与下一步放在首页后段，避免与今日代理工作争夺首屏焦点。
                    growthStrip

                    // 最近交易（明细与财务全景分别在账本页/财务页；首页只留最近 5 笔）
                    recentTransactions
                        .id("recent-transactions")
                        .accessibilityIdentifier("home.recentActivity")
                        .padding(.horizontal, YZSpacing.large)
                }
                .padding(.vertical, YZSpacing.large)
            }
            .task {
                // QA/截图：滚到指定区块（首页很长，屏外区块没法直接验收）。
                // 用 .task + 延迟而不是 .onAppear：onAppear 触发时布局还没完成，
                // scrollTo 会静默无效（实测第一次就是这么失败的）。
                guard let target = DebugFlags.string("yuzhang.debugScrollTo"),
                      !target.isEmpty else { return }
                try? await Task.sleep(for: .seconds(1.2))
                proxy.scrollTo(target, anchor: .top)
            }
            }
            .navigationTitle("语账")
            // IA 方案 B / YuZhang 2.0：AI 是全局能力。首页导航栏常驻「问语账」，
            // 不强制先进一个聊天 Tab（Ask 已降级为浮层内容）。
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAskSheet = true
                    } label: {
                        Label("问语账", systemImage: YZGlyph.sparkles.symbol)
                    }
                    .accessibilityLabel("问语账")
                    .accessibilityIdentifier("openAskAssistant")
                }
            }
            .refreshable { await model.refresh() }
            .task { await model.ensureFinancialStateLoaded() }
            // 触感分级（Apple 调性：成功一次轻脆反馈、失败一次错误反馈，不乱震）
            // 通知点击深链（U3 分型）：route 说了这是哪类事，就跳到哪——
            // 周报 → 本周回顾；预算/账本类 → 账本页；报销 → 首页；订阅 → 画像。
            // 用户实测"点进来什么也不是"——分型后通知即入口。
            .onReceive(NotificationCenter.default.publisher(for: .init("yuzhang.notificationTap"))) { note in
                let raw = note.userInfo?[NotificationRoute.userInfoKey] as? String
                go(to: raw.flatMap(NotificationRoute.init(rawValue:)) ?? .review)
            }
            .sensoryFeedback(.success, trigger: model.session.phase == .recorded)
            .sensoryFeedback(.error, trigger: model.session.isFailed)
        }
    }

    // MARK: - 财务页（IA 方案 B：全景/资产/现金流/目标/分析入口）

    /// 财务 = "我的钱整体怎么样"：净值/流动性/负债/健康度 + 现金流曲线 + 目标 + 完整分析入口。
    /// 首页只保留"现在能花多少 + 代理要你决定什么"，不再塞仪表盘（文档：别一打开就是账单和图表）。
    private var financeTab: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: YZSpacing.large) {
                    // Financial Outlook（docs/47 §4）：现在 → 未来 → 目标 → 诊断。
                    // 一、Financial Position：净值 / 流动性 / 负债 / 本月储蓄（数字带币种与口径）
                    financialStateCard
                    // 二、Safe-to-Spend：统一公式的"现在能花多少"（与首页同一口径，不另算一套）
                    if let state = model.homeState {
                        SafeToSpendCard(state: state)
                            .padding(.horizontal, YZSpacing.large)
                    }
                    // 三、Cash timeline：按日期推演的事件现金流（基准 / 压力 / 上行）
                    eventCashflowCard
                    // 四、Risk & opportunities：未来 90 天要留意的事（每条带数字证据）
                    intelligenceRiskSection
                    // 五、Goals & plans：目标、预测校准与多目标可行性
                    trendAndGoalsSection
                    // 六、Financial health & trends：健康诊断作为详情放后段（不是首页式大盘）
                    intelligenceHealthCard
                    NavigationLink {
                        LiabilityScreen()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: YZGlyph.creditcardAnd123.symbol)
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("负债管理")
                                    .font(YZTypography.primary)
                                Text(model.liabilityPortfolio?.headline ?? "登记信用卡/贷款条款：额度、账单日、还债规划")
                                    .font(YZTypography.micro)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Image(systemName: YZGlyph.chevronRight.symbol)
                                .font(YZTypography.micro)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(YZSpacing.large)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, YZSpacing.large)
                    if let fx = model.fxCostAttribution,
                       !fx.lines.isEmpty || fx.unattributableCount > 0 {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("换汇成本", systemImage: YZGlyph.arrowLeftArrowRightCircle.symbol)
                                .font(YZTypography.sectionHeader)
                                .foregroundStyle(.teal)
                            Text(fx.headline)
                                .font(YZTypography.meta)
                                .fixedSize(horizontal: false, vertical: true)
                            ForEach(Array(fx.lines.enumerated()), id: \.offset) { _, line in
                                Text("\(line.currency.rawValue)：\(line.transactionCount) 笔，成本约 \(YZMoney.format(minor: line.costMinor))")
                                    .font(YZTypography.micro)
                                    .foregroundStyle(.secondary)
                            }
                            Text(fx.disclaimer)
                                .font(YZTypography.micro)
                                .foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, YZSpacing.large)
                    }
                    // 完整分析（复用账本页的分析视图：同一套口径，不做第二套报表）——
                    // 作为深入入口放财务页底部，不与"现在/未来"的决策信息争首屏。
                    // 完整分析（复用账本页的分析视图：同一套口径，不做第二套报表）
                    NavigationLink {
                        LedgerScreen(
                            requestedScope: .analysis,
                            availableScopes: [.analysis],
                            initialScopeOverride: .analysis
                        )
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: YZGlyph.chartBarDocHorizontal.symbol)
                                .foregroundStyle(.teal)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("完整分析与报表")
                                    .font(YZTypography.primary)
                                Text("趋势、结构、节奏、异常、去向、累计——全部带证据")
                                    .font(YZTypography.micro)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: YZGlyph.chevronRight.symbol)
                                .font(YZTypography.micro)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(YZSpacing.large)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, YZSpacing.large)
                }
                .padding(.vertical, YZSpacing.small)
            }
            .navigationTitle("财务")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAskSheet = true
                    } label: {
                        Label("问语账", systemImage: YZGlyph.sparkles.symbol)
                    }
                    .accessibilityLabel("问语账")
                    .accessibilityIdentifier("openAskAssistant")
                }
            }
        }
    }

    /// Ask 页面内容（**不含** NavigationStack）：由根视图的全屏 `fullScreenCover` 统一承载
    /// （docs/47 §3：首页/账本/财务三个入口打开同一个助手，不在各 Tab 的导航栈里各推一份）。
    private var askContent: some View {
        @Bindable var model = model
        return Group {
            ScrollViewReader { scrollProxy in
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
                            // 上次回答的证据（来自留痕）：重启后也能回看"那个数怎么来的"
                            if let evidence = model.lastRunEvidence {
                                DisclosureGroup {
                                    VStack(alignment: .leading, spacing: 6) {
                                        ForEach(evidence.rows) { row in
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(Self.toolLabel(row.tool))
                                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                                                if row.hasArguments {
                                                    Text("参数 " + row.argumentsJSON)
                                                        .font(.caption2).foregroundStyle(.tertiary)
                                                }
                                                Text("结果 " + row.preview)
                                                    .font(.caption2).foregroundStyle(.tertiary)
                                            }
                                        }
                                        if let note = evidence.degradedNote {
                                            Text(note).font(.caption2).foregroundStyle(.tertiary)
                                        }
                                    }
                                    .padding(.top, 4)
                                } label: {
                                    Label("上次回答的证据（\(evidence.headline)）",
                                          systemImage: YZGlyph.clockArrowCirclepath.symbol)
                                        .font(YZTypography.meta)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.top, 16)
                            }
                            // 更早的运行：留痕不只是"最近一次"，历史也能翻
                            if model.recentRunEvidence.count > 1 {
                                DisclosureGroup {
                                    VStack(alignment: .leading, spacing: 8) {
                                        ForEach(Array(model.recentRunEvidence.dropFirst().enumerated()), id: \.offset) { _, evidence in
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(evidence.headline)
                                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                                                ForEach(evidence.rows) { row in
                                                    Text(Self.toolLabel(row.tool) + "：" + row.preview)
                                                        .font(.caption2).foregroundStyle(.tertiary)
                                                }
                                                if let note = evidence.degradedNote {
                                                    Text(note).font(.caption2).foregroundStyle(.tertiary)
                                                }
                                            }
                                        }
                                    }
                                    .padding(.top, 4)
                                } label: {
                                    Label("更早的运行（\(model.recentRunEvidence.count - 1) 次）",
                                          systemImage: YZGlyph.clock.symbol)
                                        .font(YZTypography.meta)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.top, 12)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, YZSpacing.large)
                        .task {
                            await model.loadLastRunEvidence()
                            await model.loadRecentRunEvidence()
                        }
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
                                askResultCard(exchange)
                                // 云端解释进行中：这一轮明确显示"正在组织语言"，
                                // 而不是先给出确定答案、过几秒内容自己变（用户会以为看错了）
                                if exchange.isPending {
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.small)
                                        Text("AI 正在组织语言…").font(YZTypography.meta).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(.horizontal, YZSpacing.large)
                            // U2 自动滚到最新：对话"最新在下"，问完不滚等于看不见回答。
                            // 云端解释回填会 replace 出一个**新**实例（新 id），
                            // 所以挂在 .id 上——回答变完整时再滚一次，把用户带到结论。
                            .id(exchange.id)
                            .task(id: exchange.id) {
                                // 等一帧让新行参与布局，否则 scrollTo 会静默无效（与首页 debugScrollTo 同一坑）
                                try? await Task.sleep(for: .milliseconds(80))
                                withAnimation(YZMotion.respectingReduceMotion(reduceMotion, .snappy(duration: 0.28))) {
                                    scrollProxy.scrollTo(exchange.id, anchor: .bottom)
                                }
                            }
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
            }
            .navigationTitle("问语账")
            .toolbar {
                // U2 清空对话：问错 10 轮后页面无限长，且"上一轮的答案"会污染下一轮的语境。
                // 清空是内存操作（askHistory 不落库），零副作用。
                if !model.askHistory.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            model.clearAskHistory()
                        } label: {
                            Label("新对话", systemImage: YZGlyph.squareAndPencil.symbol)
                        }
                        .accessibilityLabel("清空对话，开始新问题")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                // 语音与打字平等（用户实测："问语账竟然只支持打字"）：
                // 识别结果填进同一个输入框，问什么由用户复核后点「问」。
                AskInputBar()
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
                    .font(YZTypography.icon(14))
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
    /// 每轮问答对应的证据链与解释层——**全部取自这一轮自己**，而不是"当前"那条。
    /// 此前解释/降级原因读的是 `AppModel` 上的全局量，导致再问一次会改掉旧卡片上的文字。
    private func askResultCard(_ exchange: AppModel.AskExchange) -> some View {
        switch exchange.result {
        case .analysis(let answer):
            answerCard(answer, exchange: exchange)
        case .decision(let decision):
            decisionCard(decision)
        case .scenario(let scenario, let question):
            scenarioCard(scenario, question: question)
        }
    }

    /// 决策答案卡（冻结规则：No-Action 必现、最低现金路径、What Would Change This）
    private func decisionCard(_ decision: DecisionAnswer) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("决策分析", systemImage: YZGlyph.scalemassFill.symbol)
                .font(YZTypography.sectionHeader)
                .foregroundStyle(.indigo)
            Text(decision.headline).font(.headline)
            ForEach(decision.options, id: \.label) { option in
                decisionOptionRow(option)
            }
            // 分解置信度：展示最短板，而不是一个笼统百分数
            if let confidence = decision.confidence, let limiting = confidence.limitingFactor {
                HStack(spacing: 6) {
                    Image(systemName: YZGlyph.gaugeMedium.symbol).font(YZTypography.meta).foregroundStyle(.secondary)
                    Text("可信度短板：\(limiting.name)（\(limiting.reason)）")
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                }
            }
            if let gate = decision.hardGate, gate.blocked, let level = gate.blockingLevel {
                HStack(spacing: 6) {
                    Image(systemName: YZGlyph.lockFill.symbol).font(YZTypography.meta).foregroundStyle(.red)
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
                        Image(systemName: YZGlyph.arrowDownToLine.symbol).font(YZTypography.meta).foregroundStyle(.orange)
                        Text("最低 \u{00A5}\(option.minimumCashAfterMinor.map { String(format: "%.0f", Double($0) / 100) } ?? "-") · \(Self.shortDateLabel(minDate))")
                            .font(YZTypography.meta)
                    }
                    if let recovery = option.recoveryDate {
                        HStack(spacing: 6) {
                            Image(systemName: YZGlyph.arrowUpForward.symbol).font(YZTypography.meta).foregroundStyle(.green)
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
                .font(YZTypography.icon(14))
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
            Label("如果这样会怎样", systemImage: YZGlyph.wandAndStars.symbol)
                .font(YZTypography.sectionHeader)
                .foregroundStyle(.purple)
            let delta = question.monthlyExpenseDeltaMinor
            Text(delta < 0
                 ? "每月少花 " + YZMoney.format(minor: -delta) + "，30 天后："
                 : "每月多花 " + YZMoney.format(minor: delta) + "，30 天后：")
                .font(.headline)
            HStack(spacing: 16) {
                scenarioMetric("现在", scenario.baseEndCashMinor, .secondary)
                Image(systemName: YZGlyph.arrowRight.symbol).foregroundStyle(.tertiary)
                scenarioMetric("之后", scenario.scenarioEndCashMinor, scenario.scenarioEndCashMinor >= scenario.baseEndCashMinor ? .green : .red)
            }
            if let breach = scenario.breachDate {
                Label("按此节奏将在 " + DateFormatter.short.string(from: breach) + " 击穿你的安全底线", systemImage: YZGlyph.exclamationmarkTriangleFill.symbol)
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

    private func answerCard(_ answer: FinancialAnswer, exchange: AppModel.AskExchange) -> some View {
        let proof = exchange.grounded ?? model.lastGrounded
        // **证据链控制发布文本**（C-12）：有主张未被支持时，正文改用降级后的陈述，
        // 而不是"正文照旧 + 旁边一个小胶囊"。
        let headline = (proof?.requiresQualification == true)
            ? (proof?.publishedStatement ?? answer.headline)
            : answer.headline
        return VStack(alignment: .leading, spacing: YZSpacing.small) {
            HStack {
                Text(headline).font(YZTypography.title)
                Spacer()
                if let grounded = proof {
                    Text(grounded.authorityLabel)
                        .font(YZTypography.meta.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(authorityTint(grounded.chain.weakestAuthority).opacity(0.15), in: Capsule())
                        .foregroundStyle(authorityTint(grounded.chain.weakestAuthority))
                }
            }
            // 证据链限定说明（有主张未被账本证据支持时）
            if let qualification = exchange.qualification {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: YZGlyph.checkmarkShield.symbol).font(YZTypography.meta).foregroundStyle(.orange)
                    Text(qualification)
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                }
            }
            // Agentic 没答上来时如实说明原因（不要含糊成"没学会"）
            if let reason = exchange.degradedReason, !exchange.explanationIsAI {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: YZGlyph.exclamationmarkBubble.symbol).font(YZTypography.meta).foregroundStyle(.orange)
                    Text("云端 AI 这次没有给出回答（\(AppModel.degradedReasonText(reason))）。下面是账本里能确定的部分。")
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                }
            }
            // 解释层（可选）：措辞由 AI 组织，数字一律来自工具输出（超出即被防火墙拦下）
            if exchange.explanationIsAI, let explained = exchange.explanation {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: YZGlyph.textBubble.symbol).font(YZTypography.meta).foregroundStyle(Color.accentColor)
                    Text(explained).font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
            // 证据行：**只有真有去处才给箭头**。此前不管能不能下钻都画箭头，
            // 于是「区间：…」「分类：…」这类行点开是一张空列表——会点没反应比不能点更糟。
            let knownCategories = Set(model.categories.map(\.name))
                    // V4 方案式建议：问"怎么省"时的 A/B/C 选项（推荐 = 影响最小）
                    if !exchange.reductionOptions.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("如果想省下来，有三个选项", systemImage: YZGlyph.listNumber.symbol)
                                .font(YZTypography.meta.weight(.semibold))
                            ForEach(exchange.reductionOptions) { option in
                                HStack(spacing: 8) {
                                    let isRecommended = option.id == RecommendationEngine.recommended(exchange.reductionOptions)?.id
                                    Image(systemName: isRecommended ? "star.fill" : "circle")
                                        .font(YZTypography.meta)
                                        .foregroundStyle(isRecommended ? Color.orange : Color.secondary)
                                    Text(option.title).font(YZTypography.meta)
                                    Spacer()
                                    Text("约省 " + YZMoney.format(minor: option.estimatedSavingMinor) + "/月")
                                        .font(YZTypography.meta).monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let recommended = RecommendationEngine.recommended(exchange.reductionOptions) {
                                Text("推荐\"\(recommended.title)\"——对你的生活习惯影响最小。")
                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                            }
                        }
                        .padding(YZSpacing.medium)
                        .background(Color.accentColor.opacity(0.07),
                                    in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
                    }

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
                            Image(systemName: YZGlyph.chevronRight.symbol).font(YZTypography.meta).foregroundStyle(.tertiary)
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
                    Label("证据链（\(grounded.chain.nodes.count) 条，可回溯到原始交易）", systemImage: YZGlyph.checkmarkSeal.symbol)
                        .font(YZTypography.meta)
                        .foregroundStyle(.secondary)
                }
            }
            // AI 侧的"做了什么"是管道，不是答案：收到折叠里，别把结论挤到屏幕外。
            if !exchange.agentTools.isEmpty || exchange.explanationIsAI {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        if !exchange.agentTools.isEmpty {
                            Text("只读工具：" + exchange.agentTools.map { Self.toolLabel($0) }.joined(separator: "、"))
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                        // **能看到"拿到了什么"**（不只是工具名）：这是回答可信度的依据，
                        // 数据来自本轮运行留痕（agent_tool_results / ai_runs）。
                        ForEach(exchange.agentToolDetails) { detail in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Self.toolLabel(detail.tool))
                                    .font(YZTypography.meta).foregroundStyle(.secondary)
                                if detail.hasArguments {
                                    Text("参数 " + detail.argumentsJSON)
                                        .font(.caption2).foregroundStyle(.tertiary)
                                }
                                Text("结果 " + detail.resultPreview())
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        if !exchange.agentModels.isEmpty {
                            Text("模型：" + exchange.agentModels.joined(separator: "、"))
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                        Text(exchange.explanationIsAI
                             ? "措辞由云端 AI 组织；数字全部来自工具输出，越界会被防火墙拦下。"
                             : "本次没有使用云端 AI，下面的数字全部来自确定性引擎。")
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                    .padding(.top, 4)
                } label: {
                    Label("这次 AI 做了什么", systemImage: YZGlyph.wrenchAndScrewdriver.symbol)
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
                    .font(YZTypography.micro).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            if original != nil {
                Image(systemName: YZGlyph.chevronRight.symbol).font(YZTypography.micro).foregroundStyle(.tertiary)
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
                        Image(systemName: YZGlyph.chevronRight.symbol).font(.caption2).foregroundStyle(.tertiary)
                    }
                    .frame(minHeight: 44)
                    }
                    .buttonStyle(YZPressable())
                }
                // 真实指引不该用 micro(11)+tertiary：既小又淡，弱视用户读不到。
                Text("点任意一笔可改金额、分类或删除")
                    .font(YZTypography.meta).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - AI 可见层（引擎 → 卡片）

    /// 第二层：需要你注意的事。合并「AI 观察」与干预队列（控制塔产物），
    /// 最多 1 条洞察 + 2 条干预；无事可做时明确说出来（Negative Assurance），不留空白。
    /// 待确认队列：逐笔可点开编辑（金额/分类/账户），可逐笔删除，也可一次全确认。
    /// 一步确认主卡：识别完成后挂在输入条正下方。
    /// 三个动作：确认（大按钮，一次点击入账）/ 不记 / 改细节（打开既有编辑器）。
    /// 为什么不复用队列行：用户实测反馈"识别完要点好几步才确认"——主路径必须一次点击。
    struct QuickConfirmCard: View {
        @Environment(AppModel.self) private var model
        /// 本批待确认草稿（从当前那笔起）；多笔时翻页。
        let entries: [AppModel.PendingDraft]
        @State private var pageIndex = 0

        private var safeIndex: Int? {
            entries.indices.contains(pageIndex) ? pageIndex : nil
        }

        var body: some View {
            if let index = safeIndex {
                let entry = entries[index]
                VStack(alignment: .leading, spacing: 10) {
                    if entries.count > 1 {
                        HStack {
                            Text("第 \(index - entries.startIndex + 1)/\(entries.count) 笔")
                                .font(YZTypography.meta.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("一句话识别出 \(entries.count) 笔，逐笔确认")
                                .font(YZTypography.meta).foregroundStyle(.tertiary)
                        }
                    }
                    HStack(spacing: 10) {
                        Text(entry.draft.extraction.merchant ?? "这笔")
                            .font(YZTypography.primary.weight(.semibold))
                        if let category = Self.categoryName(entry.draft, model: model) {
                            Text(category).font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(entry.draft.resolvedAmount.map { MoneyText.format(minor: $0.minorUnits, currencyCode: $0.currency.rawValue, minorUnitScale: $0.currency.minorUnitScale) } ?? "—")
                            .font(YZTypography.title.weight(.bold)).monospacedDigit()
                    }
                    // U4 币种行：外币时显示 ISO 码 + 折算提示；点开可改（国外可能用人民币付款、也可能付美金）。
                    currencyRow(entry: entry)
                    // 云端第二意见：「也可能是 Y」点一下即换——Copilot 范式的备选置顶
                    alternativeCategoryRow(entry: entry)
                    // U3 来源感知：AI 建议了与你历史/规则**不同**的新分类 → 在这里点头采纳。
                    // 同模式（学习命中）不出现这一行——它已自动填好分类，不必每笔重问。
                    aiRecommendationRow(entry: entry)
                    // 引擎说明（含"AI 归为 X（把握 92%）"）：自动做的决定必须能看见，
                    // 否则 AI 悄悄改了分类，用户只会觉得"分类怎么自己变了"。
                    engineNotesRow(entry: entry)
                    HStack(spacing: 10) {
                        Button {
                            Task {
                                await model.confirmPendingDraft(entry.id)
                                advance()
                            }
                        } label: {
                            Label("确认记账", systemImage: YZGlyph.checkmarkCircleFill.symbol)
                                .font(.body.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        Button {
                            model.editingDraftID = entry.id
                        } label: {
                            Text("改细节")
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        Button(role: .destructive) {
                            model.discardDraft(entry.id)
                            advance()
                        } label: {
                            Text("不记")
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(YZSpacing.large)
                // 确认卡此前是纯色 0.08 + 描边 0.35（比其它三张品牌卡重一倍）——
                // 统一到 yzBrandCard(.subtle)，四张卡同一种语言。
                .yzBrandCard(.subtle)
            }
        }

        /// U4 币种行：默认显示当前币种（点开可改）；非 CNY 时加折算提示。
        @ViewBuilder
        private func currencyRow(entry: AppModel.PendingDraft) -> some View {
            let currency = entry.draft.resolvedAmount?.currency ?? .cny
            let isForeign = currency != .cny
            HStack(spacing: 8) {
                Button {
                    model.currencyPickerDraftID = entry.id
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: YZGlyph.coloncurrencysignCircle.symbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isForeign ? Color.orange : Color.accentColor)
                        Text(isForeign ? currency.rawValue : "CNY")
                            .font(YZTypography.meta.weight(.semibold))
                            .foregroundStyle(isForeign ? Color.orange : .secondary)
                        Image(systemName: YZGlyph.chevronDown.symbol)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(isForeign ? Color.orange.opacity(0.12) : Color.accentColor.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("选择币种，当前 \(isForeign ? "外币" : "人民币")")
                Spacer()
            }
        }

        /// 确认/不记之后翻到下一张；本批走完 → 收卡（session 复位）。
        private func advance() {
            if pageIndex + 1 < entries.count {
                pageIndex += 1
            } else {
                model.session.reset()
            }
        }

        /// 引擎说明行：把 `draft.notes` 摆出来（最多两条，避免长文淹没确认按钮）。
        ///
        /// 这些说明此前只写进草稿、从不显示——包括"AI 已把分类定为 X（把握 92%）"
        /// 和"按你的自主授权设置，这次没替你自动分类"。AI 自动决策若不可见，
        /// 用户既无法理解也无法信任。
        @ViewBuilder
        private func engineNotesRow(entry: AppModel.PendingDraft) -> some View {
            let notes = entry.draft.notes.filter { !$0.isEmpty }
            if !notes.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(notes.prefix(2)), id: \.self) { note in
                        Label(note, systemImage: YZGlyph.sparkles.symbol)
                            .font(YZTypography.meta)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        /// U3：AI 新分类建议（与你历史/规则不同）→ 一行「AI 建议 X」+ 采纳按钮。
        /// 采纳即换分类并清空建议（下次同模式就直接填，不再问）。
        @ViewBuilder
        private func aiRecommendationRow(entry: AppModel.PendingDraft) -> some View {
            if let pending = entry.draft.pendingAIRecommendation,
               let target = model.categories.first(where: { $0.id == pending }) {
                HStack(spacing: 8) {
                    Label("AI 建议改为「\(target.name)」", systemImage: YZGlyph.sparkles.symbol)
                        .font(YZTypography.meta)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        // 采纳 = 展示预测切换为 AI 分类（学习 before 来源），走唯一实现。
                        model.adoptSuggestedCategory(entry.id, suggested: pending, name: target.name)
                    } label: {
                        Text("采纳").font(YZTypography.meta.weight(.semibold))
                            // 触控目标 ≥44pt（Apple HIG 下限）：controlSize(.small) 的 intrinsic 高度偏小。
                            .frame(minHeight: YZSpacing.barControlSide)
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }

        @ViewBuilder
        private func alternativeCategoryRow(entry: AppModel.PendingDraft) -> some View {
            let current = Self.categoryName(entry.draft, model: model)
            if let second = entry.categoryGuesses.dropFirst().first,
               let target = model.categories.first(where: { $0.name == second.name }),
               current != target.name {
                Button {
                    model.adoptSuggestedCategory(entry.id, suggested: target.id, name: target.name)
                } label: {
                    Label("也可能是 \(target.name)", systemImage: YZGlyph.arrowTriangle2Circlepath.symbol)
                        .font(YZTypography.meta)
                }
                .buttonStyle(.borderless)
            }
        }

        static func categoryName(_ draft: TransactionDraft, model: AppModel) -> String? {
            guard let id = draft.resolvedCategoryID,
                  let name = model.categories.first(where: { $0.id == id })?.name else {
                return draft.extraction.category
            }
            return name
        }
    }

    /// 取代此前的"只显示最后一张确认卡"——那会让多笔草稿无法查看与修改。
    @ViewBuilder
    private var draftQueueSection: some View {
        if !model.pendingDrafts.isEmpty {
            VStack(alignment: .leading, spacing: YZSpacing.small) {
                HStack {
                    Label("待确认 \(model.pendingDrafts.count) 笔", systemImage: YZGlyph.checklist.symbol)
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
                                    } else if entry.draft.type == .refund {
                                        // 报销/退款是**钱进来**（冲减支出），不是支出——
                                        // 用户实测反馈：灰色中性卡让人以为记成了支出。
                                        Text("收回垫付款").font(YZTypography.micro.weight(.semibold))
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(Color.green.opacity(0.16), in: Capsule())
                                            .foregroundStyle(.green)
                                    } else if let detected = model.detectedRecurrence(for: entry.draft, raw: entry.raw) {
                                        Text(detected.isExplicit ? detected.cadence.summary : "可能重复")
                                            .font(YZTypography.micro.weight(.semibold))
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    // **补记标签**：日期不是今天就显眼地标出来。
                                    // 副标题里本来就有日期，但"今天"与"昨天"长得一样——
                                    // 而静默记成今天正是用户踩过的坑（"我昨天忘的停车费"）。
                                    if let backfill = Self.backfillLabel(entry.draft) {
                                        Text(backfill).font(YZTypography.micro.weight(.semibold))
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(Color.purple.opacity(0.16), in: Capsule())
                                            .foregroundStyle(.purple)
                                    }
                                    Text(Self.draftSubtitle(entry.draft))
                                        .font(YZTypography.meta).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text(YZMoney.format(minor: entry.draft.resolvedAmount?.minorUnits ?? 0))
                                .font(.body.weight(.semibold)).monospacedDigit()
                            Image(systemName: YZGlyph.chevronRight.symbol).font(.caption2).foregroundStyle(.tertiary)
                        }
                        .frame(minHeight: 44)
                        .padding(YZSpacing.large)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
                    }
                    .buttonStyle(YZPressable())
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { model.discardDraft(entry.id) } label: {
                            Label("不记这笔", systemImage: YZGlyph.trash.symbol)
                        }
                    }
                    // **单一分类 + 可展开明细**（用户选定的呈现方式）：
                    // 主行是「购物 ¥128.60」，点开才看到「服饰 ¥42.30 / 餐饮 ¥56.80 / 日用 ¥29.50」。
                    // 默认折叠：记账主路径要快，明细是"想核对时"才看的东西。
                    if !entry.splits.isEmpty {
                        DisclosureGroup(
                            isExpanded: Binding(
                                get: { model.expandedSplitDraftIDs.contains(entry.id) },
                                set: { expanded in
                                    if expanded { model.expandedSplitDraftIDs.insert(entry.id) }
                                    else { model.expandedSplitDraftIDs.remove(entry.id) }
                                }
                            )
                        ) {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(entry.splits, id: \.categoryID) { split in
                                    HStack(spacing: 8) {
                                        CategoryBadge(name: model.categoryName(split.categoryID), size: 22)
                                        Text(model.categoryName(split.categoryID))
                                            .font(YZTypography.meta)
                                        Spacer()
                                        Text(YZMoney.format(minor: split.amountMinor))
                                            .font(YZTypography.meta).monospacedDigit()
                                    }
                                    // 品名（"薯片、可乐"）——回答"为什么这笔算餐饮"
                                    if !split.itemNames.isEmpty {
                                        Text(split.itemNames.joined(separator: "、"))
                                            .font(YZTypography.micro).foregroundStyle(.tertiary)
                                            .lineLimit(2)
                                    }
                                }
                            }
                            .padding(.top, 4)
                        } label: {
                            Text("明细 \(entry.splitItemCount) 条")
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, YZSpacing.large)
                    } else if entry.splitsAbandoned {
                        // 如实说明：明细没读准就没拆，别让用户以为拆了
                        Text("明细合计与总额对不上，这笔按单一分类记。")
                            .font(YZTypography.meta).foregroundStyle(.orange)
                            .padding(.horizontal, YZSpacing.large)
                    }
                    // **身份标签**（"给儿子买书"→「儿子」）。
                    // 默认是"认出来 + 可一键去掉"，而不是逼用户去选：
                    // 标签是**可选**的，让用户每次选一个"可不选"的东西，就违背了可选的初衷。
                    // 但也要**能手动指定**（认错了、或想说的人还没建过）——所以点它可换。
                    // 退款/报销**不显示**：钱是收回来的，"分给谁"是支出口径（用户实测反馈）。
                    HStack(spacing: 6) {
                        if entry.draft.type == .refund {
                            Text("收回垫付款，不计收入、冲减本月支出")
                                .font(YZTypography.meta).foregroundStyle(.secondary)
                            Spacer()
                        } else {
                        Image(systemName: YZGlyph.personCropCircle.symbol)
                            .font(.caption2).foregroundStyle(.secondary)
                        // 点这一行 → 换人或取消（复用「改归属」同一套 UI）
                        NavigationLink {
                            PendingBeneficiaryPicker(entryID: entry.id)
                        } label: {
                            Text(entry.suppressBeneficiary
                                 ? "分给谁？"
                                 : entry.beneficiaryName.map { "给\($0)" } ?? "分给谁？")
                                .font(YZTypography.meta)
                                .foregroundStyle(entry.beneficiaryName == nil || entry.suppressBeneficiary
                                                 ? Color.secondary : Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        if entry.beneficiaryName != nil, !entry.suppressBeneficiary {
                            Button {
                                model.suppressBeneficiary(entry.id)
                            } label: {
                                Image(systemName: YZGlyph.xmarkCircleFill.symbol)
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("去掉「给\(entry.beneficiaryName ?? "")」标签")
                        }
                        Spacer()
                        }
                    }
                    .padding(.horizontal, YZSpacing.large)
                    .frame(minHeight: 28)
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
    /// 实现已抽到 `AppPresentation`（有测试断言**每个类型都有且互不相同**）。
    static func typeLabel(_ type: TransactionType) -> String {
        AppPresentation.typeLabel(type)
    }

    /// 分类展示名：优先用用户已改过的 resolvedCategoryID，
    /// 否则回落到 AI 抽取的原始分类文本（extraction 是 let，不回写）。
    static func draftCategoryName(_ draft: TransactionDraft, model: AppModel) -> String {
        if let id = draft.resolvedCategoryID,
           let name = model.categories.first(where: { $0.id == id })?.name {
            return name
        }
        return draft.extraction.category ?? "未分类"
    }

    /// 补记标签。实现放在 `YuzhangProduct.TransactionListBuilder` —— 那里可测
    /// （注入日历，"今天/昨天"的判定才能被测试覆盖）。
    static func backfillLabel(_ draft: TransactionDraft) -> String? {
        TransactionListBuilder.backfillLabel(
            for: draft.resolvedDate, now: Date(), calendar: .current, formatter: DateFormatter.short
        )
    }

    static func draftSubtitle(_ draft: TransactionDraft) -> String {
        var parts: [String] = []
        if let date = draft.resolvedDate { parts.append(DateFormatter.short.string(from: date)) }
        if let category = draft.extraction.category { parts.append(category) }
        if draft.type == .transfer { parts.append("转账") }
        return parts.isEmpty ? "待确认" : parts.joined(separator: " · ")
    }

    // MARK: - Agent Command Center 区块（docs/47 §2）

    /// 首页区块显隐与代理状态交给 Product 的 `HomeCommandCenter` 仲裁（纯值、可单测）。
    private var homeCommandCenterInput: HomeCommandCenterInput {
        let briefItems = model.brief?.items ?? []
        let secondaryPlans = model.attentionSecondaryPlans
        let hasToday = model.aiProposal != nil || !model.workQueue.isEmpty
        let hasWatch = model.aiInsight != nil || !briefItems.isEmpty || !secondaryPlans.isEmpty
            || !model.verifiedSavings.isEmpty || model.cancellationVerifiedAnnualMinor > 0
            || !model.chargedAgainCancellations.isEmpty || !homeUpcomingCharges.isEmpty
        return HomeCommandCenterInput(
            hasBootstrapFailure: model.bootstrapFailureCopy != nil,
            hasReview: model.actionNeedingReview != nil,
            hasPendingDecision: model.homeDecisionEnvelope != nil,
            hasVerifiedOutcome: model.lastVerifiedAction != nil,
            hasTodayItems: hasToday,
            hasWatchItems: hasWatch,
            hasSafeToSpend: model.homeState != nil,
            hasRecentActivity: !model.transactions.isEmpty,
            isLedgerIncomplete: model.ledgerDataIsIncomplete
        )
    }

    /// 未来 7 天将扣费的订阅（长期观察用）。
    private var homeUpcomingCharges: [RecurringSeries] {
        model.recurring.filter { series in
            series.kind == .subscription
                && series.nextExpectedAt.timeIntervalSince(Date()) <= 7 * 86_400
        }
    }

    /// 第一层：Today Brief —— 代理状态 + 今天要处理的事；没有事项时是**诚实的安静状态**。
    private var todayBriefSection: some View {
        let queue = model.workQueue
        let proposal = model.aiProposal
        let status = HomeCommandCenter.agentStatus(for: homeCommandCenterInput)
        let hasToday = proposal != nil || !queue.isEmpty
        return VStack(alignment: .leading, spacing: YZSpacing.small) {
            HStack(spacing: 8) {
                Label("语账今日简报", systemImage: YZIconName.agentBrief.resolvedSymbol)
                    .font(YZTypography.sectionHeader)
                    .foregroundStyle(YZSemanticColor.brand)
                // 代理状态：图标 + 文字 + 语义色（颜色不是唯一信息通道）
                YZAgentStatusBadge(status: status)
                    .accessibilityIdentifier("home.agentStatus")
                Spacer()
                Button("本周回顾") { showWeeklyReview = true }
                    .font(YZTypography.meta)
                    .frame(minHeight: 44)
            }
            if !hasToday {
                HStack(spacing: 10) {
                    YZIcon(
                        model.hasComparableBaseline ? .healthy : .expired,
                        size: 16,
                        tint: model.hasComparableBaseline ? YZSemanticColor.foreground(.healthy) : YZSemanticColor.foreground(.attention),
                        decorative: true
                    )
                    Text(HomeCommandCenter.quietCopy(hasComparableBaseline: model.hasComparableBaseline))
                        .font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(YZSpacing.large)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
                .accessibilityIdentifier("home.todayBrief.quiet")
            } else {
                subHeader("今天", systemImage: YZGlyph.sunMaxFill.symbol, tint: .orange)
                if let proposal {
                    proposalCard(proposal)
                }
                // 队列条目内联可操作（V2）+「去看看」直达对应页面（U4）
                ForEach(queue.prefix(3)) { item in interventionRow(item) }
                if queue.count > 3 {
                    Label("还有 \(queue.count - 3) 条待处理，会在接下来几天陆续出现", systemImage: YZGlyph.trayFull.symbol)
                        .font(YZTypography.meta).foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, YZSpacing.large)
    }

    /// 第二层：已验证成果（代理做完并读回确认的工作；带撤销入口）。
    /// 独立于待决事项展示：不能因为今天还有待办，就把代理已经完成的工作隐藏。
    @ViewBuilder
    private var verifiedOutcomeSection: some View {
        if let done = model.lastVerifiedAction {
            VStack(alignment: .leading, spacing: YZSpacing.small) {
                Label("已验证成果", systemImage: YZIconName.healthy.resolvedSymbol)
                    .font(YZTypography.sectionHeader)
                    .foregroundStyle(YZSemanticColor.foreground(.healthy))
                    .padding(.horizontal, YZSpacing.large)
                actionDoneCard(done)
            }
            .accessibilityIdentifier("home.verifiedOutcome")
        }
    }

    /// 第三层：待决策收件箱（待核对排在前面：它关乎账务是否与显示一致）。
    @ViewBuilder
    private var decisionInboxSection: some View {
        if let review = model.actionNeedingReview, let card = ActionReviewCardModel.make(from: review) {
            actionReviewCard(review, card: card)
        } else if let pending = model.homeDecisionEnvelope {
            actionDecisionCard(pending)
        }
    }

    /// 第四层：关注事项（本周关注 + 长期观察）——只呈现有证据且值得关注的事项。
    private var watchlistSection: some View {
        let briefItems = model.brief?.items ?? []
        let secondaryPlans = model.attentionSecondaryPlans
        let savings = model.verifiedSavings
        let upcomingCharges = homeUpcomingCharges
        let aiInsight = model.aiInsight
        return VStack(alignment: .leading, spacing: YZSpacing.small) {
            if aiInsight != nil || !briefItems.isEmpty || !secondaryPlans.isEmpty {
                subHeader("本周关注", systemImage: YZGlyph.eyeFill.symbol, tint: .teal)
                // AI 自己挑的那一条优先（它看过分类构成、目标、订阅、预测）；
                // 没有 AI 通道或模型判断"不值得打扰"时，退回确定性简报。
                if let aiInsight {
                    aiInsightCard(aiInsight)
                } else {
                    ForEach(briefItems.prefix(1), id: \.self) { briefCard($0) }
                }
                // 注意力预算（docs/47 §2.1）：最多 2 条次级关注；多出来的如实折成一句（不静默丢）。
                let budget = HomeCommandCenter.inboxBudget(primaryCount: 0, secondaryCount: secondaryPlans.count)
                ForEach(Array(secondaryPlans.prefix(budget.secondary).enumerated()), id: \.offset) { _, plan in
                    secondaryAttentionRow(plan)
                }
                if budget.hidden > 0 {
                    Text("还有 \(budget.hidden) 条关注事项，会在接下来几天陆续出现")
                        .font(YZTypography.micro)
                        .foregroundStyle(.tertiary)
                }
            }
            if !savings.isEmpty || !upcomingCharges.isEmpty || model.cancellationVerifiedAnnualMinor > 0
                || !model.chargedAgainCancellations.isEmpty {
                subHeader("长期观察", systemImage: YZGlyph.leafFill.symbol, tint: .green)
                if !savings.isEmpty {
                    let annual = savings.reduce(Int64(0)) { $0 + $1.annualMinor }
                    Label(
                        "已验证节省：取消的订阅不再扣款，一年少花约 \(YZMoney.format(minor: annual))（账本证实）",
                        systemImage: YZGlyph.checkmarkSealFill.symbol
                    )
                    .font(YZTypography.meta).foregroundStyle(.secondary)
                }
                if model.cancellationVerifiedAnnualMinor > 0 {
                    Label(
                        "已验证取消：取消的订阅没有再扣款，一年少花约 \(YZMoney.format(minor: model.cancellationVerifiedAnnualMinor))（账本证实）",
                        systemImage: YZGlyph.checkmarkSealFill.symbol
                    )
                    .font(YZTypography.meta).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if !model.chargedAgainCancellations.isEmpty {
                    Label(
                        "有 \(model.chargedAgainCancellations.count) 个订阅取消后仍在扣款，取消可能没有生效",
                        systemImage: YZGlyph.exclamationmarkTriangleFill.symbol
                    )
                    .font(YZTypography.meta).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if !upcomingCharges.isEmpty {
                    let total = upcomingCharges.reduce(Int64(0)) { $0 + $1.medianAmountMinor }
                    Label(
                        "未来 7 天有 \(upcomingCharges.count) 个订阅将扣费，合计约 \(YZMoney.format(minor: total))",
                        systemImage: YZGlyph.repeatCircle.symbol
                    )
                    .font(YZTypography.meta).foregroundStyle(.secondary)
                    Button("看看订阅看板") { selectedTab = 3 }
                        .font(YZTypography.meta)
                        .frame(minHeight: 44)
                }
            }
        }
        .padding(.horizontal, YZSpacing.large)
    }

    /// 次级关注行：塔已仲裁（非 silent、非 P4），只展示标题与一句话说明。
    private func secondaryAttentionRow(_ plan: InterventionPlan) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(plan.candidate.title)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            if !plan.candidate.detail.isEmpty {
                Text(plan.candidate.detail)
                    .font(YZTypography.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func subHeader(_ title: String, systemImage: String, tint: Color) -> some View {
        Label(title, systemImage: systemImage)
            .font(YZTypography.meta.weight(.semibold))
            .foregroundStyle(tint)
    }

    /// 洞察图标（与账本页 nudgeIcon 同一映射；RootView 内独立一份，避免跨视图引用私有方法）。
    private func insightIcon(_ kind: ProactiveNudge.Kind) -> String {
        switch kind {
        case .categorySpike: return "chart.line.uptrend.xyaxis"
        case .budgetRunningOut: return "gauge.with.needle"
        case .staleReimbursement: return "doc.text.magnifyingglass"
        case .verifiedSaving: return "checkmark.seal.fill"
        case .paydayPattern: return "banknote"
        case .weekendPattern: return "calendar"
        case .anomalousDay: return "exclamationmark.circle"
        }
    }

    /// 洞察行（本周关注）：headline + 细节，点开看逐笔证据（与账本页 nudgeSection 同一 INV-16 承诺）。
    private func insightRow(_ nudge: ProactiveNudge) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: insightIcon(nudge.kind))
                    .font(YZTypography.icon(13))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Color.teal.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text(nudge.headline).font(.subheadline.weight(.medium))
                Spacer()
            }
            Text(nudge.detail).font(YZTypography.meta).foregroundStyle(.secondary)
            if !nudge.evidence.isEmpty {
                DisclosureGroup("这些钱花在哪") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(nudge.evidence, id: \.self) { line in
                            Text(line).font(YZTypography.meta).foregroundStyle(.secondary)
                        }
                    }
                }
                .font(YZTypography.meta)
            }
        }
        .padding(YZSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
    }


    /// 可执行提议卡：AI 提议 + **两个按钮**（冲销 / 不用了）。
    ///
    /// 这是"助理"与"报表"的分界：它能请你确认一个动作，并在你点头后真的改账本。
    /// AI 从不直接写账——按钮是唯一入口，执行走既有冲销链路（留痕、可审计）。
    private func proposalCard(_ message: ActionProposalMessage) -> some View {
        let action = model.aiProposalCandidates.first { $0.id == message.proposalID }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: YZGlyph.wandAndStars.symbol)
                    .font(YZTypography.meta.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Color.orange.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text(message.headline).font(.subheadline.weight(.semibold))
                Spacer()
                Text("待你确认")
                    .font(YZTypography.meta.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Color.orange.opacity(0.13), in: Capsule())
            }
            Text(message.detail).font(YZTypography.meta).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let action {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(action.evidence, id: \.self) { line in
                            Text("· \(line)")
                                .font(YZTypography.micro).foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                } label: {
                    Text("依据（本机核对过）").font(YZTypography.meta).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 10) {
                Button {
                    Task { await model.acceptProposal(message) }
                } label: {
                    // 按钮文案必须说清"点下去会发生什么"：冲销 / 归类 / 补记 是三种不同后果。
                    let meta = Self.acceptButtonMeta(message, action: action)
                    Label(meta.title, systemImage: meta.symbol)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                Button("不用了") {
                    model.rejectProposal(message)
                }
                .frame(minHeight: 44)
                .buttonStyle(.bordered)
            }
        }
        .padding(YZSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
    }

    /// 提议卡的确认按钮文案（按动作类型区分后果）。
    /// 抽成 static 函数是因为 SwiftUI 的 ViewBuilder 里不能写 `let` + `switch` 语句。
    static func acceptButtonMeta(
        _ message: ActionProposalMessage, action: ProposedAction?
    ) -> (title: String, symbol: String) {
        switch action?.kind {
        case .classifyUncategorized:
            return ("记为「\(message.categoryName ?? "该分类")」", "tag.fill")
        case .recordMissing:
            return ("补记这笔", "plus.circle.fill")
        default:
            return ("冲销这一笔", "arrow.uturn.backward")
        }
    }

    /// AI 每日洞察：AI 自己挑的一件 + 可展开的「依据」。
    ///
    /// 为什么必须有「依据」：主动开口的前提是可信。数字全部来自本机事实包
    /// （已过 `InsightFirewall`），把引用的事实摆出来，用户才能复核而不是"AI 说了算"。
    private func aiInsightCard(_ insight: DailyInsight) -> some View {
        let tint: Color = insight.topic == "goal" ? .red
            : insight.topic == "forecast" ? .indigo
            : insight.topic == "subscription" ? .teal
            : .orange
        let symbol: String = insight.topic == "goal" ? "target"
            : insight.topic == "forecast" ? "chart.bar.xaxis"
            : insight.topic == "subscription" ? "repeat.circle"
            : "sparkles"
        let evidence = (model.aiInsightFacts?.facts ?? [])
            .filter { insight.evidenceIDs.contains($0.id) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(YZTypography.meta.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text(insight.headline).font(.subheadline.weight(.semibold))
                Spacer()
                Text("AI 分析")
                    .font(YZTypography.meta.weight(.semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(tint.opacity(0.13), in: Capsule())
            }
            Text(insight.detail).font(YZTypography.meta).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !evidence.isEmpty {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(evidence, id: \.id) { fact in
                            Text("\(fact.id)  \(fact.text)")
                                .font(YZTypography.micro)
                                .foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                } label: {
                    Text("依据（本机算的 \(evidence.count) 条）")
                        .font(YZTypography.meta)
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("查看 AI 结论的依据")
            }
        }
        .padding(YZSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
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
                    .font(YZTypography.meta.weight(.semibold))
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
                    .font(YZTypography.meta.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(workTint(item.tint).gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.title).font(.subheadline.weight(.medium))
                        Text(item.priority)
                            // 语义字号而非硬编码 9pt：9pt 既低于 Apple 的 11pt 可读底线，
                            // 也完全不随「文字大小」缩放——大字号用户会看到一枚读不出的徽标。
                            .font(.caption2.weight(.bold))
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
                    Label("知道了", systemImage: YZGlyph.checkmark.symbol).font(YZTypography.meta)
                        .frame(minHeight: 44)   // Apple: 命中区 ≥44pt（视觉可小，命中区不可小）
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .frame(minHeight: 44)
                .tint(workTint(item.tint))
                // U4 一键动作：这类事该去哪看就跳哪（分型路由与通知深链同一张表）——
                // "知道了"只是收下，"去看看"才是处理。已在首页的条目不给（自引用无意义）。
                let route = NotificationRoute.forEpisodeKey(item.episodeKey)
                if route != .home {
                    Button {
                        Task {
                            await model.respond(to: item, outcome: .acted)
                            go(to: route)
                        }
                    } label: {
                        Label("去看看", systemImage: YZGlyph.arrowRightCircle.symbol).font(YZTypography.meta)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(minHeight: 44)
                }
                Button {
                    Task { await model.respond(to: item, outcome: .dismissed) }
                } label: {
                    Label("不用了", systemImage: YZGlyph.xmark.symbol).font(YZTypography.meta)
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

    /// 分型深链的落地动作（通知点击与队列「去看看」共用一张表）。
    private func go(to route: NotificationRoute) {
        switch route {
        case .budget:
            // 预算在账本页的**概览**视角里。此前只切 Tab：用户若正停在「明细」，
            // 点进来什么都看不到——分型后通知才真的是入口。
            selectedTab = 1
            requestedLedgerScope = "overview"
            requestedLedgerChangeID = UUID()
        case .ledger:
            selectedTab = 1
            requestedLedgerScope = "overview"
            requestedLedgerChangeID = UUID()
        case .home: selectedTab = 0
        case .profile: selectedTab = 3
        case .finance: selectedTab = 2
        case .review:
            selectedTab = 1
            showWeeklyReview = true
        }
    }

    // MARK: - 财务页四层（审计 P4 / P1-f）：统一快照驱动

    /// 第一层：财务健康（确定性分级 + 逐条理由，不是黑箱分数）。
    @ViewBuilder
    private var intelligenceHealthCard: some View {
        if let snapshot = model.intelligenceSnapshot {
            let level: YZSemanticLevel = {
                switch snapshot.health.level {
                case .strong, .healthy: return .healthy
                case .attention: return .attention
                case .atRisk: return .risk
                case .unknownLevel: return .neutral
                }
            }()
            VStack(alignment: .leading, spacing: YZSpacing.medium) {
                YZSectionHeader(
                    "财务健康：\(snapshot.health.level.rawValue)",
                    systemImage: level.systemImage,
                    subtitle: snapshot.health.reasons.joined(separator: "；"),
                    tint: YZSemanticColor.foreground(level)
                )
                // 指标格：月均可存 / 收入规律 / 固定承诺 / 可变支出
                HStack(alignment: .top, spacing: YZSpacing.large) {
                    YZFinancialMetric(
                        title: "每月能存",
                        amount: snapshot.expense.hasEnoughData && snapshot.income.regularity != .insufficientData
                            ? YZMoney.format(minor: max(0, (snapshot.income.monthlyAverageMinor ?? 0) - (snapshot.expense.monthlyExpenseMinor ?? 0)))
                            : "还看不出来",
                        caption: snapshot.income.regularity == .irregular ? "收入不规律，不按月均编数" : "规律收入月均 − 月均支出",
                        level: .healthy
                    )
                    YZFinancialMetric(
                        title: "月均支出",
                        amount: snapshot.expense.monthlyExpenseMinor.map { YZMoney.format(minor: (($0 / 100) * 100)) } ?? "记录中",
                        caption: snapshot.expense.monthlyExpenseMinor == nil ? "记账不满一个月" : "固定 \(YZMoney.format(minor: snapshot.expense.committedMonthlyMinor)) · 可变 \(YZMoney.format(minor: (snapshot.expense.variableMonthlyMinor ?? 0) / 100 * 100))",
                        level: .neutral
                    )
                }
                if !snapshot.income.evidence.isEmpty || !snapshot.expense.evidence.isEmpty {
                    YZEvidencePanel(rows: snapshot.income.evidence + snapshot.expense.evidence, title: "这些数字怎么来的")
                }
            }
            .padding(YZSpacing.large)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
            .padding(.horizontal, YZSpacing.large)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("finance-health-card")
            .accessibilityLabel("财务健康 \(snapshot.health.level.rawValue)")
        }
    }

    /// 第二层：未来 90 天风险（有限条目；每条数字证据；健康账本不出声或只留信息级提示）。
    @ViewBuilder
    private var intelligenceRiskSection: some View {
        if let snapshot = model.intelligenceSnapshot, !snapshot.risks.isEmpty {
            VStack(alignment: .leading, spacing: YZSpacing.small) {
                YZSectionHeader("未来 90 天要留意的事", systemImage: YZGlyph.exclamationmarkShield.symbol, subtitle: "每条都带数字依据")
                ForEach(Array(snapshot.risks.prefix(4).enumerated()), id: \.offset) { _, risk in
                    YZRiskIndicator(level: Self.semanticLevel(for: risk.severity), title: risk.title, detail: risk.detail)
                }
            }
            .padding(YZSpacing.large)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
            .padding(.horizontal, YZSpacing.large)
            .accessibilityIdentifier("finance-risk-section")
        }
    }

    /// 第三层：事件驱动现金流（基准 / 压力 / 上行）——按日期推演，露出"发薪前那几天"。
    @ViewBuilder
    private var eventCashflowCard: some View {
        if let snapshot = model.intelligenceSnapshot, !snapshot.scenarios.isEmpty {
            let base = snapshot.scenarios.first { $0.kind == .base }
            let stress = snapshot.scenarios.first { $0.kind == .stress }
            let upside = snapshot.scenarios.first { $0.kind == .upside }
            VStack(alignment: .leading, spacing: YZSpacing.medium) {
                YZSectionHeader(
                    "未来 90 天现金流：按日期推演",
                    systemImage: YZGlyph.calendarBadgeClock.symbol,
                    subtitle: "工资哪天到、房贷哪天扣——按事件走，不是把净额平摊到每天"
                )
                HStack(alignment: .top, spacing: YZSpacing.large) {
                    scenarioMetric("基准", base)
                    scenarioMetric("压力", stress)
                    scenarioMetric("上行", upside)
                }
                if let stress, let first = stress.simulation.firstBreachDate {
                    YZRiskIndicator(
                        level: .risk, title: "压力情景下会在 \(Self.shortDateLabel(first)) 透支",
                        detail: "最低 \(YZMoney.format(minor: stress.simulation.minimum.balanceMinor))；假设：\(stress.assumptions.explanation)"
                    )
                } else if let base, !base.simulation.riskDates.isEmpty {
                    YZRiskIndicator(
                        level: .attention, title: "有 \(base.simulation.riskDates.count) 天余额低于安全底线",
                        detail: "最低 \(YZMoney.format(minor: base.simulation.minimum.balanceMinor))（\(Self.shortDateLabel(base.simulation.minimum.date))）"
                    )
                }
                if let base, !base.simulation.evidence.isEmpty {
                    YZEvidencePanel(rows: base.simulation.evidence, title: "最近的日期化事件")
                }
                if let plan = snapshot.goalPlan {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(plan.feasible ? "目标一起看：都来得及" : "目标一起看：有 \(plan.allocations.filter { !$0.feasible }.count) 个来不及")
                            .font(YZTypography.meta.weight(.semibold))
                        Text(plan.conclusion)
                            .font(YZTypography.micro)
                            .foregroundStyle(plan.feasible ? Color.secondary : YZSemanticColor.foreground(.attention))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(YZSpacing.large)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
            .padding(.horizontal, YZSpacing.large)
            .accessibilityIdentifier("finance-cashflow-card")
        }
    }

    @ViewBuilder
    private func scenarioMetric(_ title: String, _ scenario: CashflowScenario?) -> some View {
        if let scenario {
            let min = scenario.simulation.minimum.balanceMinor
            YZFinancialMetric(
                title: title,
                amount: YZMoney.format(minor: min),
                caption: "最低（\(Self.shortDateLabel(scenario.simulation.minimum.date))）",
                level: min < 0 ? .risk : (scenario.kind == .stress ? .attention : .neutral)
            )
        }
    }

    nonisolated static func semanticLevel(for severity: FinancialRisk.Severity) -> YZSemanticLevel {
        switch severity {
        case .high: return .risk
        case .medium: return .attention
        case .info: return .info
        }
    }

    /// 第四层：趋势与目标。预测与目标是同一类「往后看」的信息，合并为一张卡。
    @ViewBuilder
    private var trendAndGoalsSection: some View {
        VStack(alignment: .leading, spacing: YZSpacing.small) {
            HStack {
                Label("趋势与目标", systemImage: YZGlyph.chartLineFlattrendXyaxis.symbol)
                    .font(YZTypography.sectionHeader)
                    .foregroundStyle(.indigo)
                Spacer()
                Button {
                    goalInput = ""
                    showGoalCreator = true
                } label: {
                    Label("用一句话建目标", systemImage: YZGlyph.plusCircleFill.symbol)
                        .font(YZTypography.meta)
                        .frame(minHeight: 44)
                }
            }

            // 门控 2/3：趋势预测需要模型 → Pro（免费用户看到一张说明卡，而不是空白）
            if !model.allows(.advancedAnalysis) {
                ProLockedCard(feature: .advancedAnalysis)
            } else if let forecast = model.forecast {
                let flow = model.cashflow(for: .month)
                let calibrated = model.calibratedForecast
                let shown = calibrated ?? CalibratedForecast(
                    p10Minor: forecast.p10Minor, p50Minor: forecast.p50Minor, p90Minor: forecast.p90Minor,
                    rawP50Minor: forecast.p50Minor, intervalFactor: 1, biasAppliedPercent: 0,
                    reliability: nil, label: ""
                )
                let projectedNet = flow.incomeMinor - shown.p50Minor
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("约 " + YZMoney.format(minor: shown.p50Minor, approximate: true))
                            .font(.title3.weight(.semibold)).monospacedDigit()
                        Text("本月预计支出").font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                    // 区间可信度门槛：p10 过低（数据稀疏、波动过大）时只报 P50，不展示荒诞区间
                    if shown.p10Minor >= shown.p50Minor * 2 / 5 {
                        Text("区间 " + YZMoney.format(minor: shown.p10Minor, approximate: true)
                             + "–" + YZMoney.format(minor: shown.p90Minor, approximate: true)
                             + " · 预计结余 约 " + YZMoney.format(minor: projectedNet, approximate: true))
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    } else {
                        Text("预计结余 约 " + YZMoney.format(minor: projectedNet, approximate: true)
                             + " · 记账天数越多，区间越准")
                            .font(YZTypography.meta).foregroundStyle(.secondary)
                    }
                    // 校准闭环（审计 P1-10）：预测可靠不可靠，用"到期对账"的结果说话
                    if !shown.label.isEmpty {
                        let level: YZSemanticLevel = {
                            switch shown.reliability {
                            case .reliable?: return .healthy
                            case .biased?, .underCovered?: return .attention
                            case .unreliable?: return .risk
                            default: return .info
                            }
                        }()
                        Label(shown.label, systemImage: level.systemImage)
                            .font(YZTypography.micro)
                            .foregroundStyle(YZSemanticColor.foreground(level))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityIdentifier("finance-forecast-card")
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
                        } label: { Label("删除目标", systemImage: YZGlyph.trash.symbol) }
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
                    Label("30 天现金流", systemImage: YZGlyph.chartXyaxisLine.symbol)
                        .font(YZTypography.sectionHeader)
                        .foregroundStyle(.indigo)
                        .popoverTip(ChartScrubTip())
                    Spacer()
                    if let breach = timeline.breachDate {
                        Label("预计 " + Self.shortDateLabel(breach) + " 触底", systemImage: YZGlyph.exclamationmarkTriangleFill.symbol)
                            .font(YZTypography.meta.weight(.semibold)).foregroundStyle(.orange)
                    } else {
                        Label("不会击穿底线", systemImage: YZGlyph.checkmarkShieldFill.symbol)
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
                            .font(YZTypography.micro)
                    }
                }
                .frame(height: 132)

                HStack(spacing: 12) {
                    Label("最低 " + YZMoney.format(minor: minimum.balanceMinor),
                          systemImage: YZGlyph.arrowDownToLine.symbol)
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
                    Label("财务状态", systemImage: YZGlyph.gaugeWithDotsNeedle33percent.symbol)
                        .font(YZTypography.sectionHeader)
                        .foregroundStyle(.teal)
                    Spacer()
                    Text(sheet.health.level.rawValue)
                        .font(YZTypography.meta.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(healthTint(sheet.health.level).opacity(0.16), in: Capsule())
                        .foregroundStyle(healthTint(sheet.health.level))
                }
                // 多币种净值（V10）：有外币折算时展示"含外币折算"的合计——
                // 否则海外有资产/欠款的人看到的净值是残缺的；口径写在标签里，不让用户猜。
                let includesForeign = sheet.foreignConvertedAssetsMinor > 0
                    || sheet.foreignConvertedLiabilitiesMinor > 0
                let shownNetWorth = includesForeign
                    ? sheet.netWorthIncludingForeignMinor : sheet.netWorthMinor
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(YZMoney.format(minor: shownNetWorth))
                        .font(.title2.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(shownNetWorth < 0 ? .red : .primary)
                    Text(includesForeign ? "净值（含外币折算）" : "净值")
                        .font(YZTypography.meta).foregroundStyle(.secondary)
                }
                if !sheet.foreignConversionComplete {
                    // Fail Closed：缺汇率的币种不折算也不猜，但必须让人看见"没算进去"。
                    let names = sheet.foreignUnconvertedCurrencies
                        .map(\.rawValue).sorted().joined(separator: "、")
                    Text("外币未折算：\(names)（暂缺汇率，未计入上方净值）")
                        .font(YZTypography.meta).foregroundStyle(.orange)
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
                if !sheet.foreignLines.isEmpty {
                    Divider()
                    foreignAccountSection(sheet.foreignLines, rates: sheet.foreignRatesUsed)
                }
                cashFlowChart
                if model.netWorthHistory.count > 1 {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Label("净值走势（近 12 周）", systemImage: YZGlyph.chartLineUptrendXyaxis.symbol)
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
                                            .font(YZTypography.micro)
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

    /// 外币账户分组展示：按币种分列、**不跨币种相加**（INV-01/02）。
    /// 折算是统计层的事，这里的余额是原币真值——把日元当人民币加进净值会凭空造钱。
    @ViewBuilder
    private func foreignAccountSection(
        _ lines: [CurrencyCode: [BalanceSheet.Line]],
        rates: [CurrencyCode: Decimal]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("外币账户", systemImage: YZGlyph.globeAmericas.symbol)
                .font(YZTypography.sectionHeader)
                .foregroundStyle(.teal)
            ForEach(lines.keys.sorted { $0.rawValue < $1.rawValue }, id: \.self) { code in
                if let group = lines[code] {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(group, id: \.accountID) { line in
                            HStack {
                                Text(line.name).font(YZTypography.primary).foregroundStyle(.primary)
                                Spacer()
                                Text(MoneyText.format(minor: line.balanceMinor, currencyCode: code.rawValue, minorUnitScale: code.minorUnitScale))
                                    .font(YZTypography.primary).monospacedDigit()
                                    .foregroundStyle(.primary)
                            }
                            // 折算值（审计可复核）：原币 × 汇率 = 人民币。
                            // 缺汇率时明确写"未折算"而不是留空（留空会被读成 0）。
                            if let rate = rates[code],
                               let converted = FXConversion.effectMinorForSigned(
                                   amountMinor: line.balanceMinor, rate: rate,
                                   from: code, to: .cny
                               ) {
                                Text("≈ \(YZMoney.format(minor: converted))（汇率 \(NSDecimalNumber(decimal: rate).stringValue)）")
                                    .font(YZTypography.micro).foregroundStyle(.secondary)
                            } else {
                                Text("未折算（暂缺汇率）")
                                    .font(YZTypography.micro).foregroundStyle(.orange)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            Text("外币按原币显示；有汇率的已折算进上方净值（见每行折算值）")
                .font(YZTypography.meta).foregroundStyle(.secondary)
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
        case .adjustment: return "scale.3d"
        }
    }

    static func typeTint(_ type: TransactionType) -> Color {
        switch type {
        case .expense: return .teal
        case .income: return .green
        case .transfer: return .blue
        case .refund: return .orange
        case .adjustment: return .gray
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

    /// 事件时间线的日期分组头（「10月2日 周五」）。
    static let dayHeader: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 EEE"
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

// MARK: - 通知点击深链

/// UNUserNotificationCenterDelegate：点通知 → 发一个 NotificationCenter 事件。
/// （SwiftUI 场景里没有 AppDelegate，桥一层最省事；事件名见 YuzhangApp.init。）
final class NotificationTapBridge: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = NotificationTapBridge()
    /// 前台也展示横幅（否则 App 开着时点不到，测试都不好做）
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        // U3 分型深链：userInfo 带 route，首页据此跳到与内容对应的页面
        let route = (response.notification.request.content.userInfo[NotificationRoute.userInfoKey]
            as? String) ?? NotificationRoute.review.rawValue
        NotificationCenter.default.post(
            name: .init("yuzhang.notificationTap"),
            object: nil,
            userInfo: [
                "identifier": response.notification.request.identifier,
                NotificationRoute.userInfoKey: route,
            ]
        )
    }
}

// MARK: - 问语账输入条（语音 + 打字同权）

/// 顶部级 struct（**不放 RootView 内**——上次嵌套+行号手术把结构切坏过，教训见编辑安全）。
/// 麦克风与首页同一套服务：设备端转写、音频不上传；识别文本填进同一个输入框，
/// 问什么由用户复核后点「问」——语音不是"直接提交"，与打字路径完全同权。
struct AskInputBar: View {
    @Environment(AppModel.self) private var model
    @State private var speech = SpeechInputService()
    @FocusState private var focused: Bool
    /// 触控目标随 Dynamic Type 缩放（基准 44pt = Apple HIG 下限，无障碍硬指标）。
    /// 固定 34pt 是"看着小巧"换来的问题：大字号用户点不中。
    @ScaledMetric(relativeTo: .body) private var micSide: CGFloat = YZSpacing.barControlSide

    private var isListening: Bool {
        if case .listening = speech.state { return true }
        return false
    }

    var body: some View {
        // @Observable + @Environment 取 Binding 的标准姿势：body 内局部重绑定
        @Bindable var model = model

        HStack(spacing: 8) {
            Button {
                Task {
                    if isListening {
                        let text = await speech.stop()
                        if !text.isEmpty {
                            model.askInput = model.askInput.isEmpty ? text : model.askInput + " " + text
                        }
                    } else {
                        await speech.start()
                    }
                }
            } label: {
                Group {
                    if isListening {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: YZGlyph.micFill.symbol)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .frame(width: micSide, height: micSide)
                .background(Color.accentColor.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isListening ? "停止语音" : "语音提问")

            TextField(isListening ? "正在听…说完点麦克风" : "问语账：这个月为什么花这么多？",
                      text: $model.askInput)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { Task { await model.ask() } }
                .disabled(model.askInFlight)

            if model.askInFlight {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在算…").font(YZTypography.meta).foregroundStyle(.secondary)
                }
                .frame(minWidth: 76)
            }
            Button("问") { Task { await model.ask() } }
                .buttonStyle(.borderedProminent)
                .disabled(model.askInFlight)
        }
        .padding()
        .background(.bar)
    }
}
