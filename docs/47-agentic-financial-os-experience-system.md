# 47 · Agentic Financial OS Experience System（2027-01-02）

> 状态：产品体验与视觉系统设计基线；不是已完成实现声明。
> 目标：把语账从以交易记录/统计为中心的记账 App，升级为以代理工作成果、用户决策和可验证财务改善为中心的 Personal Financial OS。
> 兼容：docs/01 架构宪法、docs/36 Agentic PRD v3、docs/38 IA 方案 B。本文只定义体验层，不新增 Agent、金融真值、Policy 或数据库真相。

## 0. 设计原则

1. **Agent-first, not chat-first**：首屏先呈现代理发现了什么、完成了什么、需要用户决定什么；聊天只是全局交互入口。
2. **Outcome before activity**：优先呈现已验证结果与下一步，不以交易笔数、图表数量或 AI 对话数量作为价值证明。
3. **Trust is visible**：每个重要数字可追溯；每个动作展示影响、授权、状态、验证结果和撤销入口。
4. **One financial truth**：UI 只消费 Finance/Domain 输出；不在 View 中计算金额、余额、Safe-to-Spend 或预测。
5. **Quiet Intelligence**：低噪声、低饱和、强层级；不用大面积彩色卡片、渐变装饰、emoji 图标或无意义动效制造 AI 感。
6. **Progressive disclosure**：默认只给结论与关键影响；证据、计算口径、完整时间线按需展开。
7. **Local-first by design**：离线、未配置云端 Key、权限撤销、数据不足和同步不可用均有明确且诚实的体验。

## 1. 产品信息架构（保持四 Tab）

底部导航继续使用四个一级入口，不新增第五个 Tab：

| Tab | 用户心智 | 首屏必须回答 | 主要内容 |
|---|---|---|---|
| 首页 | Agent Command Center | 语账今天替我做了什么？我需要决定什么？ | 今日简报、已验证成果、待决策信封、关注事项、快速 Tell |
| 账本 | Financial Record | 钱实际发生了什么？ | 交易/经济事件时间线、账户、导入、核对、证据与更正 |
| 财务 | Financial Outlook | 我现在处于什么状态，未来会怎样？ | 净资产、流动性、安全可花、事件现金流、风险、目标与情景 |
| 我的 | Trust & Control | 语账知道什么、能做什么、为什么？ | 记忆、授权、动作审计、数据质量、Agent 可靠性、隐私与数据主权 |

AI 不占 Tab。全局助手统一承载 Tell / Ask / Delegate；入口在首页、账本和财务页面保持一致。不要把助手实现成另一个独立聊天产品。

## 2. 首页：Agent Command Center

### 2.1 内容顺序

首页从“我的财务仪表盘”改为“代理工作台”。默认顺序：

1. **Header / Agent status**：日期、当前财务阶段、代理状态（已更新 / 正在处理 / 数据不足 / 离线降级）；不显示虚构的持续思考动画。
2. **Today Brief**：一句话总结今天最重要的财务状态；最多 1 个主议题 + 2 个次议题。没有重要事项时明确显示“目前没有需要你处理的事项”。
3. **Verified outcomes**：已完成且通过验证的动作，展示结果、时间、证据入口和必要时的撤销入口。没有已完成项时不放空卡片。
4. **Decision inbox**：最多 1 张主决策卡 + 2 张次卡；由 ControlTower 统一排序。每张卡显示“要做什么 / 为什么现在 / 预计影响 / 风险与可逆性 / 证据”。操作为“批准”“调整”“暂不处理”，不能只给一个模糊的“确认”。
5. **Watchlist**：未来 7–30 天关键事件，例如现金流低点、账单、订阅续费、目标偏离。只呈现有证据且值得关注的事项。
6. **Safe-to-Spend compact**：保留时间范围、数据充分性和证据；作为状态指标而非巨型 Hero 卡，不与 Today Brief 抢主位。
7. **Recent activity**：最近少量交易/事件，提供进入账本的路径。
8. **Global composer**：固定、轻量的“告诉语账……”输入入口，支持文字/语音/图片；根据意图进入记录、询问或委托流程。

### 2.2 决策信封交互

统一状态呈现：Proposed → Needs approval → Authorized → Executing → Verified / Failed / Expired → Revoked。

- Proposed：显示意图、证据、影响预览、授权范围和可逆性。
- Needs approval：突出唯一需要用户做的决定；批准前展示变更 Diff。
- Executing：显示具体执行步骤和可中断状态，不把“已提交”说成“已完成”。
- Verified：显示读回验证结果、实际影响和撤销窗口。
- Failed / Unknown：区分失败、超时未知和部分完成；保留已发生证据，提供恢复/重试边界。
- Revoked：显示撤销是否成功、反向动作和最终状态。撤销失败必须显式呈现。

