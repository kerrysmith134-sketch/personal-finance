# 主动式财务秘书：让 Chief-of-Staff 真正上岗

## Context

用户判定：分析功能太单薄，AI 应该把这里做深成差异化——一个主动式的贴身财务秘书，根据分析与洞见**主动提醒、主动建议**。

调查结论（三份并行盘点）：内核厚、产品面薄。ControlTower（注意力预算/7 通道/P0-P4 优先级/推送四问/Episode 11 态状态机，ChiefOfStaff.swift 442 行）全部建成且有测试，但：
- **三套并行体系互不相通**：ProactiveNudgeEngine（nudge，不过注意力预算）、ControlTower（workQueue）、maybeNotifyPrimaryInsight（每日推送）各走各的；
- **触发器只有一条腿**：9 种 ControlTowerTrigger 只有 .appLaunch 被用（YuzhangApp.swift:2058）；
- **控制塔不会说话**：.urgentAlert/.notification 通道从不发系统通知，workQueue 只进 App 内；
- **习惯级信号算了不消费**：发薪后 7 天占比（postPayday7dSharePercent）、周末强度（weekdayProfile）、异常日（anomalousDays）、SpendingPace 波动——只进画像页，从不变成提醒；
- **5 个死引擎**：ReplanningEngine、FailureAttributionEngine、ProactiveEngine、ForecastEngine.backtest、Episode 状态机；
- **自主档位脱钩**：.insight/.reminder 档位可设置但没有任何打扰路径读它；
- **通知深链不分型**：所有通知点击都跳同一个地方（周报）。

本计划不重写内核——把秘书的**眼**（习惯级洞察）、**嘴**（真通知+分型深链）、**手**（一键动作）接上，并让 LLM 承担它该承担的：贴心措辞（数字仍 100% 来自引擎，INV-02/INV-08/INV-16 铁律不动）。

## 工作单元（按序执行，每个单元 TDD + 门禁绿 + commit/push）

### U1 引擎：习惯级洞察（秘书开始懂你的节奏）
`ProactiveNudgeEngine` 新增 `habitNudges(...)`（Sources/YuzhangFinance/Intelligence/ProactiveNudgeEngine.swift），3 个新 kind：
- `.paydayPattern`：发薪后 7 天消费占全月比异常（逻辑源自 ProfileAndTimeline.swift:249 + IncomeModelEngine.model P1Engines.swift:30 的发薪识别）
- `.weekendPattern`：周末强度显著高（复用 LedgerAnalytics.weekdayProfile，LedgerAnalytics.swift:154）
- `.anomalousDay`：单日异常消费（复用 LedgerAnalytics.anomalousDays 中位数×2 判定，:182），带逐笔 evidence（照 categorySpike 的 evidence 填法 ：166-191）

稳定 id 内嵌周/月键防重复打扰（照现有 monthKey 范式 :252）。冷启动守卫：数据 <14 天不出习惯类判断（与异常检测同规矩）。测试加进 Tests/YuzhangFinanceTests/ProactiveNudgeEngineTests.swift（含证据链、去重、冷启动守卫）。

### U2 引擎：三套体系收编为一（ControlTower 成为唯一大脑）
- `buildIntelligenceSnapshot`（YuzhangApp.swift:1903）：nudges 与习惯洞察不再直插 attentionSection，全部转成 `IntelligenceCandidate` 进 `ControlTower.evaluate`（统一过注意力预算、episodeKey 去重、通道降级）；
- 触发器接线：refresh 按起因传真实 trigger（transactionRecorded / stateChanged / goalChanged / scheduledReview），替代固定 .appLaunch；
- Episode 状态机最小接线：同 episodeKey 推进状态（new→reminded→acted），已处理的事不再反复提。

### U3 App：通知闭环（秘书开口说话）
- ControlTower 的 urgentAlert / primary 结论过 `NotificationGate.canPush` 四问（ChiefOfStaff.swift:215）后发**真系统通知**（UNUserNotificationCenter），取代现在只跟 BriefEngine 挂钩的 maybeNotifyPrimaryInsight（YuzhangApp.swift:2614）；
- 通知深链分型路由：通知 identifier 携带 kind，NotificationTapBridge（YuzhangApp.swift:6413）按 kind 跳对应位置（预算→账本页、报销→待确认、订阅→画像页），不再一律跳周报；
- 自主档位接管打扰：.insight/.reminder 档位映射到日预算与安静时段（AutonomySettings.swift:15），Me 页「只有需要你注意的事才单独提醒」从硬编码变成档位驱动；
- QA 钩子：`yuzhang.debugForceNudge` 强制生成一条可通知的候选（模拟器/真机确定性验收通知链路——当前通知链路无任何测试钩子）。

### U4 App：秘书简报 UI（首页第二层升级）
- 「需要你注意」升级为「秘书简报」三段：**今天**（queue 前 2 条）/ **本周关注**（nudges+brief）/ **长期观察**（已验证节省、订阅将扣费）；
- workQueue 条目从「知道了/不用了」升级为**一键动作**：预算将超→「改成建议额度」（走 BudgetSuggestionEngine.plan，YuzhangApp.swift:1948，仍需确认式应用，INV-08 建议≠执行）；报销→「去报销」；订阅→「看订阅看板」；
- 空态保留品牌化文案（现有「本月节奏在预期内」）。

### U5 AI：秘书语气（LLM 只做措辞，不碰数字）
- brief headline / nudge 文案经 `ExplanationAgent.explain`（Sources/YuzhangAI/ExplanationAgent.swift:39）升级为贴心第二人称语气：走 buildAgentGateway 三级回落（PCC→自配 Key→确定性，YuzhangApp.swift:1556），不可用即原文（INV-18 离线降级）；
- 周报 WeeklyReviewSheet 顶部加一段 LLM 归纳（数字全部由引擎喂给提示词；Numeric Verification ExplanationAgent.swift:63 保证出现引擎外数字即退回模板）；
- 出网自动过 CloudScrubber（OpenAICompatibleProvider.swift:79 已是唯一出网点，零新增接线）。

### U6 引擎复活：目标偏离重规划（差异化闭环收尾）
- `ReplanningEngine.replan`（Replanning.swift:185）接进 workQueue：目标 offTrack 时生成「三个追赶方案 + 推荐影响最小」候选（复用 V4 RecommendationEngine 范式与 QuickConfirm 交互）；
- 失败归因 `FailureAttributionEngine.attribute`（:99）随同接线：用户拒绝方案（userRejected）不再触发重规划。

## 验证
- 每单元 `swift test` 全量绿（现 1800 条为基数新增）+ `gate.sh` 产物断言过；
- U3 后：模拟器 debugForceNudge 验收系统通知横幅 + 分型深链跳转截图；
- U4 后：模拟器截图秘书简报三段 + 一键动作流（含确认式预算调整）；
- 每个可见单元完成后真机安装（YZ_SKIP_WIDGET=1，装后还原 project.yml 并 xcodegen generate），让你在手机上实际收到第一条主动提醒；
- 铁律自检：所有呈现数字可 ≤3 次点击回原始交易（INV-16）；无 Key 用户获得完整确定性秘书（措辞朴素但数字一样准）。
