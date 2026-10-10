# 14 · 全 Phases 规划闭环（2026-10-10）

> 对照开发计划（Phase 0–6）与冻结规格（P0 十二能力）的最终兑现矩阵。
> 测试规模：395 个测试函数，全套 0 失败。所有工作已推送 gitee/main。

## 一、Phase 兑现矩阵

| Phase | 内容 | 状态 | 说明 |
|---|---|---|---|
| **0** 规格蒸馏与奠基 | docs 00–14、7 Package、工程骨架、CI 基础 | ✅ | 规格全部蒸馏为可执行规格文档 |
| **1** Ledger Truth | Money/幂等/迁移 001–009/Replay==Incremental/多币种 FX | ✅ | 不变量 100%；Transfer 中性；**更正能力已补齐**（Delete ≠ Reverse：迁移 009 的 voided 标记 + 关系链 + 审计，UI 入口与状态标注）；TransferLink 关系表已就绪（转账关联展示待做） |
| **2** NL 记账闭环 | 规则引擎/日期/金额/学习/语音/打字/三级 AI 路由/账单导入/确认卡 | ✅ | 分类口径经 55 条语料回归防线；平台商户按内容归类；收入独立口径 |
| **3** 财务智能 | 状态/预测/目标/简报/异常/画像/Ask/净值历史/订阅发现 | ✅ | **Forecast 可重放**（种子化蒙特卡洛 10,000 次 + MAE/MAPE/Bias/Coverage 回测）；净值 12 周曲线；订阅发现 |
| **4** 信任与产品化 | Trust Plane/证据链/真相分级/Claim 验证/Policy Registry/审计/CSV/JSON/隐私 | ✅ | Trust 85 行 → 完整横切面；**TestFlight 🔒**（需付费开发者账号） |
| **5** 决策/主动性 v0 | Decision O0-O9/分解置信度/控制塔/Episode/优先级仲裁/注意力预算/通知门槛 | ✅ | INV-12 显式编码；**双区提审 🔒**（外部流程） |
| **6** 上架后 | What-if/订阅发现/iCloud/Learning Runtime/定价/家庭版 | 🟡 | What-if ✅、订阅发现 ✅、Learning Runtime ✅（挖掘→防火墙→记忆）；iCloud 🔒（付费账号）；定价实验待上架后数据；家庭版 = 规格 P2 明确后置 |

## 二、P0 十二能力最终状态（对照冻结规格 §六十六）

| # | 能力 | 状态 | 本轮补齐 |
|---|---|---|---|
| 01 | Natural Language Bookkeeping | ✅ | 分类语料回归防线（55 条）；PS5 类金额缺陷修复 |
| 02 | Reliable Ledger | ✅ | — |
| 03 | Financial World & State | ✅ | 净值/流动性/负债/储蓄/健康度 + 净值历史 |
| 04 | Personal Financial Model | ✅ | 六层 + **14 模块全分解** + 记忆持久化 + Learning Firewall |
| 05 | AI Financial Analysis | ✅ | 证据链 + 真相分级 + Claim 验证 + **Agentic 编排** |
| 06 | Forecast | ✅ | **种子化蒙特卡洛 10,000 次 + 可重放 + 回测四指标** |
| 07 | Goals | ✅ | — |
| 08 | Decision & What-if | ✅ | **O0-O9 目标层级 + 分解置信度 + 恢复日** |
| 09 | Financial Planning | ✅ | **重规划 9 触发 + 失败归因 + 最小深度 L0-L5** |
| 10 | Safe Actions | ✅ | 三级验证/对账/Action 预算/prepare≠execute/**10 类全承载** |
| 11 | Trust / Evidence / Privacy | ✅ | 证据链/真相 7+7 级/防火墙/策略注册表/注入防线 |
| 12 | Proactive Chief-of-Staff | ✅ | Episode 状态机/仲裁/注意力预算/通知门槛/控制塔/**双 Runtime** |

## 三、Agentic 体系（对"AI 在哪起作用"的结构性回答）

```
用户问题 → AgentRuntime（租期/断点/重试/取消）
         → LLM 规划：从 8 个确定性工具中自选（get_cashflow / get_spending /
            get_goals / get_forecast / get_cash_timeline / get_profile /
            get_financial_state / calculate_scenario）
         → 工具执行（唯一数字来源，零副作用）
         → LLM 综合作答 → 数字防火墙（工具外数字 = 整体拒绝）
         → 答案 + 「AI 查询了 …」工具轨迹（UI 可见）+ 审计链
         ↘ 任何失败 → 确定性回答（INV-18）
```

真实模型联调（MiMo v2.5）验证：规划、按需最小化、作答质量、分→元换算、
诚实披露数据边界——全部通过；联调暴露并修复了 2 个协议问题（推理 token 预算、
json_object 需给出结构）。

## 四、明确不做 / 外部阻塞（如实列出）

| 项 | 状态 | 阻塞点 |
|---|---|---|
| TestFlight / 真机分发 | 🔒 | 付费 Apple Developer Program（本机 0 签名身份） |
| iCloud 同步 / Sign in with Apple / 微信登录 | 🔒 | 同上；过渡方案 = JSON 备份恢复（已实现） |
| 中国区合规（ICP/个保法/算法备案/IAP） | 🔒 | 外部流程（docs/07） |
| 定价实验 | ⏸ | 需上架后真实数据 |
| 家庭版 / 多人 | ❌ | 规格 P2 明确后置 |
| 自动投资/借贷/银行操作 | ❌ | 规格明确不做 |
| CloudKit 落盘断点 / WidgetKit | 🔒 | 签名；代码接口已就绪（CheckpointStore 协议） |

## 五、质量资产

- 395 个测试函数（约本轮起点 340 → 395），全套 0 失败
- Golden 语料（NL 记账）+ 分类语料（55 条）+ 不变量验收（INV-01..20）+ 性能哨兵
- docs/13 缺口矩阵（三轮闭合记录）+ 本文（全 Phases 终态）