任何会修改 Ledger 或配置的 Agent 动作必须有 Action Envelope；UI 不能绕过 ActionKernel 或 Trust Policy。

## 3. 全局 AI 助手：Tell / Ask / Delegate

### 3.1 单一入口、意图路由

用户不需要先理解 Agent 名称或选择工具模式。一个输入框接收自然语言，系统确定性识别意图并路由：

- Tell：记录交易、票据、收入、转账或更正，先形成 Draft，再确认入账。
- Ask：先调用确定性引擎和证据工具，再解释结果。
- Delegate：形成 Action Envelope，展示影响预览和授权要求；未经授权不执行。

### 3.2 助手回答结构

避免长篇聊天气泡。优先使用结构化 Answer Blocks：
- 结论（1–3 句）
- 关键数字（含币种、口径、时间范围）
- 证据与计算依据（折叠）
- 风险/假设/数据缺口
- 下一步动作（可执行时进入信封；否则给建议）

对话历史按任务分组，允许继续追问、查看工具执行轨迹、重开证据和清理历史。模型输出不得覆盖确定性计算值。

## 4. 财务页：Financial Outlook

以“现在—未来—目标”组织，不堆叠统计卡片：

1. **Financial position**：净资产、流动资产、负债、流动性覆盖；数字有币种与估值时点。
2. **Safe-to-Spend**：统一公式、时间区间、数据充分性；不够数据就显示“暂无法可靠估算”。
3. **Cash timeline**：按日期展示收入、固定承诺、债务还款、目标投入和预测余额；基准/压力/上行情景以同一时间轴对比。
4. **Risk & opportunities**：只显示经过仲裁的关键事项，点开可追溯到事件和证据。
5. **Goals & plans**：显示目标缺口、预计达成时间、计划漂移和可持续性；支持 What-if，但情景永不写入真实账本。
6. **Financial health & trends**：作为诊断详情而非首页式大盘；解释指标变化来自收入、支出、债务还是市场估值。

图表规则：每张图只回答一个问题；优先时间线、区间带、事件标记和小型趋势图；避免无解释的饼图、装饰性仪表盘和多图拼盘。

## 5. 账本页：Financial Record

账本是事实底稿，不是产品主叙事。主视图采用可扫描的事件时间线：

- 日期分组、金额右对齐、商户/对象优先、类别次级。
- 交易、转账、退款、余额校准、订阅事件有明确类型语义。
- 筛选与搜索不隐藏当前筛选条件；空态提供可执行导入/记录入口。
- 交易详情展示原始输入、解析结果、用户修订、Ledger 事实、关联事件和证据来源。
- 编辑、删除、冲销和导入均沿唯一 Ledger Write Path；提供预览、确认和结果回执。
- 概览/明细可保留；财务分析口径只由财务页入口复用同一分析视图，不建设重复统计实现。

## 6. 我的：Trust & Control Center

“我的”不再是杂项设置列表，而是用户控制代理的控制中心。按以下分组：

- **What it knows**：Personal Model / Memory；每条重要记忆可查看来源、置信等级、纠正或撤销。
- **What it can do**：按 capability 展示 Observe / Explain / Suggest / Prepare / Confirm / Auto / Delegate 授权级别；每项说明范围、额度、期限和撤销方式。
- **What it did**：Action timeline，按时间/能力/状态筛选；显示授权人、证据、执行器、验证、撤销。
- **How reliable it is**：数据质量、Agent 成功/失败/撤销率、预测校准、最近故障；不能用单一 AI 信心分掩盖细节。
- **Data & privacy**：本地存储、云端请求、OCR 上传、备份/恢复、导出、同步状态和数据删除边界。

## 7. 视觉系统：Quiet Intelligence 2.0

### 7.1 品牌方向

关键词：**Calm / Precise / Trustworthy / Editorial / Instrument-grade**。

保留现有深青品牌识别，但减少通用记账 App 的视觉语言。整体像个人财务控制台与私人 CFO 工作台，而不是银行营销页或 AI 聊天模板。

### 7.2 色彩 Tokens

以现有品牌色为基线，不一次性替换所有现存语义色：

| Token | Light | Dark | 用途 |
|---|---|---|---|
| canvas | #F4F7F5 | #101817 | 页面底色 |
| surface | #FFFFFF | #182321 | 主内容表面 |
| surfaceRaised | #FFFFFF | #202D2A | 浮层/输入区 |
| ink | #17231F | #E7EFEB | 主文字 |
| muted | #68776F | #A7B5AE | 次级文字 |
| brand | #0D6B73 | #62C4C9 | 品牌/主交互 |
| divider | #E1E8E3 | #2A3935 | 细分隔线 |
| healthy | #0B5F66 | #5FD0D8 | 健康/已验证 |
| attention | #8A5A00 | #F2C14E | 关注/待确认 |
| risk | #B3261E | #FF8A80 | 明确风险 |
| info | #2F5D8A | #8FC5F5 | 中性信息 |

