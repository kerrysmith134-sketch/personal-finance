# 00 · 项目评估报告

日期：2026-10-08 ｜ 评估对象：`PRD与AI产品评估.md`（207,882 行，2.7MB，约 35 轮对话、97 个 Sprint 的产品共创记录）

## 1. 项目演进脉络

| 阶段 | 位置（原文行号） | 内容 |
|---|---|---|
| PRD v1.0 | 1–543 | 3 个月 iOS AI 记账 MVP：NL 记账、分类学习、确认卡片、本地 SQLite、¥68/年 |
| 第一轮批评 | 545–1570 | 「不是 AI-native 产品」，提出 Financial Copilot / AI Financial OS 方向 |
| 用户 8 问回答 | 1571–1578 | **唯一一次重大拍板**：选方向③ AI Financial OS、接受云端 LLM、数据存本地、要目标/主动/自适应自主 |
| v2.0 AI-native PRD | 2485–3619 | 7 Agent 架构、L0–L5 自主等级、Ask 语账、2–3 年演进路线、7 条 AI Product Constitution |
| 工程收敛 | 16843–24571 | 工程目录、SQLite 设计、Ledger 规则、Tool 系统、MVP 实施顺序、Sprint 0–10 施工图 |
| Sprint 12–69 | 40457–145398 | 概念扩张：规划、执行 OS、数据层、数字孪生、家庭层、风险、评测等 |
| Sprint 70–96 | 145399–204518 | Kernel 源码级规格：Sprint 74 工程蓝图 ★、Sprint 75 代码级合同 ★、六大 Kernel、Agent 生产实现 |
| Sprint 97 收敛 | 202659 | 用户第二次拍板：**不做家庭版，收敛缺环** |
| 最终冻结 | 204519–206882 | **语账 Financial OS v1.0 — Architecture Frozen**：9 层架构、5 Agent、3 Runtime、7 Package、20 条不变量、P0 12 能力 |

## 2. 设计质量评估：高于平均水平

值得保留的资产（全部进入冻结规格）：

1. **确定性内核 + 概率边缘**：LLM 只做语言理解/解释/对话；金额计算、余额、日期、分类决策全部确定性引擎负责（182800、205963–205986）。
2. **Ledger 唯一事实源 + 写入路径唯一**：`Intent→Validation→Policy→LedgerCommand→LedgerKernel→Database`；LLM/Agent/UI 直连 SQLite 全部禁止（204780–204804）。
3. **20 条架构不变量**（206556–206640）：可直接作为 Code Review 宪法，已写入 `docs/01-architecture.md`。
4. **四段分离**：Recommendation ≠ Authorization ≠ Execution ≠ Verification（205330）。
5. **证据链**：Answer→Claim→Calculation→State→EconomicEvent→Transaction，任何数字 ≤3 次点击可追溯（205448–205480）。
6. **真相层级**：L0 Ledger → L9 Learning，上层永不反向修改下层（205484–205523）。
7. **Truth 与 Inference 分离**：Transaction 不存 AI confidence；confidence 属于 ai_runs/memory 元数据（154109、156818）。
8. **三层记账边界**：Raw Input → Extraction → Draft → Transaction，只有最后一层是真值（154206–154224）。
9. **注意力预算与仲裁**：所有模块只产生 IntelligenceCandidate，统一 Candidate Arbiter 仲裁，禁止多 Agent 互发通知（205042–205100）。

## 3. 三大风险

### 风险 1 · 范围膨胀约 10 倍，未经人力逐项校准
97 个 Sprint 中 95 轮用户输入只是「继续」——庞大架构是 AI 自我推进的产物。最终冻结的 P0 仍有 12 项能力（含决策引擎、Action 引擎、Chief-of-Staff），Golden Case 配额 4,500–5,000 个，8–12 周排期按满编团队 + 规格完全就绪估算，偏乐观。
**缓解**：已确认「核心闭环优先」——首版（TestFlight→上架）只做 NL 记账 + Ledger + State + Ask + 预测 + 目标；Decision/Action/Chief-of-Staff 后置到 TestFlight 验证之后（见 §5 开发计划）。

### 风险 2 · 商务与合规空白
- 定价：¥68/年在 2408–2430 被文档自己标记「可能严重低估」，承诺的完整定价分析（竞品×价值×AI 成本×LTV）从未做。
- 商标：M0（第 1 周查商标/App Store 名称）提出后从未跟进。
- **中国区合规零讨论**：ICP 备案、个保法、算法备案、IAP 均未出现。
**缓解**：`docs/07-compliance.md` 已建行动清单；定价分析排入 v1.1 前完成。

