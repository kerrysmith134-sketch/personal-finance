# 06 · 测试体系（Golden / Property / Release Gates）

来源：Sprint 74 §61–67（155350–155548）、最终冻结版 §62–63（206357–206405）、Sprint 75 五条验收线（157746–157899）。

## 1. 五层测试 + 发布后三层

```
L1 Unit  L2 Property  L3 Golden  L4 Integration  L5 End-to-End
发布后：Shadow → Canary → Production Monitoring
```

测试目录：DomainTests / FinanceTests / TrustTests / AITests / RuntimeTests / LearningTests / IntegrationTests / ReplayTests / PropertyTests / GoldenTests / UITests。

**LLM 一律 Mock（MockLLMGateway 固定 input→structured output）——模型随机性绝不进入测试不确定性**。

## 2. Golden Case 体系（配额冻结，206357–206381）

统一 JSON 格式 + 统一 Runner（一次可跑几千条），禁止散落成几万个 XCTest：

```json
{
  "id": "TX-001",
  "input": "昨天晚上Uber花了35美元",
  "referenceDate": "2026-10-08",
  "expected": { "type": "expense", "amount": 3500, "currency": "USD", "merchant": "Uber" }
}
```

最终总量约 **4,500–5,000**（Ledger 500+ / TransactionAgent 200+ / World-State 300+ / PersonalModel 200+ / Analysis 200+ / Decision 300+ / Planning 300+ / Simulation 300+ / Action 300+ / Chief-of-Staff 1000+ / Trust-Security 300+ / Integration-E2E 500+ / Adversarial 500+）。

**分阶段建设（本项目裁决，避免一次吃成胖子）**：
- Phase 1：Ledger 500 条 + Property Tests
- Phase 2：NL 记账 300–500 条（中文优先，覆盖原 PRD 15 条基准用例 + 国内外场景扩充到 200 条测试集）
- Phase 3+：Analysis/PersonalModel → 后续各类按 Phase 递增

## 3. 核心 Property（金融系统必备，随机生成 + 不变量验证）

| Property | 断言 |
|---|---|
| **Replay 一致性** | `FinancialState(replay(Ledger)) == IncrementalState` |
| **Transfer Neutrality** | 转账后 Income/Expense/Net Cashflow 不变 |
| **幂等** | 同一 idempotencyKey 执行两次 → 恰好一个 side effect，第二次返回第一次结果 |
| **Scenario Isolation** | 跑 Scenario 永不改变真实 Ledger |
| 金额恒正 | 任何路径不产生负 Money（方向在 Effect 层） |

## 4. 五条工程验收线（实现顺序纪律，157746–157899）

1. 先 Domain→SQLite→Repository→TransactionService→EconomicEvent→Engine→State —— **Truth 不可靠前不做 AI**
2. NL→Transaction→State 通了才做 Memory/Forecast/Goal
3. State+PersonalModel+Forecast+Goal 齐了才做 Decision
4. Decision+Action+Verification 齐了才做 Autonomy
5. Outcome+Evaluation+Learning+Rollback 齐了才做 Self-learning

**不要一开始就做自主 AI CFO。**

## 5. 本仓库已落地的测试（95 个用例全绿）

- `MoneyTests`（7）：加/减/乘、币种不匹配抛错、恒正约束、minor units、强类型 ID
- `FinancialStateEngineTests`（4）：**Replay 一致性**（随机 100 笔增量==重放）、**Transfer Neutrality**、转账校验、效应方向恒正
- `LedgerStoreTests`（10）：**幂等**（同 key 单笔）、不同 key 分笔、校验失败整体回滚、重放余额、转账端到端、迁移可重入、跨实例持久化、审计链
- `DateResolverTests`（8）：时段表、相对日、上月、显式日期、确定性
- `GoldenRunnerTests`（2）：**33 条 NL Golden Cases** + 解析确定性
- `RecordPipelineTests`（8）：端到端 账户线索/默认账户/入账重放/**幂等确认**/**学习覆盖关键词（已记住）**/多币种 FX 快照/分类自动建目/置信度门控
- `IntelligenceTests`（11）：现金流（转账中性/退款冲减）、**基线按日均折算**、贡献度份额（正贡献归一化）、**Safe-to-Spend 三档**（exact/approximate/insufficient）、预测运行率与**冷启动 nil**、目标 on/off-track、Ask 语账（归因+计算口径+相关性≠因果声明+诚实不足应答）
- `TransactionAgentTests`（6）：高置信不触发云端、**合并策略（LLM 只填空缺，本地字段不被覆盖）**、云端失败回落本地（INV-18）、nil gateway 本地_only、非法字段丢弃、OpenAI 响应解码

**测试期修复的边界 bug**：`DateInterval.contains` 为闭区间导致日槽边界交易双计（已全引擎统一半开区间）；贡献度曾被负贡献类别抵消为空（改为正贡献内归一化）。