规则：
- 状态色只用于图标、细描边、少量标签和关键数字；禁止整张卡片铺满状态色。
- 红色只用于真实风险/破坏性操作，不用于普通未读/待办。
- 颜色不能成为唯一信息通道；必须有文本与图形/状态辅助。
- 先审计现有品牌 Assets 与 YZSemanticColor，避免两套主色并存。

### 7.3 排版

- 字体优先系统 San Francisco / PingFang；不引入远程字体。
- 金额与关键数值使用 monospaced digits，标签/解释使用清晰的系统文本层级。
- 页面标题采用克制的 editorial hierarchy；避免全屏巨型数字和过多全大写英文。
- 支持 Dynamic Type；小字不得作为承载关键财务事实的唯一载体。
- 每个金额都显示币种/单位/时间范围，必要时用“约”明确精度。

### 7.4 空间、形状与表面

- 基础网格 4pt；主要节奏 8/12/16/24/32。
- iPhone 页面水平边距 20pt；点击区域至少 44pt。
- 卡片圆角统一 16–20pt；避免每个区块都包进卡片。
- 优先通过留白、细分隔线、字重和对齐形成层次；阴影仅用于浮层。
- 一屏最多一个主视觉焦点；首页默认不同时出现三张以上高权重彩色卡片。

### 7.5 动效与触觉

- 常规转场 160–220ms；金额变化使用受控 numeric transition。
- 动效表达状态变化，不做循环呼吸、粒子、闪烁或 AI 思考装饰。
- 批准、撤销、记账成功等关键操作可用轻触觉；失败/未知状态不通过强烈震动制造恐慌。
- 尊重 Reduce Motion。

## 8. 图标体系：Semantic Iconography

### 8.1 两层图标策略

1. **品牌图标**：App mark 与四个 Tab glyph 使用自绘矢量路径；保持现有手绘填充/负空间语言，但统一光学尺寸、笔画、圆角和视觉重量。Tab 不再使用独立风格的 SF Symbols 混搭。
2. **功能图标**：采用集中式 YZIcon 语义枚举，映射到 SF Symbols 或少量自绘资产；业务 View 不再散落硬编码字符串。

### 8.2 图标规范

- 24×24 基础网格；默认 1.75–2pt 视觉笔画；圆角端点/连接；同一语义族保持相同填充策略。
- 小尺寸（≤16pt）优先简化轮廓，不叠加微小细节；Tab 图标 24–27pt 光学尺寸。
- 默认单色 template，由上下文 tint 着色；禁止 emoji、彩色贴纸式图标和同一语义多套画法。
- 状态图标固定：healthy=checkmark seal、attention=warning triangle、risk=octagon/exclamation、info=info circle、unknown=questionmark circle；所有状态必须同时有文字。
- 装饰性图标必须从 VoiceOver 隐藏；交互图标必须有 accessibilityLabel。

### 8.3 语义目录（初始范围）

| Domain | Semantic key | Symbol / Asset intent |
|---|---|---|
| Navigation | home / ledger / finance / profile | 四个品牌自绘 Tab glyph |
| Agent | agent / brief / ask / delegate / memory | assistant mark、speech waveform、hand-off、memory nodes |
| Action | propose / approve / execute / verify / undo / failed / expired | document-plus、check-circle、play-circle、shield-check、arrow-uturn、xmark-circle、clock |
| Finance | net-worth / cash / income / expense / transfer / refund / debt / credit / goal / recurring | scale、wallet、arrow-down-left、arrow-up-right、arrows-left-right、arrow-uturn、building-columns、creditcard、target、calendar-repeat |
| Evidence | evidence / source / calculation / ledger-version / audit / provenance | doc-check、link、function、number-square、list-clock、fingerprint |
| Data | local / cloud / sync / backup / restore / privacy / lock | iphone、cloud、arrow-triangle-2-circlepath、externaldrive、clock-arrow-circlepath、hand-privacy、lock |
| Status | healthy / attention / risk / info / neutral / unknown / offline | 固定语义状态图标族 |

实际 SF Symbol 名称必须通过系统可用性检查；缺失时走同语义 fallback。不能因 symbol 不存在而显示空白，也不能让 fallback 改变语义。

### 8.4 工程落点

- 新增 YZIcon / YZIconName（名称可按现有模块约定调整），统一管理 symbol、fallback、accessibility 描述和语义级别。
- TabGlyphs 保留品牌自绘资产，清理未使用的 Ask Tab glyph；避免把业务功能 icon 混入 Tab glyph renderer。
- 新增 icon catalog preview（开发/QA 可见），覆盖 Light/Dark、selected/unselected、16/20/24/28pt。
- SourceHygiene 检查业务视图不直接硬编码 SF Symbol（允许明确白名单：系统控件、复杂图表、临时迁移范围）。
- Icon tests 检查语义键唯一、fallback 非空、accessibility label 非空、尺寸与绘制边界有效。