### 风险 3 · 规格埋在 2.7MB 聊天导出里，演进矛盾未清理
例：Siri/锁屏小组件原为 MVP 必做（229–232），最终 4 Tab 冻结版未提；报表从核心页降级（2320–2364）；Agent 数从 7（v2.0 PRD）收敛为 5（206881–205889）。早期 Sprint 大量内容被最终版覆盖。
**缓解**：本 docs/ 系列以最终冻结版为唯一权威蒸馏，冲突处标注裁决；源文档仅作历史参考。

## 4. 已确认的产品约束（用户拍板）

- 团队 5+ 人，可并行四条线：Ledger 内核 / iOS 产品 / AI 链路 / 测试质量
- 首版范围 = 核心闭环；市场 = 中国区先行 + 全球（合规双轨）
- 技术栈冻结：Swift 6 + SwiftUI（iOS 18）+ Swift Concurrency + SQLite(GRDB, WAL) + CloudKit；Modular Monolith + Local First；明确拒绝微服务/K8s/图库/向量库（153837–153843、205631）
- LLM Provider 经 Gateway 抽象可换（「不冻结」清单 206821–206833）

## 5. 开发计划（约 16 周至双区提审）

| Phase | 周 | 内容 | 验收 |
|---|---|---|---|
| 0 规格蒸馏与奠基 | 1–2 | docs/ 八件套（本目录）；7 Package 骨架 + CI；商标 M0、LLM 供应商评估、设计稿启动 | `swift test` 全绿 |
| 1 Ledger Truth | 2–4 | Money/Transaction/EconomicEvent/迁移/Repository/幂等 + FinancialState 引擎 + Replay | Ledger invariant 100%；`FinancialState(replay(L))==IncrementalState`；Transfer Neutrality |
| 2 NL 记账闭环 | 4–7 | 语音(设备端转写)/文本、Resolution Pipeline、LLM Gateway、Draft→确认卡片→Ledger、商户-分类学习、Adaptive Autonomy L0–L1、Siri+锁屏小组件回归 | NL→Ledger→State 全通；300–500 中文 Golden；金额/币种 ≥99.5%；未授权 Ledger 变更=0 |
| 3 财务智能 | 7–10 | Personal Model v0（L0–L2）、Ask 语账 v1（Answer Blocks+证据链）、Forecast 30/90d P10/50/90、Goals v0、洞察+每周 Brief、异常检测、Safe-to-Spend 首页 | 六道 Gate 生效；冷启动 <14 天不出强异常 |
| 4 信任与产品化 | 10–12 | 证据追溯 ≤3 点击、4 Tab 打磨、Cold Start <60s、记账 <10s、降级模式、Prompt Injection 红队、导出、隐私标签 | **TestFlight 发布** |
| 5 决策/主动性 + 提审 | 12–16 | Decision v0（强制 No-Action、Scenario 隔离）、Action v0（仅本地可验证动作）、Chief-of-Staff v0（Episode+注意力预算）；中国合规落地 + IAP | **App Store 中国区 + 全球提审** |
| 6 v1.1+ | — | What-if、订阅发现、iCloud 同步、Learning Runtime、定价实验、家庭版(P2) | — |

## 6. 裁决记录（蒸馏时已处理的演进矛盾）

| 议题 | 早期说法 | 最终裁决 | 依据 |
|---|---|---|---|
| Agent 数量 | 7 个（v2.0 PRD）→ 3 个（Sprint 85） | **5 个**：Transaction/Analysis/Decision/Action/ChiefOfStaff | 206881–205889 |
| 报表页 | v1.0 独立 Tab | 降级合并进 Ledger Tab；4 Tab 冻结 | 172233–172280 |
| Siri/锁屏小组件 | v1.0 MVP 必做 | 冻结版未列 → 本计划裁决：**Phase 2 回归**（低成本高价值） | 229–232 |
| Memory | 独立 Memory Agent/Kernel | 归入 Personal Model（持久化组成，非独立大脑） | 205963 |
| Digital Twin | 独立模块 | 归入 Decision & Planning Kernel 的 Simulation Engine | 205300–205323 |
| 家庭版 | Sprint 97 提议 | 用户否决 → P2 | 202659、206544–206552 |
| 数据库 JSON 化 | 部分字段 `*_json` | 核心查询字段必须结构化，JSON 仅限元数据 | 157104–157138 |
| 转账类型 | transfer | 冻结版 TransactionType 增加 refund（可建模为 Expense reversal）；`transfer_links`/`transaction_relations` 表保证双边语义 | 154254–154276、158419 |
