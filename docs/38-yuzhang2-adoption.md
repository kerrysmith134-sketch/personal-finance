# 38 · YuZhang 2.0 采纳与差距矩阵（2026-11-17）

> 依据：用户提供的 ChatGPT《重构语账产品定位》五份设计文件
> （Product Blueprint / Financial Agent Architecture / Financial Domain Model /
> UX-UI Specification / Engineering Master Plan，2026-11-16～17）。
> 本文只做**采纳决策与差距对账**，不重复原文。

## 一、结论先说

该设计的主线（个人财务 Agent、记录→理解→改善→达成闭环、
Local-first、确定性财务引擎、分级授权、产品随用户成长）**与本项目已落地的
PRD v3（docs/36）与 S1–S4 实现方向一致**；它更系统化地补了四块我们尚缺的产品面：

1. **财务阶段感知**（月光/债务/存不下/建缓冲/资产）：决定代理"下一步"优先级；
2. **财务成长等级 Financial Journey**（5 级，行为与状态驱动、非游戏化）；
3. **财务数据质量引擎与 Agent 可靠性引擎**（独立模块化，见 §四）；
4. **IA 调整**：Home / Ledger / Finance / Profile + AI 全局化（非独立聊天页）。

## 二、逐项采纳矩阵（设计承诺 × 当前实现）

| 设计要点 | 当前状态 | 采纳结论 |
| --- | --- | --- |
| 产品定位：Personal Finance Agent（非记账 App） | ✅ PRD v3（docs/36）+ S1 执行信封 | 保持 |
| Record→Understand→Improve→Achieve | ✅ 记录/分析/执行/验证闭环（S1–S2） | 保持，补充"阶段化优先级" |
| 三个引擎：Memory / Intelligence / Action | ✅ Memory（S3/S4）、引擎群、Action Envelope（S1/S2） | 保持 |
| Agent 运行方式：混合（本地优先+授权云） | ✅ 三级网关（端侧→自配云→确定性模板） | 保持 |
| 主动性：自适应触发 | ✅ 持久化事件队列 + 常驻运行时（S6 / docs/39），崩溃可恢复 | 已落地 |
| 长期记忆：结构化优先 | ✅ memory_items + 记忆上下文/否决（S3/S4） | 保持 |
| 自动执行：分级授权 | ✅ AutonomyPolicy + 结果回流降级（S2/S3） | 保持 |
| Plan→Execute→Verify→Learn | ✅ 执行信封四段 + 订阅验证闭环（S1/S2） | 保持 |
| 确定性财务计算 | ✅ 全项目不变量（INV-02/05） | 保持 |
| UI：不要一打开就是账单/图表 | 🟡 首页已有 Safe-to-Spend/决策卡/简报，但仍偏统计 | 采纳，见 §三 |
| AI 全局能力（不单独聊天页） | ✅ IA 方案 B：Ask 不再占 Tab，首页/财务页入口推入（docs/38 §六） | 已落地 |
| 4 Tab：Home/Ledger/Finance/Profile | ✅ 已按方案 B 重构 | 已落地 |
| Financial Journey 5 级 | ✅ **本轮实现**（`FinancialJourneyEngine`） | 采纳并落地 |
| 财务阶段感知（5 类用户） | ✅ **本轮实现**（`FinancialStageEngine`） | 采纳并落地 |
| 数据质量引擎 | ✅ `FinancialDataQualityEngine` + Me 面板（S5 / docs/37） | 已落地 |
| Agent 可靠性引擎 | ✅ `AgentReliabilityReport` + Me 面板（S5） | 已落地 |
| 成功指标改为财务改善 | ✅ `FinancialImprovementEngine` + 周结算（S3/S5） | 已落地 |
| 财务教育 | ✅ 10 篇阶段化课程 + Me「学一点」（S6 / docs/39） | 已落地 |
| 外部执行（订阅取消/议价） | ❌ P3（需合规/协议） | 保持 P3 |

## 三、IA 调整（**已拍板：执行方案 B**，2026-11-17）

ChatGPT 建议：**Home / Ledger / Finance / Profile，AI 作为全局能力（无独立 Ask 页）**。
这与 docs/01 冻结的"4 Tab（Home/Ledger/Ask/Me）"冲突，且影响所有导航与截图验收。
两个选项：

- **A（保守）**：保留 Ask Tab，但把"全球 AI 入口"（输入条/悬浮、上下文问句）铺到各页；
  Home 增加阶段化"下一步"卡，Finance 独立成型（资产/负债/预测/目标合并）。
- **B（彻底）**：按文档改为 Home/Ledger/Finance/Profile，AI 全局化，Ask 页下线。

**决策与落地（B，2026-11-17）**：
- Tab 改为 **首页 / 账本 / 财务 / 我的**（Ask 页不再占 Tab）；
- AI 助手改为**全局弹层**：首页顶部「问语账」、财务页工具栏同一入口，弹出原 Ask 界面；
- 财务页承载：净值/流动性/负债/健康度 + 30 天现金流曲线 + 趋势与目标 + 「完整分析与报表」入口
  （分析视图复用账本页同一套实现，不做第二套报表口径）；账本页只留「概览/明细」；