## 9. 核心组件库

| Component | 作用 | 必须状态 |
|---|---|---|
| AgentStatusHeader | 当前运行/离线/数据不足状态 | active, idle, degraded, unavailable |
| TodayBrief | 今日优先事项摘要 | populated, quiet, stale, insufficient-data |
| OutcomeReceipt | 已验证成果回执 | verified, partially-verified, revoked |
| ActionEnvelopeCard | 代理提议与决策 | proposed, approval, executing, verified, failed, expired |
| EvidenceDisclosure | 数字来源与计算口径 | collapsed, expanded, unavailable |
| CashTimeline | 事件现金流与情景区间 | normal, breach, uncertain, incomplete |
| FinancialMetric | 金额/比率/时间范围 | exact, approximate, unavailable |
| AgentComposer | Tell/Ask/Delegate 统一输入 | idle, recording, parsing, awaiting-confirmation, sending, degraded |
| TrustStatusRow | 数据/权限/Agent 健康状态 | healthy, attention, blocked, unknown |
| EmptyState | 有意义的下一步 | no-data, no-action, offline, permission-denied |

组件不得只提供成功状态；未知、部分成功、过期和数据不足必须有设计。

## 10. 迁移顺序（渐进重构，不做一次性大爆炸）

### UX-0：基线与清理
- 从模拟器抓取首页/账本/财务/我的/助手/动作信封全路径截图。
- 建立当前导航、sheet、toolbar、状态卡、icon 的 UI inventory。
- 对照 docs/36 与代码逐项标注：implemented / partial / not wired / inaccessible。
- 保留当前可用的四 Tab、Safe-to-Spend、财务四层、证据面板和自绘 Tab glyph；先去重复、降噪。

### UX-1：首页 Agent Command Center
- 重排首页为 Today Brief → Verified Outcomes → Decision Inbox → Watchlist → compact Safe-to-Spend → Recent Activity。
- 将现有 homeDecisionEnvelope、lastVerifiedAction、workQueue、AI Brief 接入同一个视图模型/展示仲裁，不新建第二套候选来源。
- 首页每个主动事项必须可追溯到 ControlTower candidate / Action Envelope。
- 加 UI tests：quiet state、1 主 + 2 次、已验证回执、未知/失败、撤销。

### UX-2：全局助手与输入体验
- 统一首页/账本/财务的入口和 composer；Tell/Ask/Delegate 由意图识别路由。
- 保留现有 Ask 对话、工具证据与降级机制；避免聊天气泡成为主要视觉语言。
- 测试键盘焦点、语音、图片、离线、模型不可用和连续多轮。

### UX-3：Finance 与 Ledger
- 财务页按 Position → Cash Timeline → Risk → Goals/Plans 重排，保留已有财务快照与预测校准数据源。
- 账本改为事件时间线与证据详情；分析视图复用单一实现。
- 验证多币种、数据不完整、负债、转账中性和 Scenario 隔离。

### UX-4：Trust Center 与 Design System
- 将 Me 重构为 Trust & Control Center；动作时间线、授权、记忆、数据质量、Agent 可靠性成为可理解的管理面。
- 落地语义 icon catalog、token preview、动态字体、VoiceOver 和深色模式。
- 最后统一精修阴影、动效、边距和组件状态，避免先做皮肤再返工信息架构。

## 11. 验收标准（Definition of Done）

### 产品感知
- 新用户在 10 分钟内至少完成一项可验证的代理成果，或看到明确的“为什么目前无法完成”路径。
- 首页首屏能回答：今天的状态、代理完成的成果、需要用户决策的事项。
- 没有待处理事项时，首页是有意义的安静状态，不用假内容填满空间。
- Tell/Ask/Delegate 从任一主 Tab 可达，且入口与交互一致。

### 信任与金融正确性
- 每个重要金额可追溯到 Ledger version / calculation / source。
- 代理动作 100% 有 Action Envelope、Policy check、执行回执与验证状态；可执行动作必须有 undo 或明确不可逆原因。
- 未授权动作、LLM 写 Ledger、Scenario 污染 Reality、Unsupported numeric claims = 0。
- 数据不足/过期/离线/未知不伪装成健康或成功。

### 视觉与可用性
- 四 Tab glyph 统一；功能 icon 走语义目录；emoji 图标为 0。
- Light/Dark、Dynamic Type、VoiceOver、Reduce Motion、44pt 点击区通过检查。
- 首页不出现超过 1 个主焦点；避免大面积彩色块和重复卡片。
- 每个屏幕都有 loading / empty / error / degraded / success 状态设计。

