# 15 · 外部研究与对标（2026-10-10）

> 目标：做「断档领先」的财务 App。本文只记录**实际抓取到的外部资料**（含原文引用）与
> 由此得出的可执行动作，不编造来源。抓不到的页面（JS 渲染类）如实标注。

## 一、Apple 官方：UI 设计 Do's & Don'ts（已抓取）

来源：https://developer.apple.com/design/tips/

原文要点：
- 触控目标：「Create controls that measure at least **44 points x 44 points** so they can be
  accurately tapped with a finger.」
- 布局：「Create a layout that fits the screen of a device. Users should see primary content
  without zooming or scrolling horizontally.」
- 就近原则：「Create an easy-to-read layout that puts **controls close to the content they modify**.」
- 层级与关联：「Align text, images, and buttons to show users how information is related.」
- 字号底线：「Text should be at least **11 points** so it's legible at a typical viewing distance.」
- 对比度：「Make sure there is ample contrast between the font color and the background.」
- 禁止重叠：「Don't let text overlap. Improve legibility by increasing line height or letter spacing.」

### 对语账的差距（可验证，非主观）
| Apple 要求 | 语账现状 | 动作 |
|---|---|---|
| 触控目标 ≥44pt | 多处 `.controlSize(.mini)` 按钮（干预卡的「知道了/不用了」）、图表标注 | **改造：所有可点元素 ≥44pt 命中区**（视觉可小，命中区不可小） |
| 文字 ≥11pt | 图表标注用了 9pt（现金流曲线、净值走势、轴标签） | **全部提到 11pt** |
| 文字不重叠 | 现金流曲线底部「最低点 + 底线说明」在窄屏可能拥挤 | 改为两行布局 + lineLimit |
| 控件贴近其作用内容 | 已符合（输入条紧跟主卡） | 保持 |

## 二、渐进披露（NN/g，已抓取）

来源：https://www.nngroup.com/articles/progressive-disclosure/

原文要点：
- 定义：「defers advanced or rarely used features to a secondary screen, making applications
  easier to learn and less error-prone」
- 收益：「improves three usability components: **learnability, efficiency of use, and error rate**」
- 对新手：「helps novice users avoid mistakes」；对熟手：不必「scan past a large list of
  features they rarely use」
- **关键约束**：「Designs beyond **two disclosure levels typically have low usability**」
- 成功条件：「the right split between initial and secondary features」+ 明确的
  「**information scent**」（用户要能看出"点进去有东西"）

### 对语账的差距
| 要求 | 语账现状 | 动作 |
|---|---|---|
| 不超过两层披露 | 首页 5 层平铺（主卡/注意/状态/趋势/最近）；「我的」12 个区块平铺 | **首页保持 ≤2 层可展开**；「我的」按用途分组（账户与画像 / 信任与授权 / 数据与隐私） |
| 信息气味 | 部分入口无提示（如净值曲线不可交互） | **交互图表 + 提示（Tip）**，让"这里能看更多"显性化 |
| 新手不犯错、熟手不扫列表 | 已有：主卡→输入→注意→详情 | 保持；新功能默认隐在次级页 |

## 三、竞品功能面（YNAB 官方页面，已抓取）

来源：https://www.ynab.com/features

原文列出的能力：
- 预算方法（Category Templates）、目标跟踪与进度
- **Loan calculator**（算利息与提前还款节省）
- Spending and net worth reports（图表）
- 银行自动导入、多设备同步、**最多 6 人共享订阅**、Apple Card 导入、**移动小组件**
- **未宣传任何 AI 功能**（"AI features: None advertised"）
- 34 天免费试用（无信用卡）
- 未宣传订阅/周期扣费识别

Monarch / Copilot 的功能页为 JS 渲染，抓取失败（如实记录，不做转述）。

### 对语账的启示（差异化机会）
1. **AI 是我们的断档优势**：YNAB 完全不讲 AI；语账已有 Agentic（工具编排 + 数字防火墙 + 证据链）。
   继续把 AI 用在"减少用户操作"上，而不是堆功能。
2. YNAB 有而我们没有：**贷款/利息计算**、**分类预算模板**、**小组件**、**共享**。
   - 贷款计算：与语账"决策"引擎同源，可低成本补（债务雪球/雪崩 + 提前还款节省）。
   - 分类预算：现有 updateBudget 只有总额，可扩为分类级。
   - 小组件：需 Widget Extension（模拟器可验，真机需签名）。
   - 共享：规格 P2 明确后置，不做。
3. 我们有而 YNAB 宣传页没有的：**周期扣费/订阅识别**（已做）、**自然语言记账**、
   **证据链与真相分级**、**注意力预算**（不打扰的克制本身就是体验优势）。

## 四、Action 清单（执行状态）

| # | 动作 | 状态 |
|---|---|---|
| 1 | Apple 合规：44pt 命中区 + ≥11pt + 不重叠 | ✅ 已完成（d550d2d） |
| 2 | 渐进披露：TipKit 引导 + 页面层数收敛 | ✅ TipKit 四条 + 「我的」页五区块收进两层展开组（首屏区块 12→7） |
| 3 | TipKit 渐进引导 | ✅ 四条（语音/小票/随便问/曲线） |
| 4 | 交互与触感：图表可选中 + 数字动效 + 分级触感 | ✅ 曲线长按拖动 + 选中触感 + 成功/失败触感 |
| 5 | 票据识别记账（Vision OCR） | ✅ 完成并端到端验证（d550d2d）+ 视觉行重建修复 |
| 6 | Spotlight 索引 | ✅ 完成（54f4dcf） |
| 7 | 贷款/债务决策（对标 YNAB） | ✅ DebtEngine + 双路径接入（cbbd78e） |
| 8 | 分类预算（YNAB 核心心智） | ✅ 完成并截图验证（c514539 / 585abbd） |
| 9 | 系统级可达（Siri 问「还能花多少」） | ✅ SafeToSpendIntent（92bbb11） |
| 10 | 主屏/锁屏小组件（WidgetKit） | ⏸ 未做：效果需手动添加才能看到、真机需签名；不做不可验证的交付 |
| 11 | 共享/多人（YNAB 6 人） | ❌ 规格 P2 明确后置 |

### 新增约定（本项目长期有效）
- **Safe-to-Spend 只有一份实现**：`SafeToSpendInputBuilder`（Finance）。
  首页卡片、Siri、Agent 工具全部共用——实现过程中我在 Siri 路径复制过一份，
  已消除并加测试锁定。任何模块重造该公式都视为缺陷。

## 五、原始 Action 清单（保留备查）

1. **Apple 合规改造**：44pt 命中区 + 字号 ≥11pt + 不重叠（可截图验证）
2. **渐进披露**：「我的」分组；首页披露层数收敛；关键交互加"信息气味"
3. **TipKit 渐进引导**（"不断发现惊喜"= 功能自己浮出来，而不是培训用户）
4. **交互与触感**：图表可选中（长按看每日明细 + 触感）、关键数字动效、确认触感分级
5. **票据识别记账**（拍/选小票 → Vision OCR → 解析 → 一键确认）：
   用户一步、我们承担 OCR+解析+容错；对标 YNAB/竞品的手动录入是降维
6. **Spotlight 索引**：交易可在系统搜索里被找到（系统级"惊喜"）
7. **贷款/债务决策**（借鉴 YNAB Loan calculator，接入语账 Decision 引擎与 O0-O9 硬门）