## 6. Phase 门禁（合并到 main 的最低要求）

- 全部测试绿；新增金融写路径必须带对应 Golden/Property Case
- INV 清单抽查（docs/01 §10）：PR 描述必须声明未违反哪些不变量或如何保证
- Release Gates（docs/01 §12）作为 v1.0 DoD，逐项验收
- `DecisionEngineTests`（5）：可行/不可行路径、**强制 No-Action**（INV-13）、不可行时 No-Action 即推荐、周期义务压缩余量、What-Would-Change、缺金额澄清、路由
- `AdversarialTests`（5）：**8 类注入载荷**（指令覆盖/SYSTEM 伪装/SQL 注入/JSON 越权/工具诱导/伪标签）——解析零写入、确认后仅一笔普通交易、SQL 载荷参数化入库原样读回、恶意 LLM 输出截断且本地字段优先、Ask/Decision 只读
- `ExporterTests`（2）：CSV 转义（逗号/引号/换行）与时间序、JSON Backup 往返
- `ImporterTests`（4）：导出→导入往返幂等（重复导入零新增，`recordIfNew` 区分新建/命中）、坏行逐行报告、CSV 注入载荷转义安全、表头拒绝
- `ActionKernelTests`（5）：拒绝的 proof 零副作用（INV-08）、目标持久化+幂等重试、**unknownOutcome 绝不冒充 completed**（INV-10）、未实现动作显式声明、迁移 002 可重入
- `WeeklyReviewTests`（3）：周收支数字（转账中性）、平静周「持平」、目标行+订阅 7 天预告
- `ExplanationAgentTests`（4）：忠实重述采纳、**编造数字被防火墙拦截退回确定性文案**、网关失败回落（INV-18）、允许集提取（含千分位归一）

## 7. 14 轮 TDD 探测记录（2026-10-09）

| 轮次 | 探测区域 | 结果 |
|---|---|---|
| R1 | 金额/数值边界 | **修 2 bug**：口语「1块5」解析错；「0元」当有效候选 |
| R2 | 日期边界 | **修 2 bug**：明天/后天/去年缺失；2月30日静默滚动（Calendar 归一化） |
| R3 | 并发/幂等/溢出 | ✅（20 并发同键恰一笔；Int64 溢出抛错） |
| R4 | 重放/状态边界 | ✅（乱序重放一致；负余额合法；退款链） |
| R5 | 口语 NL | ✅（数量词/打折双数字/转账词） |
| R6 | 导入边界 | **修 1 bug**：BOM 未剥离（+发现 CRLF 真因） |
| R7 | 决策/目标边界 | **修 1 bug**：过期截止判 noDrift（应 constraintBreach） |
| R8/R9 | 模拟极端/自主阶梯/FX | ✅ |
| R10 | 种子模糊测试 | **修 2 bug（崩溃级）**：超大金额 Int64 trap（解析器+导入器）；测试基建 UInt64→Int 陷阱 |
| R11 | 解释层/导入巨额/决策确定性 | ✅（数字防火墙小数边界） |
| R12 | Brief/订阅/决策组合 | ✅（5 目标仅报 1 条；过期周期不预告） |
| R13/R14 | 全量回归 + App 构建 | ✅ 150 用例连续两轮零失败 |

**最有价值的发现**：CR+LF 在 Swift 中是单个字素簇——`case "\r"` 永远接不住 CRLF，
导致 CSV CRLF 文件整个解析失败。已加 `"\r\n"` 显式 case 并留注释。

## 8. TDD 战役二（2026-10-09，10 轮）

| 轮次 | 探测区域 | 结果 |
|---|---|---|
| R1 | Money.multiply 缺失（冻结规格 §八） | **补实现**（同币种校验+四舍五入+负系数拒绝） |
| R2 | 中文数字口语（两千/三千五/五百） | **修 3 bug**：①"两"不在数字表 ②门槛正则字符类漏"两" ③expand 丢失匹配前文本 |
| R3 | 零小数币种/混合币种 | ✅ |
| R4 | 微信退款行 | **修 1 bug**：「已全额退款」被状态过滤器整行丢弃（应入账 refund） |
| R5 | GB18030 解码 | ✅ |
| R6/R7 | 凌晨时段/大后天/零历史决策 | ✅ |
| R8/R9 | stableUUID 万级唯一性/账单+手记共存 | ✅ |
| R10 | 全量回归 | **修挂死级 bug**：expandChineseNumerals 中 Substring 索引与 input 索引混用，游标不推进 → 无限循环+内存膨胀（30 分钟挂死）。重写为 UTF-16 偏移单调推进 |

**战役二战果**：5 个真 bug（含 1 个挂死级），新增 12+9 个用例，全量 177 个测试零失败。

## 9. TDD 战役三（2026-10-09，14 轮）