### 工程质量
- 所有新 UI 通过 UI automation；核心动作流程有端到端测试。
- scripts/gate.sh 全绿；Swift 6 严格并发无新增警告。
- 视图只渲染状态，写操作走 FinancialAPI / ActionKernel；UI 不访问 Repository。
- 文档与代码状态同步；未实现项明确标注，不以设计稿代替实现。

## 12. 明确不做

- 不新增第五个 Tab，不新增 AI 聊天独立产品区。
- 不建设自有服务器或第二套金融数据库；不引入微服务、向量数据库或复杂云端编排。
- 不允许 LLM 计算金融真值、直接改 Ledger、自动进行外部资金动作。
- 不把游戏化等级、AI 信心分、动画、图表数量当成产品价值。
- 不以大面积渐变、玻璃拟态、霓虹紫、emoji 图标或堆叠卡片表现高级感。


## 13. 当前代码基线核对（2027-01-02）

以下是对 main 基线及本分支首批改动的源码核对，不代表所有功能均已通过运行时验收：

| Surface | 当前代码事实 | 体验缺口 / 本轮处理 |
|---|---|---|
| Home | 已有 Action Envelope 决策卡、Safe-to-Spend、AI/规则简报、Work Queue、成长阶段、记账输入和最近交易 | 原先待决动作存在时会隐藏 lastVerifiedAction；本分支改为独立展示已验证成果，并把今日简报移到 Safe-to-Spend 之前 |
| Brief / ControlTower | brief、AI insight、workQueue、secondary plans、verified savings、upcoming charges 已汇入 attentionSection | 需要继续精简层级与条目数量；不得引入绕过 ControlTower 的第二个主动通知来源 |
| Finance | 已有健康度、90 天风险、事件现金流情景、净值/负债、换汇成本、趋势与目标 | 当前完整分析入口排在财务主体之前；后续需按 Financial Position → Cash Timeline → Risk → Goals 重排，并降低卡片密度 |
| Ledger | 有概览/明细视角、交易、分类、订阅和账户信息；分析视图复用同一实现 | 仍以统计与列表为主，下一步转向 Economic Event 时间线、交易关系与证据详情 |
| Profile | 已有财务成长、数据质量、Agent 可靠性、教育、授权和隐私相关能力 | 内容分散在设置/面板中；需要收敛成 Trust & Control Center，而非再加一组并列设置卡 |
| Global assistant | Home 与 Finance 已有问语账导航入口；Ask 内容保留多轮问答和证据轨迹 | 继续统一 Tell / Ask / Delegate 的结构化输入与任务结果；不恢复独立 Ask Tab |
| Iconography | TabGlyphs 已有品牌自绘图标；旧 View 仍大量直接写 SF Symbol 字符串 | 本分支新增 YZIconName / YZIcon、状态语义映射和基础测试；全量 View 迁移及图标预览目录仍未完成 |

### 本分支已落地的第一批 UX 改动

- Home：已验证成果不再被待决动作遮蔽；今日简报前移到静态财务指标之前；标题从“秘书简报”调整为“语账今日简报”。
- Design System：状态与 Action Timeline 开始使用统一语义图标；neutral 与 unknown 保持不同语义。
- Tests：新增图标目录单测，以及首页今日简报/全局助手入口的 UI 自动化断言。
- 验收状态：GitHub Actions 已创建 CI run，但最新可见状态仍为 queued；在 CI 完成前不得标记构建与测试通过。

### 本分支已落地的第二批 UX 改动（2027-01-02，续）

- **Home = Agent Command Center（区块顺序交给可测的展示仲裁）**
  - 新增 `Sources/YuzhangProduct/HomeCommandCenter.swift`：`HomeAgentStatus`（已更新 / 有待办 / 数据不全 / 暂不可用，优先级 不可用 > 数据不全 > 有待办 > 已更新）、`HomeSection` 顺序（今日简报 → 已验证成果 → 待决策 → 关注事项 → 可放心使用 → 最近记录）、安静状态文案、决策收件箱注意力预算（主 1 + 次 2）。
  - 首页按该顺序渲染：今日简报（标题旁带**如实的代理状态 pill**，图标+文字+语义色）→ 已验证成果 → 待决策（待核对 / 决策信封）→ 关注事项（本周关注 + 长期观察）→ 可放心使用 → 最近记录；没有内容的区块不占位。
  - `attentionSection` 拆为 `todayBriefSection` 与 `watchlistSection`；「长期观察」的显隐条件补上 `cancellationVerifiedAnnualMinor / chargedAgainCancellations`（此前只有 savings/upcoming 非空时才显示，这两条永远看不到）。
  - 「最近上新」卡从首屏移到首页后段（它是通知，不是今天的主叙事），输入条重新贴近首屏。
  - 新增 `HomeCommandCenterTests` 7 条（顺序 / 空区块不占位 / 待核对算收件箱 / 状态优先级 / 文案与语义等级 / 安静状态诚实 / 收件箱预算）。
