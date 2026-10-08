# 语帐（yu-zhang）项目评估与开发计划

## 一、项目评估结论

**项目本质**：207,882 行的 ChatGPT 共创记录（约 97 个 Sprint、35 轮对话），从《PRD v1.0》（3 个月 iOS AI 记账 MVP）出发，最终收敛为「语帐 Financial OS v1.0 — Architecture Frozen」。工作目录 `/Users/kerrychu/yu-zhang` 为空，项目尚未动工。

**设计质量：高于平均水平**。冻结架构的核心原则扎实：
- 确定性内核 + 概率边缘：LLM 只做语言理解/解释，金额计算、余额、分类决策全部由确定性引擎负责；LLM 永不直接写 Ledger、永不拥有财务真值权
- Ledger 唯一事实源 + 20 条架构不变量（如 INV-02 LLM 不产生金融 Truth、INV-08 Recommendation≠Authorization）可直接作为 Code Review 宪法
- 证据链可信体系：结论→证据→计算→建议，任何数字可追溯
- 注意力预算、Adaptive Autonomy 分级、真相层级（上层永不反向修改下层）

**三大风险**：
1. **范围膨胀约 10 倍**：97 个 Sprint 中 95 轮用户输入只是"继续"——庞大架构基本是 AI 自我推进生成，未经人力逐项校准。8-12 周排期按满编团队且规格完全就绪估算，偏乐观。
2. **商务与合规空白**：定价分析承诺过但从未做（¥68/年被文档自己标记为"可能严重低估"）；商标检查（M0）提出后未跟进；**中国区合规零讨论**（ICP 备案、个保法、算法备案、IAP）；UI 设计稿从未产出。
3. **规格埋在 2.7MB 聊天导出里**：早期 Sprint 与最终冻结版存在演进矛盾（如 Siri/锁屏小组件从 MVP 被静默挤掉、报表从核心页降级），必须以最终冻结版为唯一权威并蒸馏成可执行的规格文档。

**结论**：架构值得作为北极星，执行按"核心闭环优先"分阶段交付。

## 二、已确认的约束

- 团队 5+ 人 → 可并行四条线：Ledger 内核 / iOS 产品 / AI 链路 / 测试质量
- 首版范围 = 核心闭环（记账 + 学习 + 状态 + Ask + 预测 + 目标），Decision/Action/主动 AI 后置到 TestFlight 验证之后
- 市场 = 中国区先行 + 全球，合规双轨
- 技术栈（已冻结）：Swift 6 + SwiftUI（iOS 18）+ Swift Concurrency + SQLite(WAL) + CloudKit；Modular Monolith，7 个 Swift Package（YuzhangDomain/Finance/AI/Trust/Data/Product/Shared），依赖方向 Product→AI→Finance→Domain，Data 经 Repository Protocol 依赖倒置；LLM Provider 经 Gateway 抽象可换

## 三、开发计划（约 16 周至双区提审）

### Phase 0 — 规格蒸馏与工程奠基（第 1-2 周）
1. **蒸馏规格文档集**（从 2.7MB 原文提取，以最终冻结版为权威，冲突处以冻结版覆盖早期 Sprint）：
   - `docs/00-evaluation.md` 项目评估报告
   - `docs/01-architecture.md` 冻结架构：9 层、5 Agent、9 Kernel、3 Runtime、20 条不变量、冻结/不冻结清单
   - `docs/02-domain-ledger.md` Domain 类型规则（Money=Int64 minor units 恒正、Draft≠Transaction、Delete≠Reverse、transfer_links、BEGIN IMMEDIATE 事务 11 步）
   - `docs/03-database.md` SQLite Schema（~30 张核心表 DDL + 迁移规范 001-010）
   - `docs/04-ai-pipeline.md` LLM Gateway/Model Router/Prompt 架构/P0 13 工具清单/Context Compiler 预算
   - `docs/05-product.md` 4 Tab IA（Home/Ledger/Ask/Me）、三条 Golden Path、Safe-to-Spend 唯一公式、Cold Start <60s
   - `docs/06-testing.md` Golden Case 体系与配额、Property Tests、Release Gates（首批 ~800 条：Ledger 500 + NL 记账 300-500）
   - `docs/07-compliance.md` 中国区合规清单（ICP 备案、个保法、隐私政策、IAP）+ 全球（GDPR、Privacy Manifest、隐私标签）+ 商标 M0 行动项