| 轮次 | 探测面 | 结果 |
|---|---|---|
| R1 | Product 层 RecordSession 状态机 | ✅ |
| R2 | 卡片编辑链路（改分类/账户 → Ledger + 学习） | ✅ 编辑值完整流转 |
| R3 | ReportPeriod 周期数学（移入 Product 包可测） | ✅ |
| R4 | 旧 Mac 孤立 \r 行尾 | **修 1 bug**：\r 行尾不成行（CSV 整体解析失败） |
| R5 | FX 天价汇率 | **修 1 bug**：Decimal → Int64 溢出 trap（补上界守卫） |
| R6 | 解析边界（小额/日期数字/周几词/非数字伪金额） | ✅（周几词为已知缺口，v1.3） |
| R7 | 外键完整性（不存在商户 ID） | ✅ FK 拒绝 + 零副作用 |
| R8 | ActionKernel 幂等 + 过期截止计划 | ✅ |
| R9 | 账单遗留行（零钱通/支付宝收入/BOM 无表头） | ✅ |
| R10 | **时钟回拨（reference < createdAt）** | **修挂死级 1 bug**：`DateInterval(start:end:)` 在 end<start 直接 trap——GoalEngine 崩溃。加 max 防护 |
| R11–R12 | 全量回归 | 发现 1 处性能余量不足 → **根因优化**：`fetchEvents` N+1 查询（10 万笔= 20 万次 SQL）改为 2 条批量查询 + 内存分组 |
| R13–R14 | 全量回归 ×2 | ✅ 196 用例连续两轮零失败 |

**战役三战果**：3 个真 bug（1 挂死级时钟回拨 trap、2 边界）+ 1 处性能根因优化（批量查询），196 个测试。
**两轮战役累计**：修复 16 个真 bug，其中崩溃/挂死级 5 个。

## 10. 周几词关闭轮（v1.3 R15，2026-10-09）

TDD 战役三 R6 记录的最后一个已知解析缺口已关闭：
- 「周六/周四」= 最近一次（含今天，记账语境以已发生为主）
- 「上周六/上周日」= 上周的同名日（周四视角：上周六=10-03、上周日=9-27，区分验证）
- 「下周三」= 严格未来；「周末」= 最近一次周六；「周五晚上」= 联合时段 20:00
- 模式顺序裁定：周几词必须先于「上周/本周」裸词（否则「上周六」被截成「上周」——R15 发现的真 bug）
- 「周围」等普通词不误伤（resolveWeekday 严格词干匹配）
- 201 个测试连续两轮零失败

## 11. 模拟器验收轮（2026-10-09，DeviceHub/iPhone 18 Pro）

**验收方法**：Release 构建 → simctl 安装/启动 → 逐屏截图核验 + os.Logger 启动打点 + 主线程采样。
**结果**：4 Tab + 引导页全部渲染正确；**发现并修复 3 个真实 UI bug**：

| # | Bug | 修复 |
|---|---|---|
| 1 | 首页最近交易类型显示原始英文 `expense` 且折行 | 中文标签（支出/收入/转账/退款）+ 定宽 |
| 2 | 我的页账户余额显示**期初**（¥0.00）与账本页**当前余额**不一致 | 统一为重放派生余额（`balanceYuan`） |
| 3 | 首页输入框无初始聚焦（首笔记账要多一次点击） | `onAppear` 自动聚焦（服务冷启动 <60s） |

**启动性能观测（永久保留）**：`LaunchMetrics`（os.Logger subsystem app.yuzhang/category launch）打点
app-init → store-open → categories-seeded → pipeline-ready → refresh-done → home-first-frame。
本机模拟器（高负载）首帧 ~4.7s；两处根因优化：
- `seedDefaultCategories` 单事务批处理（原逐条提交 × fsync=FULL）
- 事件表加载移出首页关键路径（账本 Tab 需要时再拉，`loadEventsIfNeeded`）

**新增工具**：`Sources/YuzhangSeeder`（演示数据播种，走真实管线——解析→确认→Ledger→学习）、
App 调试初始 Tab（`yuzhang.debugTab`，QA 截图用）。

> 提示：模拟器数字偏高（场景搭建 + 模拟器 IO），真机 Release 需在设备上复测这一指标。

### 图标深度设计轮（同日）

`scripts/genicon.swift` 程序化渲染，经 4 版目检迭代（v2 剪贴画感 → v3 元素相撞 → v4/v4.1 定稿）：
- **概念**：小票（记账）× 声波撕边（语音）——"说一句话，账就记好了"的视觉双关
- **层级**：青色纵深渐变背景（顶光+底暗）→ 白票 → 几何粗 ¥（笔画与撕边波峰同语言）
- **三变体**：明亮 / 暗色（青光托白票）/ 着色（灰度供系统染色）
- **验证**：主屏实装截图 + 小尺寸 120px 可读性检查 + 引导页品牌图标实装
- 暗色/着色样式是主屏用户自定义项（长按主屏→自定义），需真机切换确认