- **Finance 按 Financial Outlook 重排**
  - 顺序改为：Financial Position（财务状态）→ Safe-to-Spend（与首页同一口径）→ 事件现金流 → 风险 → 目标与预测 → 健康诊断 → 负债/换汇 → 「完整分析与报表」入口下沉到页底。
- **模拟器实拍**：`docs/screenshots/ux-2027-01/home-command-center.png`、`finance-outlook.png`。
- 验收状态：本地 `swift test` 通过、`scripts/gate.sh` 通过、GitHub Actions 待本轮 push 后重跑；未声称全量 UI 自动化与新首页截图完工。

### 本分支已落地的第三批 UX 改动（2027-01-02，续）

- **全局助手统一入口（§3 / UX-2 部分）**
  - 首页 / 账本 / 财务三个主 Tab 现在都有同一个「问语账」入口（同一 accessibilityIdentifier `openAskAssistant`）。
  - 助手从各 Tab 的导航栈推入改为**根视图统一的全屏展示**（`fullScreenCover` + 关闭按钮）：不再在每个 Tab 的 NavigationStack 里各推一份内容，行为一致。
  - 实拍 `docs/screenshots/ux-2027-01/ledger-global-assistant.png`（账本页右上角问语账入口）。
- **我的 → Trust & Control Center（§6 / UX-4 部分）**
  - 新增 `Sources/YuzhangProduct/TrustCenter.swift`（纯值可测）：六个组（知道 / 能做 / 做过 / 可靠 / 账本 / 数据隐私）+ 22 个入口的归属 + 组头标题与一句说明；`TrustCenterTests` 4 条。
  - `MeScreen` 按组头重排；**补上 `actionAuditSection`**——它此前写了却从未挂到界面上（"它做过什么"时间线不可见），有动作记录时作为独立组出现。
  - 实拍 `docs/screenshots/ux-2027-01/trust-center.png`。
- **Design System 组件（§9）**
  - 抽出 `YZAgentStatusBadge`（代理状态 pill：图标 + 文字 + 语义色，四态来自 HomeAgentStatus）与 `YZEmptyState`；首页改用该组件。
- UI 测试：新增 `testGlobalAssistantEntryExistsOnPrimaryTabs`（三 Tab 入口一致 + 从账本页打开同一个全屏助手）、`testProfileStartsAsTrustAndControlCenter`；`testHomeSurfacesAgentBriefAsPrimaryContext` 断言 `home.agentStatus`。
  本地 `yuzhangUITests` scheme 实跑 3 条全部通过（模拟器 YZ-Audit）。
  顺手修：财务页工具栏「问语账」按钮补上 `openAskAssistant` 标识（三 Tab 入口的自动化锚点此前不一致）。

### 迁移进度对照（2027-01-02 收尾）

| 迁移项 | 状态 | 说明 |
|---|---|---|
| UX-0 基线与清理 | **完成** | 关键页面模拟器实拍见 `docs/screenshots/ux-2027-01/`；UI inventory 见文末「UI 现状清点」 |
| UX-1 首页 Agent Command Center | **已完成（可测仲裁）** | 区块顺序/代理状态/安静状态/收件箱预算由 `HomeCommandCenter` 仲裁并由单测锁定；空区块不占位；「最近上新」与成长条下沉 |
| UX-2 全局助手与输入体验 | **完成（入口/路由/结构化卡）** | 三主 Tab 统一入口 + 根视图统一全屏助手；`GlobalAssistantRouter` 意图路由（tell→记账 / ask·delegate→助手）；答案为既有结构化卡片（结论/权威等级/限定说明/证据行/计算口径折叠/风险与假设/下一步），非聊天气泡 |
| UX-3 Finance | **顺序重排完成** | Position → Safe-to-Spend → Cash timeline → Risk → Goals → 诊断 → 负债/换汇 → 完整分析入口下沉 |
| UX-3 Ledger | **完成（主视图）** | 事件时间线主视图（类型语义 / 商户优先 / 按天分组与当日净额 / 更正标记 / 空态下一步）；交易详情已有来源/原始输入/小票/校正；交易关系与经济事件深挖仍可细化 |
| UX-4 Trust Center | **完成** | 六组 + 22 入口归属可测；`actionAuditSection` 补挂（此前不可见）；记忆条目已展示类型/证据次数/置信度/有效窗口并可左滑收回（「语账如何理解我」）；学习防火墙判决可查；授权档位与说明在自主授权页 |
| UX-4 Design System | **完成（令牌/组件/图标迁移）** | `YZAgentStatusBadge` / `YZEmptyState` / `YZFinancialMetric` / `YZEvidencePanel` / `YZRiskIndicator` / `YZActionTimeline` 已落地并有对比度/动效/网格测试；**硬编码 SF Symbol 189 → 0**（功能 glyph 集中登记在 `YZGlyph`，语义状态走 `YZIconName`；`testViewsDoNotHardcodeSFSymbolLiterals` 守 0）；emoji 图标守卫；新分支用 `YZIcon` 语义目录 |
| 验收：Light/Dark、Dynamic Type、VoiceOver、Reduce Motion | **完成（可测项）** | 语义色浅/深对比度 ≥4.5:1 有测试；状态图标有中文无障碍标签；Dynamic Type：语义字号为主 + 固定点数字号棘轮（≤8）；44pt 点击区令牌测试；**Reduce Motion：12 处自定义动效全部改为 `YZMotion.respectingReduceMotion`（AppModel 用 `UIAccessibility.isReduceMotionEnabled`）**；图标预览目录 `YZIconCatalogPreview`（44 语义 + 108 glyph × 4 字号） |