2. **工程奠基**：Xcode 工程 + 7 Package 骨架 + Package.swift + Swift 6 Strict Concurrency + CI（xcodebuild test）+ SwiftLint/SwiftFormat + 首批 50 文件骨架清单（原文 155551-155658 已给出）
3. **并行商务线**：商标与 App Store 名称检查（M0，备选名准备）；LLM 供应商评估（中国可用模型 + 海外 Claude/GPT 双轨）；启动 UI 设计稿

### Phase 1 — Ledger Truth 内核（第 2-4 周）
Money/Account/Transaction/EconomicEvent/SQLite/迁移/Repository/幂等；FinancialState 引擎（Balance/Cashflow/Spending/Savings/多币种/Replay）。
**验收线①**：Ledger invariant 100%；`FinancialState(replay(Ledger)) == IncrementalState`；Transfer Neutrality；Ledger 500 Golden Cases 全绿。

### Phase 2 — 自然语言记账闭环（第 4-7 周）
语音（Speech Framework 设备端转写）+ 文本输入；Intent Router；Resolution Pipeline（LLM 只做语义解析，Date/Money/Merchant/Category Resolver 全确定性，币种优先级链、分类优先级链按冻结规则）；LLM Gateway + Provider 双轨；Structured Output + 置信度；Draft→确认卡片（右滑确认/左滑删除）→Ledger；商户-分类学习；Adaptive Autonomy L0-L1（全部需确认，高置信度自动填充）。
**补位决策**：Siri 快捷指令 + 锁屏小组件在此阶段回归（原 PRD MVP 项，冻结版 4 Tab 未明确归位）。
**验收线②**：NL→Draft→Ledger→State 全通；300-500 条中文 Golden Cases；金额/币种解析 ≥99.5%、未授权 Ledger 变更 = 0。

### Phase 3 — 财务智能（第 7-10 周）
Personal Model v0（Financial Memory：固定收支/周期/习惯/显式纠正，六层模型的 L0-L2，一次性行为不得固化为偏好）；Analysis Agent 与 Ask 语帐 v1（结构化 Answer Blocks、证据可展开、"一切正常"是合法答案）；Forecast 30/90 天 P10/P50/P90；Goals v0（自然语言建目标、进度、偏离预警）；洞察卡片 + 每周 Brief（Intelligence 六道 Gate）；异常检测（冷启动 <14 天不出强异常）；首页 Safe-to-Spend 卡（唯一公式，禁止假精确）。

### Phase 4 — 信任与产品化，TestFlight（第 10-12 周）
证据追溯（任何 AI 数字 ≤3 次点击回到原始交易）；Truth 七级标注；4 Tab UI 打磨；Cold Start <60s、记账全流程 <10s；离线降级模式（AI 不可用记账照常）；Prompt Injection 红队（外部文本一律 Data 非 Instruction）；CSV/JSON 导出；隐私标签与 Privacy Manifest。
**里程碑：TestFlight 内测发布。**

### Phase 5 — 决策/主动性 v0 + 双区提审（第 12-16 周）
Decision v0（"能不能买"类，强制 No-Action 选项，Scenario 隔离永不写 Ledger）；Action v0（仅本地可验证动作：提醒/标记/目标调整，Recommendation≠Authorization≠Execution）；Chief-of-Staff v0（Financial Episode 合并、注意力预算、每周 Review）；中国区合规落地 + IAP 订阅；**App Store 中国区 + 全球提审**。

### Phase 6 — 上架后（v1.1+）
What-if 模拟、订阅发现、iCloud 同步、Learning Runtime、定价实验（¥68 vs 更高，补做承诺过的定价分析）、家庭版（P2）。

## 四、批准后立即执行的第一步

按你选定的"先蒸馏规格再搭骨架"：
1. 逐段提取 2.7MB 原文，产出上述 8 份 `docs/` 规格文档（含评估报告全文）
2. 初始化 git 仓库，搭建 Xcode 工程 + 7 Swift Package 骨架 + CI
3. 实现 Ledger 内核第一版（Money/Transaction/迁移/Repository）+ 第一批不变量测试，进入 Phase 1