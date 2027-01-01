import Foundation
import BackgroundTasks
import UserNotifications
import YuzhangAI
import YuzhangData
import YuzhangDomain
import YuzhangFinance
import YuzhangProduct
import YuzhangShared

// 后台主动式：App 没打开时也能算出"今天最值得说的一件事"，并落盘/推送。
//
// 为什么需要它：没有后台刷新时，所谓"每日洞察"实际是"你打开 App 的那一刻才算"——
// 助理不能只在你看它的时候才工作。
//
// 三条边界（与前台同一套纪律）：
//   1. **只读账本**：后台不改任何账目，只生成洞察与通知；
//   2. **同一道发布门**：账本不完整 → 不发带确定数字的通知；
//   3. **失败不吭声、下次再来**：任何异常都返回 false 并重新排程，
//      绝不因为一次失败就永久停摆（iOS 的后台调度本来就是 best-effort）。
//
// iOS 只给 ~30 秒预算，所以这里**只跑一次模型调用**（洞察）；
// 归类/提议等依赖用户交互的部分不在后台做。

@MainActor
enum BackgroundRefresh {
    static let taskIdentifier = "com.yuzhang.app.refresh"

    /// 在 App 启动早期调用（必须早于 didFinishLaunching 结束）。
    static func register() {
        let ok = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: taskIdentifier, using: nil
        ) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handle(refresh)
        }
        if !ok {
            YuzhangLog.info("后台刷新注册失败（模拟器/未授权时属正常）")
        }
    }

    /// 排下一次。每次被唤起时**先**排下一次，避免一次失败就永久停摆。
    static func scheduleNext(after now: Date = Date()) {
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = nextEarliestDate(after: now)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            YuzhangLog.info("后台刷新排程失败：\(String(reflecting: error))")
        }
    }

    /// 下一次最早什么时候跑：每天 8:30（与 9:00 的简报推送错开，
    /// 留出算完再覆盖当日推送的时间）。
    static func nextEarliestDate(after now: Date, calendar: Calendar = .current) -> Date {
        let today = calendar.date(bySettingHour: 8, minute: 30, second: 0, of: now)
            ?? now.addingTimeInterval(6 * 3_600)
        if today > now { return today }
        return calendar.date(byAdding: .day, value: 1, to: today) ?? now.addingTimeInterval(12 * 3_600)
    }

    static func handle(_ task: BGAppRefreshTask) {
        scheduleNext()
        let work = Task { @MainActor in
            let succeeded = await runOnce()
            task.setTaskCompleted(success: succeeded)
        }
        task.expirationHandler = {
            // 超时：取消模型调用，按失败收尾（下次照常排程）。
            work.cancel()
        }
    }

    /// 真正的工作单元。返回是否成功（供 BGTaskScheduler 统计）。
    /// 也被 DEBUG QA 钩子直接调用（模拟器基本不触发后台任务，只能这样验收）。
    @discardableResult
    static func runOnce(now: Date = Date()) async -> Bool {
        guard smartCategorizationConfigured else { return true }   // 没开 AI，无事可做
        guard let credentials = resolvedCredentials() else { return true }
        let key = credentials.key
        let baseURL = credentials.baseURL
        let model = credentials.model

        guard let store = try? await LedgerStore.open(
            path: AppDataDirectory.url.appending(path: "yuzhang.sqlite").path
        ) else { return false }

        // B3：先把领域事件队列排空（确定性派生状态：订阅验证 + 过期信封）。
        // 与"是否配置云端 AI"无关——事件积压不能因为用户没配 Key 就不处理。
        let drainReport = await BackgroundEventWork.drain(store: store, now: now)
        if drainReport.failed > 0 {
            YuzhangLog.warning("后台事件处理有失败（保留重试）：\(drainReport.lastError ?? "")")
        }

        do {
            let snapshot = try await store.readLedgerSnapshot()
            let integrity = await store.integrityReport().summary
            // 读失败走外层 catch：不拿"没有目标"的假前提去算并推送洞察。
            let goals = try await store.fetchGoals()
            let calendar = Calendar.current
            let monthStart = calendar.date(
                from: calendar.dateComponents([.year, .month], from: now)
            ) ?? now
            let lastMonthStart = calendar.date(byAdding: .month, value: -1, to: monthStart) ?? monthStart
            let current = DateInterval(start: monthStart, end: now)
            let baseline = DateInterval(start: lastMonthStart, duration: 30 * 86_400)

            let recurring = RecurringEngine.detect(
                transactions: snapshot.transactions, categories: snapshot.categories,
                currency: .cny, reference: now
            )
            let forecast = ForecastEngine.expenseForecast(
                transactions: snapshot.transactions, reference: now,
                lookbackDays: 30, days: 30, currency: .cny
            )
            let facts = InsightFactBuilder.build(
                transactions: snapshot.transactions, categories: snapshot.categories,
                goals: goals, recurring: recurring, forecast: forecast,
                current: current, baseline: baseline, currency: .cny,
                reference: now, timeZone: .current, periodLabel: "本月至今", calendar: calendar
            )
            guard !facts.isEmpty else { return true }

            // 同一道发布门：账本不完整就不发布带数字的结论。
            let financialSnapshot = try? FinancialSnapshotBuilder.build(
                accounts: snapshot.accounts, events: snapshot.events,
                ledgerVersion: snapshot.ledgerVersion, ledgerGeneration: snapshot.ledgerGeneration,
                integrity: integrity, now: now
            )
            let verdict = FinancialConclusionGate.verdict(
                for: financialSnapshot?.completeness ?? .unknown
            )
            guard verdict.allowsAnyConclusion else { return true }

            let gateway = RecordingLLMGateway(
                inner: Self.provider(baseURL: baseURL, key: key, model: model, facts: facts),
                recorder: store, agent: "BackgroundInsight", modelName: model
            )
            guard let insight = try await DailyInsightAgent(gateway: gateway).insight(facts: facts)
            else { return true }   // 模型判断"没什么值得说"——合法的空结果

            let dayKey = AppModel.insightDayKey(now, timeZone: .current)
            let cacheKey = "\(dayKey)#v\(snapshot.ledgerVersion)"
            AppModel.persistDailyInsight(insight, key: cacheKey)

            // 推送：只有用户开了摘要才推；账本不完整时去掉确定数字的前缀规则与前台一致。
            if UserDefaults.standard.bool(forKey: "yuzhang.weeklyPush.enabled") {
                await scheduleNotification(
                    headline: verdict.allowsAssertiveNumbers ? insight.headline : "（数据不完整）" + insight.headline,
                    body: verdict.allowsAssertiveNumbers ? insight.detail : nil,
                    now: now, calendar: calendar
                )
            }
            return true
        } catch {
            YuzhangLog.info("后台洞察失败：\(String(reflecting: error))")
            return false
        }
    }

    private static func scheduleNotification(
        headline: String, body: String?, now: Date, calendar: Calendar
    ) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
        else { return }

        let content = UNMutableNotificationContent()
        content.title = "语账"
        content.body = body.map { "\(headline)\n\($0)" } ?? headline
        // 后台跑完离 9:00 还有半小时时，就按 9:00 推；晚了就 10 分钟后推。
        let nine = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: now)
        let fireDate = max(nine ?? now, now.addingTimeInterval(10 * 60))
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        // 与前台同一 identifier：谁最后写谁生效，避免一天两条。
        let request = UNNotificationRequest(
            identifier: "yuzhang.daily-brief", content: content, trigger: trigger
        )
        do { try await center.add(request) }
        catch { YuzhangLog.info("后台推送排程失败：\(String(reflecting: error))") }
    }

    /// 真实 provider；DEBUG 下可用 `yuzhang.debugMockAI` 换成 Mock。
    ///
    /// 为什么需要 Mock：后台任务在模拟器里基本不触发，而免费额度经常被用完，
    /// 那时**整条后台链路（事实包 → 代理 → 防火墙 → 落盘 → 通知）就完全没法验证**。
    /// Mock 走的是同一个 `DailyInsightAgent` 与同一道防火墙，只是不联网。
    private static func provider(
        baseURL: URL, key: String, model: String, facts: InsightFacts
    ) -> any LLMGateway {
        #if DEBUG
        if DebugFlags.bool("yuzhang.debugMockAI") {
            let mock = MockLLMGateway()
            let evidenceID = facts.facts.first?.id ?? "S1"
            mock.register(type: DailyInsight.self) { _ in
                DailyInsight(
                    topic: "spending",
                    headline: "后台洞察（模拟）",
                    detail: "这条来自后台管线，用于验证链路是否打通。",
                    evidenceIDs: [evidenceID]
                )
            }
            return mock
        }
        #endif
        return OpenAICompatibleProvider(config: OpenAICompatibleConfig(
            baseURL: baseURL, apiKey: key, model: model
        ))
    }

    /// 解析云端凭据：正常路径走 Keychain；DEBUG 下允许读 QA 注入的沙盒 JSON
    /// （`simctl` 无法手输密钥，没有这条后台逻辑在模拟器里永远测不到）。
    private static func resolvedCredentials() -> (key: String, baseURL: URL, model: String)? {
        let defaults = UserDefaults.standard
        var key = AppModel.secrets.read(AppSecrets.legacyCloudAPIKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var baseURLText = defaults.string(forKey: "yuzhang.cloudAI.baseURL") ?? ""
        var model = defaults.string(forKey: "yuzhang.cloudAI.model") ?? ""

        #if DEBUG
        // QA 注入是**显式覆盖**（不是"仅在没有 Key 时兜底"）：
        // Keychain 里可能躺着早前测试留下的过期 Key，后台会静默用它而失败，
        // 看起来像"后台刷新坏了"（我因此排查了一轮）。
        if let path = DebugFlags.string("yuzhang.debugCloudKeyPath"), !path.isEmpty,
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: String],
           let injected = object["apiKey"], !injected.isEmpty {
            key = injected.trimmingCharacters(in: .whitespacesAndNewlines)
            if let base = object["baseURL"], !base.isEmpty { baseURLText = base }
            if let injectedModel = object["model"], !injectedModel.isEmpty { model = injectedModel }
        }
        #endif

        guard !key.isEmpty, let baseURL = URL(string: baseURLText), !model.isEmpty else { return nil }
        return (key, baseURL, model)
    }

    /// 用户是否启用了智能归类（= 接受 AI 分析账本）。
    private static var smartCategorizationConfigured: Bool {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "yuzhang.smartCategorization.enabled") == nil {
            return !AppModel.loadCloudAPIKey().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return defaults.bool(forKey: "yuzhang.smartCategorization.enabled")
    }
}
