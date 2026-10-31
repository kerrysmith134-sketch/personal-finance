# 断链接线 + UI/UX 美化

## Context

两轮只读审计（引擎 vs UI、UI/UX）后确认：**内核厚、产品面薄的老问题仍在**。核心发现：

**真断链（引擎算了、UI 永远看不到 / 测试与线上规则漂移）**
1. `YuzhangApp.swift:2257` 把 `PersonalModelModulesBuilder.build(...)` 的结果整个丢弃（`_ =`）——11 个行为模块（消费弹性、风险姿态、财务身份、注意力偏好、储蓄行为等）每次刷新都算一遍然后扔掉，注释还写着"供 get_profile 与画像页"，实际 `get_profile` 返回的是 `PersonalProfile`、画像页显示的是 `personalModel`，两边都不是这份模块。这是投入产出比最高的修复。
2. `RecordPipeline.suggestionJudgement`（`:803`）是有单测的确定性判据，但**生产从不调用**——管道在 `:377` 硬编码 `origin = .historicalMatch`，`.novel` 只靠 App 侧 SmartCategorizer 覆写。测试与线上规则不是同一段代码 = "测试给假信心"。
3. Episode 生命周期整条链（`ChiefOfStaff.swift:293` 状态机 + `LedgerStore+Ports.swift:1399/1418` 读写 + `Migrations.swift:740` 建表）**App 一次没调**，`financial_episodes` 永远空；`fetchPriorityDecisions`（`:1451`）只写不读，控制塔"为什么选这条"的审计链无法回看。
4. `ForecastEngine.backtest`（`FinancialEngines.swift:554`）只活在测试里；`learningInput.forecastBacktest` 恒为 `nil`（`YuzhangApp.swift:2255`）→ "预测校准度：已校准/未校准"文案永远渲染不出来。
5. `AnalysisSnapshot` 三个死字段：`contribution`（超支归因算了但 `AnalysisMatrix.metrics` 不渲染）、`savingsObservedDays`、`forecastDays`（"诚实口径"零消费者，用户会把 12 天观察值当月储蓄率读）。
6. `NotificationRoute` 对 `"reimbursement"` 前缀失配（`NotificationRoute.swift:35` 只认 `staleReimbursement`）→ 待报销通知落兜底 `.review`。
7. 死词汇表：`GoalStatus`（`Goal.swift:6`）、`MemorySource`（`Memory.swift:78`）、`YZBarControl`（`RecordViews.swift:478`）全仓零引用；`WipeReport` 被 `_ =` 丢弃（`YuzhangApp.swift:1045`）。

**UI/UX 硬伤**
- 卡片容器**零封装**：`RoundedRectangle(YZRadius.card)` + `.background.secondary` 手抄 17+ 处；圆角 8/9/10/12/16 五套；品牌渐变卡渐变 stops 四处微差；确认卡描边 0.35 比其它卡（0.15）重一倍。
- 首页输入条内嵌在 ScrollView 里会滚走（`YuzhangApp.swift:4976`），记账是最高频动作；Ask 页却用 `safeAreaInset` 固定。
- Paywall 富文本降级为字面 `**`（`Screens.swift:2076` 三元 String 走 `StringProtocol` 初始化不解析 markdown）。
- 26 处 `.font(.system(size:))` 硬字号绕过 `YZTypography`，Dynamic Type 下失调；Ask 麦克风 34pt、"知道了"胶囊 29pt 低于 44pt 触控下限。
- 深链 `go(to:)`（`:6341`）只切 Tab 不重置 `LedgerScope`，停在"明细"时点预算通知看不到预算。
- Ask 对话不自动滚到最新、无"新对话"清除；冷启动无骨架屏；引导页无页码/返回。

目标：把**已算出的能力真正接到用户眼前**，清掉死码与规则漂移，再做一轮**设计系统封装 + 核心路径交互**美化。

## 工作单元（按序，每单元门禁绿 + commit/push）

### A1 接线：PersonalModel 11 模块上墙（最高价值）
- `YuzhangApp.swift:2257` 存下 `personalModelModules = PersonalModelModulesBuilder.build(learningInput)`（新增 `@Published`）。
- 画像页 `MeScreen.swift:854` 的 `personalModel` 区块旁，新增「行为画像」小节：消费弹性、风险姿态、财务身份、注意力偏好、储蓄行为、预测校准度（复用已算好的模块字段）；每个值带口径脚注（"近 90 天"）。数据不足的模块如实显示"积累中"，不编造（沿用模块自身 nil 语义）。

### A2 接线：`suggestionJudgement` 与管道合一（信任面）
- 管道 `:377` 的分支硬编码改为真正调用 `suggestionJudgement(proposedCategoryName:historicalCategoryName:)`：`learned` 分支产出的候选名 == 历史名 → `.historicalMatch`；内容关键词/AI 分支 → `.novel`。删掉 `origin(for:)` 这层无意义映射或让管道直接用它。
- 目标：单测测的规则 = 线上跑的规则。