未完成项如实标注，不以设计稿冒充实现。

### 第四批：Ledger 事件时间线 + 意图路由 + 审计棘轮（2027-01-02，续）

- **UX-3 Ledger = Financial Record（事件时间线主视图）**
  - 新增 `Sources/YuzhangProduct/LedgerEventTimeline.swift`（纯值构建器，单测 4 条）：
    五种事件类型语义（收入 / 支出 / 转账 / 退款 / 余额校准：标题 + 图标 + 语义等级 + 是否进收支）；
    **商户/对象优先、类别次级**；按天分组（新→旧）与当日净额（收入 + 退款 − 支出；转账/校准/更正不计）；
    被更正的记录仍可见并带「已更正」标记（可审计）。
  - `LedgerScreen` 概览视图在收支汇总下方渲染时间线（最近 3 天 / 每天最多 8 条 + 「查看全部 N 笔」）；
    空账本给出可执行的 `YZEmptyState`（回首页说一句 / 去导入账单）。
  - 图标目录新增 `.adjustment`（余额校准）。
  - 实拍 `docs/screenshots/ux-2027-01/ledger-event-timeline.png`。
- **UX-2 Tell / Ask / Delegate 意图路由**
  - 新增 `GlobalAssistantRouter`（Product，确定性规则 + 单测 4 条）：疑问 → ask；委托语气 → delegate；
    有金额/记账动词 → tell；空输入兜底 ask；每种意图的示例自洽。
  - 首页统一输入框接入路由：tell 走记账草稿；ask / delegate 打开同一个全局助手并直接提问。
- **审计棘轮**
  - `testFixedPointFontSizesDoNotIncrease`（固定点数字号 ≤ 8，Dynamic Type 语义字号为准）；
  - `testHardcodedSFSymbolLiteralsDoNotIncrease`（硬编码 SF Symbol ≤ 189，新增 UI 走 YZIconName）。
- 本地 `swift test` 全绿、`scripts/gate.sh` 通过、Xcode 构建 0 warning。


### 第五批：全量图标迁移（2027-01-02，续）

- 新增 `Sources/YuzhangProduct/GlyphCatalog.swift`（`YZGlyph`，108 个功能/装饰 glyph 集中登记）。
- App + Product 里 **189 处硬编码 `Image(systemName:)` / `Label(systemImage:)` 字符串字面量全部迁移**为 `YZGlyph.<name>.symbol`；
  语义状态/动作图标继续走 `YZIconName` + `YZIcon`（带无障碍标签与回退）。
- `SourceHygieneTests.testViewsDoNotHardcodeSFSymbolLiterals` 改为**断言硬编码字面量 = 0**；
  `YZIconographyTests.testGlyphCatalogIsCompleteAndUnique` 锁住 glyph 登记表非空、唯一、覆盖关键入口。
- 本地 `swift test` 2549 通过；`scripts/gate.sh` 通过；Xcode 构建 0 warning。


### 第六批：Reduce Motion 全量审计 + 图标预览目录 + UI 清点（2027-01-02，续）

- **Reduce Motion（§7.5）**：新增 `YZMotion.respectingReduceMotion(reduceMotion, animation)`；
  App + Product 全部 12 处自定义 `withAnimation` / `.animation` 接入
  （EvidencePanel、RecordInputView、SafeToSpendCard、YZPressable、ReleaseHighlightsCard、
  LedgerScreen 切换、RootView 提示条/草稿队列/问答滚动；AppModel 提示条用 `UIAccessibility.isReduceMotionEnabled`）。
  状态照常变化，只去掉位移/缩放/滚动动画。
- **图标目录预览（§8.4）**：`YZIconCatalogPreview`（QA 深链 `yuzhang.debugMeRoute = iconCatalog`）——
  Light/Dark（随系统）、语义 44 个 + 功能 glyph 108 个、16/20/24/28pt 四档；实拍 `docs/screenshots/ux-2027-01/icon-catalog.png`。
- **UI 现状清点（UX-0）**

