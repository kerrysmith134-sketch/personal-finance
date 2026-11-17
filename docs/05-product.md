# 05 · 产品规格（IA / 三条 Golden Path / 首页）

来源：Sprint 82–84（169789–176310）、v2.0 PRD（2485–3619）、原始 PRD 保留项。

## 1. 信息架构（**2026-11-17 已更新为 YuZhang 2.0 IA**：Home / Ledger / Finance / Profile，
> AI 为全局弹层不占 Tab，见 docs/36 §2 与 docs/38 §三。以下为历史冻结版本，保留作对照。）

```
Home   我的财务现在怎么样？（State + Safe-to-Spend + AI Brief + Goals 摘要 + 记账入口）
Ledger 我的钱到底发生了什么？（交易流水 + 报表下钻——报表从独立 Tab 降级合并于此）
Ask    我想知道/决定什么？（结构化 Answer Blocks，非 ChatGPT 式页面）
Me     语账知道什么、能做什么、为什么？（账户/分类/偏好/Memory/隐私/自主授权/数据导出）
```

Goals/Planning/Work Queue/Brief 全部是 Home/Ask 的内部能力。用户只理解三个动作：**Tell / Ask / Delegate**。

## 2. 首页（Financial Command Center，非 Dashboard）

自上而下：`Header（月份与状态）→ FinancialStatusCard → SafeToSpendCard（第一卡）→ AIBriefCard → GoalsSection → WorkQueueSection（Phase 5）→ 最近交易 → 语音记账按钮`

- Safe-to-Spend 首卡，唯一公式（docs/01 §4），带时间范围，禁止假精确
- AI Brief：只允许 1 个主要问题 + 最多 2 个次要；「一切正常」是合法且高质量的状态
- 不向用户展示「Confidence 87%」，只给 高/中/有限
- 注意力预算：每天最多 1 Primary + 2 Secondary（Critical 不限）
- Cold Start：只问主币种一个问题，一句话记账即首值，**Time to Financial Value < 60 秒**
- 记账全流程（说→解析→确认→入账）目标 **< 10 秒**；语音到确认卡片 < 1.5s；本地解析 < 500ms

## 3. 三条 Golden Path（验收即按此走通）

1. **Record**：「昨天晚上 Uber 花了 35 美元」→ 可信、可追溯、可撤销、可重放的 Ledger 交易
2. **Understand**：「我这个月为什么花这么多？」→ 先计算再解释：增量拆解 + 贡献度（外卖 +¥410，贡献 66%）+ 一次性剔除；「没有异常」是合法答案
3. **Decide**（Phase 5）：「我能不能买 ¥3,000 的电脑？」→ 余额够 ≠ 买得起；Safe-to-Spend 复用；强制 No-Action；看 Minimum Cash Path 而非月底余额；最后一步是 Wait for User Decision

## 4. 确认卡片（Phase 2 核心交互）

> **2026-10-13 更正**：本节原先描述一张独立的"确认卡片"组件（`ConfirmationCardView`）。
> 它从未被实例化，而 App 实际的确认交互是 `AppModel.pendingDrafts` 队列——
> 覆盖了这里要求的全部能力**并且更多**：逐笔卡片可点开编辑（金额/分类/账户）、
> 逐笔左滑丢弃、批量「全部确认」、保留识别原文可展开自查。
> 那张死卡片已删除，并由源码卫生检查禁止复活（`SourceHygieneTests.testConfirmationCardIsNotResurrected`）。
> **以下交互语义仍然有效，只是载体是草稿队列而不是那张卡片。**

右滑确认 / 左滑删除 / 点击展开编辑（默认聚焦金额）；多笔堆叠可批量确认；「已记住」标注命中商户映射时显示。Siri：「用语账记一笔咖啡 35」→ 直接 Draft→通知确认；锁屏小组件直达语音输入（本计划裁决：Phase 2 回归，见 docs/00 §6）。

## 5. Me 页（Trust 的用户面）

账户管理（增删改、设默认）、分类管理（扁平、删除归「其他」）、云端 AI 开关与额度、主币种与汇率源、Memory 查看（「语账如何理解我」——可解释入口）、Autonomy Center（每个能力当前授权级别可见可改）、导出 CSV/JSON、隐私说明、订阅管理。

## 6. 设计系统要点（Sprint 84）

- UI 分层：View 禁止直接接触 Finance/AI/Data 类型；Presentation Boundary（UI 只知 ViewModelState）
- AppEnvironment：`@MainActor @Observable`，不用 EnvironmentObject 注入巨容器
- 金融数字用 monospacedDigit；语义色不定义页面色；**不使用「AI 紫色」**——AI 不是装饰层
- Progressive Disclosure L0–L5，默认停在 L0–L1

## 7. 产品北极星（206409–206455）

三个核心指标：**Time to Financial Value / Financial Decision Value / Attention Efficiency**；
北极星：**Financial Life Value Delivered** = 财务结果 + 目标进度 + 风险降低 + 选择权增益 + 省时 − 注意力成本 − 摩擦 − AI 错误成本。
商业指标（原 PRD）：次留 >40%、AI 分类接受率 >85%、解析准确率 >90%、订阅转化 >5%、语音记账占比 >50%。