### A3 接线：Episode + 优先级决策可回看（审计页）
- 新增「决策透明」页（Me 深层）：读 `fetchEpisodes` + `fetchPriorityDecisions` + `fetchInterventions`，展示控制塔"为什么选这条干预 / 为什么静默"。接通 Episode 写入（`upsertEpisode`），让已处理的干预不再重复提醒。
- 若接线成本过高，退一步：删掉 `ProactiveEngine` 旧干预引擎（`P1Engines.swift:240`，被 ControlTower 取代的死架构）与 `fetchPriorityDecisions` 的只写路径，避免维护两套"干预"概念。**倾向接线**（审计链有真实价值）。

### A4 接线：`ForecastEngine.backtest` → 校准度
- `YuzhangApp.swift:2255` 把 `forecastBacktest: nil` 改为真实调用 `ForecastEngine.backtest(...)`（参考 `ForecastReplayTests.swift:90` 的入参），让 `CalibrationStateModule` 的"已校准/未校准"活起来，随 A1 一起上墙。

### A5 接线：AnalysisSnapshot 死字段 + NotificationRoute
- `AnalysisMatrix.metrics`（`AnalysisViews.swift:32-88`）渲染 `contribution`（超支归因下钻）与 `savingsObservedDays`/`forecastDays`（诚实口径脚注）；或从快照删掉无消费者的字段。
- `NotificationRoute.swift:35` 补 `"reimbursement"` 前缀映射到正确目的地。

### A6 清死码
- 删 `GoalStatus`、`MemorySource`、`YZBarControl`（全仓零引用）；`WipeReport` 接入清空确认文案（对齐 `RestoreReport` 的处理 `YuzhangApp.swift:3183-3199`）。

### U1 设计系统封装（视觉一致性最大杠杆）
- 新建 `YZCard(radius:stroke:)`、`YZIconTile(size:)`、`YZBadge` 三个 ViewModifier，收敛：17 处手抄卡片容器、五套圆角（统一 continuous）、图标 tile 尺寸（26/34 两档）、胶囊 padding（8×3）。
- 品牌渐变卡统一为 `YZBrandCardBackground(level:)`：SafeToSpendCard / ReleaseHighlightsCard / AnalysisOverviewCard / QuickConfirmCard 四处渐变 stops + 描边统一为两档（0.15 / 0.22），确认卡 0.35 降到 0.22。
- 语义色收敛：图表青统一 `Color.accentColor`，消掉 `.teal` 与品牌青并排"脏"的问题。
- 修 Paywall 字面 `**`（`Screens.swift:2076`）：改 `Text(LocalizedStringKey)` 分支。

### U2 核心路径交互
- 首页输入条改 `safeAreaInset(edge: .bottom)` 固定（复用 Ask 页模式），内容区补 bottom padding。
- 深链 `go(to:)` 带 `LedgerScope`：`.budget/.ledger` → 重置账本页为 `.overview` 并滚动到对应 Section。
- Ask 对话加 `ScrollViewReader` 自动滚到最新 + 导航栏"新对话"清除按钮。
- 冷启动为 `SafeToSpendCard` 加骨架占位（灰卡 shimmer 或静态占位高度），消除首帧跳动。
- Tab 徽标：待确认草稿 + 干预队列数量 → `.badge(...)`。

### U3 可访问性与适配
- 26 处 `.font(.system(size:))` 改 `YZTypography` 语义字号或 `@ScaledMetric`。
- 44pt 触控下限收敛为 `YZSpacing.tapMin`，补齐 Ask 麦克风、"知道了"胶囊、确认卡"采纳"按钮。
- 补 Reduce Motion 适配：`ReleaseHighlightsCard` 位移动画、`YZPressable` 缩放包 `accessibilityReduceMotion` 判断。
- 图表高度与轴标签随 Dynamic Type（`@ScaledMetric` + YZTypography.micro）。
- `SafeToSpendCard` 主数值合成一句 VoiceOver `accessibilityElement`。
- 11pt micro 指引文案（"点任意一笔可改金额…"）升 meta+secondary。

## 验证
- 每单元 `swift test` 全量绿（现 1827 为基数）+ `scripts/gate.sh` 产物断言过。
- A1/A4 后：模拟器截图画像页「行为画像」小节（含校准度），确认数据真实来自模块而非编造。
- A2 后：`AutonomyGateTests` + `RecordPipelineTests` 全绿，且 `suggestionJudgement` 在生产路径有真实调用（grep 验证）。
- U1 后：模拟器截图四个品牌卡（首页主卡、上新卡、分析概览卡、确认卡）确认渐变/圆角/描边一致。
- U2 后：模拟器验收首页输入条固定不滚走、深链落点正确、Ask 自动滚动。
- 铁律自检：AI 只做措辞不碰数字（INV-02）；无 Key 用户获得完整确定性体验（INV-18）；冷启动样本不足如实显示"积累中"；删死码不影响任何现有测试。
- 真机安装走 `YZ_SKIP_WIDGET=1 ./scripts/run-device.sh`（装后还原 `project.yml` 并 `xcodegen generate`）。