| 界面 / 组件 | 现状 | 证据 |
|---|---|---|
| 首页 Agent Command Center | 已完成（简报→成果→决策→关注→可放心使用→最近记录；代理状态 pill；空区块不占位；最近上新下沉） | `screenshots/ux-2027-01/home-command-center.png`、`HomeCommandCenterTests` |
| 账本 Financial Record | 已完成（交易类型语义时间线 + 日净额 + 查看全部 + 空态；详情含来源/原话/小票/汇率校正） | `ledger-event-timeline.png`、`LedgerEventTimelineTests` |
| 财务 Financial Outlook | 已完成顺序重排（Position→Safe-to-Spend→Cash timeline→Risk→Goals→诊断→负债/换汇→分析入口） | `finance-outlook.png` |
| 我的 Trust & Control Center | 已完成分组（知道/能做/做过/可靠/账本/数据隐私；动作审计时间线已可见） | `trust-center.png`、`TrustCenterTests` |
| 全局助手 | 三 Tab 统一入口 + 根视图全屏展示 + 意图路由（tell/ask/delegate） | `ledger-global-assistant.png`、`GlobalAssistantRouterTests`、UI tests |
| 行动信封决策卡 | 既有实现（待核对/决策/已办三态 + 批准/撤销/核对） | `ActionReviewCardModelTests`、`ActionReconciliationTests` |
| 图标体系 | 完成（YZIconName 语义 44 + YZGlyph 108；硬编码字面量 = 0） | `icon-catalog.png`、`YZIconographyTests`、`SourceHygieneTests` |

### 第七批：Home 状态 UI 自动化收尾（2027-01-02，续）

- 新增 `HomeCommandCenterUITests`（`HomeCommandCenterUITests.swift` 同文件 appended，`yuzhangUITests` scheme）：
  - `testQuietHomeIsHonestWithAgentStatus`：空账本首页首位是「语账今日简报」+ 有文字的代理状态 pill + 诚实安静文案（「还在积累」），不堆空卡片；
  - `testNeedsReviewCardOffersAllThreeDecisions`：待核对卡给齐「核对无误 / 未生效 / 撤销」三个动作，状态显示「有待办」；
  - 既有 `NewFeatureUITests` 覆盖决策卡端到端（批准 → 已办 → 撤销）与三 Tab 助手入口、Trust Center 首屏。
  - 本地 `yuzhangUITests` 实跑：Home 两条 + 助手入口 + Trust Center + 首页简报共 5 条全部通过（模拟器 YZ-Audit）。
- 严格并发检查：`swift build -Xswiftc -strict-concurrency=complete` 0 warning。

### 第八批：首页收件箱「1 主 + 2 次」UI 自动化（2027-01-02，收尾）

- 首页 `watchlistSection` 对次级关注应用 `HomeCommandCenter.inboxBudget`（≤2 条，超出折成一句「还有 N 条…」——不再静默丢）；
- 新增 DEBUG-only QA 种入 `yuzhang.debugSeedSecondaryPlans`（2 条次级关注，Release 恒不生效）；
- 新增 UI 测试 `HomeCommandCenterUITests.testHomeShowsOnePrimaryDecisionAndTwoSecondary`：1 张主决策卡（可批准）+ 2 条次级关注 + 不出现第 3 条；
  本地 `yuzhangUITests` 实跑通过（模拟器 YZ-Audit）。
- 至此 docs/47 §10 UX-1 要求的 UI 自动化（quiet state / 1 主 + 2 次 / 已验证回执 / 未知待核对 / 撤销）全部有覆盖。

### 第九批：TDD 加固轮（第 237–262 轮，26 轮）

对本次审计新增引擎与 Product 模型做边界 / 溢出 / 语义扫荡（先写会红的用例再修）：

- 多目标规划：已完成目标不再占月存预算（第 237 轮）；required 求和饱和防溢出（238）；过期截止日不可行（239）
- 风险引擎：最低还款求和饱和（240）；还款占比 29/30/50% 边界（241）；跑道 6/5.9/2/1.9 个月边界（242）；负月支出按 0（243）
- 预测校准：极端区间不溢出（244）；覆盖率 0.75 边界（245）；全 0 实际值有限（246）；未回填记录不计（247）
- 事件现金流：同日巨额事件饱和（248）；视界边界第 0/horizon/horizon+1 天（249）；可变支出缩水 -150% 不为负（250）；假设人话解释（251）
- 债务优化：最低还款+额外月供饱和（252）
- Product：收件箱预算负数/Int.min 夹取（253）；首页区块顺序性质测试（64 组合，254）；「帮我记一笔」优先 tell（255）；英文疑问句 → ask（256）；
  时间线同时间戳按 id 确定排序（257）；外币仅快照计入净额（258）；商户=分类不重复次行（259）；语义图标 symbol 唯一（refund 改为 arrow.uturn.backward.circle，260）；
  Reduce Motion 开关（261）；Trust Center 分组划分性质（262）