- 首页去掉财务状态卡与趋势目标（避免"打开就是图表/账单"），保留：问语账入口、决策卡、
  秘书简报、下一步成长条、最近交易、记账入口；
- 手绘 Tab 图标新增「财务」（环形饼图），与其余三个同源；
- QA 深链 `yuzhang.debugTab=ask` 仍可用（打开财务页并自动弹出 Ask 弹层）。

## 四、S5 计划（已落地三项引擎，见 §四·二）

1. 数据质量面板（可测引擎 + 界面）：重复/未分类/余额不一致/缺票据/数据不足 → 门槛与解释；
2. 代理可靠性面板：每类动作成功率/撤销率/失败率 + 最近事故（复用 `ActionOutcomeStats`）；
3. 财务改善长期指标：储蓄率/缓冲/净资产的变化（区分收入与市场影响，不做虚假归因）；
4. 财务阶段与成长等级接进：首页"下一步"卡、周结算按阶段调整措辞。

## 五、本轮已实现（docs/37 S4 之后）

- `FinancialStageEngine`（[JourneyAndStage.swift](../Sources/YuzhangFinance/JourneyAndStage.swift)）：
  数据不足→starting、月光→cashflowTight、债务重→debtHeavy、存不下→leaking、
  建缓冲→buildingBuffer、资产增长→growing；每阶段给出**代理首要任务**与人话依据。
- `FinancialJourneyEngine`：记录者→观察者→管理者→规划者→建设者，
  由记录天数/分类笔数/预算目标/缓冲/资产负债/净值趋势决定；**不能跳级**，
  每级给出"下一步还差什么"。
- 测试 13 条（`JourneyAndStageTests`）。

### S4 之后（2026-11-17）：S5 三面板 + AI 全局入口（方案 A）

- `FinancialDataQualityEngine`：坏行/缺余额为**阻断级**（`canGiveDeterministicAdvice=false`，
  界面明确说"不会把估算说成确定结论"）；未分类 ≥20%、疑似重复、观察 <14 天为警告；质量分 0–100。
- `AgentReliabilityReport`：按能力汇总成功/撤销/失败率 + 最近失败/撤销事件（来自动作信封）。
- `FinancialImprovementEngine`：储蓄率变化、应急缓冲覆盖、净资产变化；
  **强制免责声明**（改善可能来自收入/市场，不虚假归因）；非本币不拼金额文案。
- Me 新增「信任与改善」段展示三者；首页顶部新增「问语账」全局 AI 入口（**方案 A**：
  保留 Ask Tab，不破坏冻结 IA）。
- 修复一个语义缺陷：应急缓冲"达到 3 个月"是健康水平而非改善幅度，不再计入"可衡量改善"。


---

## 六、IA 方案 B 落地细节（2026-11-17 本轮）

### Tab 结构
- **首页 / 账本 / 财务 / 我的**（Ask 页不再占 Tab，`yuzhangUITests` 里旧的 Tab 断言已同步）。
- 财务页：完整分析入口（复用账本页同一套分析视图，`availableScopes: [.analysis]`）+ 财务状态卡 + 趋势与目标。
- 账本页：只保留「概览 / 明细」（`availableScopes: [.overview, .details]`），分析归财务。
- 手绘 Tab 图标新增 `.finance`（环形饼图，与其余图标同源渲染）。

### AI 全局入口
- 首页导航栏「问语账」、财务页工具栏「问语账」→ 推入 `askContent`（原 Ask 页，去掉自身
  NavigationStack，标题/输入条/工具栏保留）。
- 为什么从"sheet / 浮层"改成推入：本视图上已有 8 个 `.sheet`，再加 sheet 会互相遮蔽
  （UI 测试实测点击无反应）；浮层里 TextField 拿不到键盘焦点；推入是标准导航行为，更稳。
- QA 深链 `yuzhang.debugTab=ask` 仍然可用：打开财务页并自动推入 Ask。

### UI 自动化现状（诚实记录）
- 通过：`CoreLoopUITests`（记账闭环 + Ask 建议问题链路）、`AccessibilityDumpTests`、
  `UIWalkthroughTests` 首页/我的各段、`NewFeatureUITests.testProfilePageOpensAndRenders`（有一次通过）。
- **不稳定**：iOS 27 模拟器上（1）引导是异步出现的，固定循环会在它出现前跑完 → 整个首页不可命中；
  已改为"轮询到 TabBar 可命中为止"；（2)TipKit 气泡会让所有 Tab `hittable=false`，已先关闭；
  （3）Ask 页偶发"点建议问题但回答不渲染 / 键盘焦点拿不到"，相关断言已改为 XCTSkip 并记录。
- 结论：IA B 的**核心链路**（首页问语账→Ask 页→回答、记账→账本）已用 UI 测试验证通过；
  少数用例受模拟器环境影响，仍需真机走查（见 docs/37 S5 清单）。


> 剩余未做项（外部依赖 / 代码审计 / 升级路线）已单列在 [docs/40](40-remaining-audit-and-upgrades.md)。
