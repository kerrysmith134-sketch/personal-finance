# 审计整改最终对账（2026-10-27）

审计来源：`ChatGPT_PRD与AI产品评估_20261027-1207.md` 的收敛方案
《语账代码级审计（阶段性收敛）：Financial OS 核心账本可靠性整改总方案》——
**107 条 P0 收敛为 6 项 P0 + 5 项 P1，分 A→D 四阶段**。

整改执行记录（含每项的契约、修了什么、测试证明）：[docs/30-ledger-reliability.md](../30-ledger-reliability.md)。
逐条核实报告：[audit-verify-a.md](audit-verify-a.md) / [audit-verify-b.md](audit-verify-b.md) /
[audit-verify-c.md](audit-verify-c.md)；本轮复核：[recheck-a.md](recheck-a.md) /
[recheck-b.md](recheck-b.md) / [recheck-c.md](recheck-c.md)。

---

## 一、审计 11 项要求的落地状态

| 项 | 要求 | 实现 | 测试 | 提交 |
| --- | --- | --- | --- | --- |
| **P0-1** | 统一账本写入契约（原子性） | `LedgerStore.recordDetailed`（校验→幂等→BEGIN IMMEDIATE→写入→**唯一版本推进**→提交前不变量→COMMIT）；`correct()` 关系链入事务；`amend()` 去事务内 await + 内容化幂等 | `LedgerAtomicityTests`（7 条，含 `RAISE(IGNORE)`/`RAISE(ABORT)` 故障注入） | `f76ee5e` |
| **P0-2** | 唯一的经济事件校验器 | `EconomicEventValidator`（写入严格拒绝 / 读取隔离并分类上报）；工厂去掉静默降级；`IntegrityReport` 分类计数 | `EconomicEventValidatorTests`（11）/ `EventIntegrityIsolationTests`（3，真注入） | `8896845` |
| **P0-3** | 账本完整性与财务快照契约 | `FinancialSnapshot`（版本绑定 + completeness + findings）+ `LedgerIntegritySummary`（Domain）+ 构建器 | `FinancialSnapshotTests`（4）/ `SafeToSpendCompletenessTests`（5） | `59fd18b` |
| **P0-4** | 统一财务结论发布门 | `FinancialConclusionGate`（verified/estimated/provisional/blocked）；Safe-to-Spend / 决策 / 情景全部走门 | `ConclusionGateTests`（8）/ `CashTimelineSnapshotTests` | `1553782`、本轮 |
| **P0-5** | 金额、币种与数值安全 | `Money` 溢出检查；快照/校准/重放/合计全部 `reportingOverflow`；缺失汇率抛错不猜；**汇率写入审计链** | `FinancialStateOverflowTests`（2）/ `LedgerReliabilityTests`（4）/ `FXSnapshotAuditTests`（3） | `e3ced7a`、`62317dd` |
| **P0-6** | 纠错/退款/冲销可追溯 | 冲销关系链事务化（P0-1）+ `RefundAllocationPolicy`（自连/币种/超额拒绝）+ 冲抵幂等与版本推进 | `RefundAllocationPolicyTests`（8）/ `ReimbursementTraceabilityTests`（4） | `f76ee5e`、`e3ced7a` |
| **P1-1** | SQLite 查询与迁移可靠性 | `step` 三路分流（DONE ≠ 错误）；迁移错误分类只认 duplicate-column；**索引对账 + schema 校验**（修出 019 丢索引的真实漂移） | `MigrationIntegrityTests`（3）/ `EventIntegrityIsolationTests` | `d2e2ba4` |
| **P1-2** | 导入批次恢复 | 逐行确定性幂等键已验证"中断后重跑收敛" | `ImportResumeTests`（2） | `a8f1261` |
| **P1-3** | AI 学习 Outbox | 迁移 020 `learning_outbox`；失败入队 + 启动 drain + attempts/last_error 留痕 | `LearningOutboxTests`（4） | `a8f1261` |
| **P1-4** | Agent Runtime 持久化 | `FileAgentCheckpointStore`（原子写/TTL/坏文件容忍）；App 落盘 + 启动清理 | `AgentCheckpointPersistenceTests`（5） | `8d4c351` |
| **P1-5** | 跨引擎一致性 | 四引擎统一消费快照（Safe-to-Spend/决策/情景/现金流轨迹）+ 防复发门禁 | `CrossEngineConsistencyTests`（5）/ `SourceHygieneTests.testDerivedEnginesConsumeFinancialSnapshot` | `8d4c351`、本轮 |

**验证**：`YZ_E2E=1 ./scripts/gate.sh` → 单测全绿 + App 宿主测试（StoreKit E2E）全绿，0 失败。

---

## 二、107 条原始 P0 的复核去向

三份核实报告（第一轮）→ 本轮复核代理按当前代码重判（基准 commit 依次为 `8d4c351`/`62317dd`/`c5ef446`）：

| 报告 | 基线"仍存在" | 复核已修 | 复核仍存在 | 本轮再修 | 现仍存在 |
| --- | --- | --- | --- | --- | --- |
| A（第 1–8 轮） | 22 | 9 | 13 | 3（A-17/A-24/A-25）+ 部分（A-12/A-22） | **10**（2 项为契约例外） |
| B（第 9–16 轮） | 36 | 4 | 32 | 4（B-11/B-12/B-13/B-19，含 2 项部分） | ~28 |
| C（第 17–28 轮） | 44 | 8 | 35（+1 误报） | 5（C-01 部分/C-08/C-15/C-17/C-42/C-47） | ~30 |

> 数字口径：以代码实际状态判定，不把"存在相关测试"当成已修。
> 原始 107 条里约 **70 条**仍可复现，但它们大多属于：
> ① 6+5 方案之外的更细碎项（审计自己也说"不要逐条修 102 条"）；
> ② 需要产品决策的语义（例如元数据是否推进版本，见下）。

### 本轮（第 9 轮）修掉的复核遗留

| 项 | 问题 | 处理 |
| --- | --- | --- |
| **C-47** | 读侧 `TransactionType(rawValue:) ?? .expense`：未知类型以"支出"身份进入所有统计与重放 | 读取隔离 + `IntegrityReport.unknownTransactionTypes` 分类上报 |
| **C-42** | 效应解析失败只跳过该行，少一边的事件仍进重放（转账会让两个账户同时错） | 部分损坏效应 → **整条事件隔离**；并补"转账必须 2 条效应"的形状不变量 |
| **A-17 / B-11/B-12** | 恢复时事件写失败仍 COMMIT；自检用入参而非库 | 无可用事件（事件+效应）的交易**回滚删除**（不留幽灵账）；自检改为查库 |
| **A-25** | 两处确认入口仍丢弃 `enrichment == .failed` | 逐笔 + 批量确认都改用 `confirmDetailed` 并提示归属未保存 |
| **B-19** | 第 4 个引擎（30 天现金流轨迹）仍用"期初+本月净流" | 接受快照现金；App 传入 |
| **A-24** | `refresh()` 分五次读、版本最后读 → "内容旧、版本新" | 新增 `readLedgerSnapshot()`（`BEGIN DEFERRED` 一致读） |
| **A-12/A-22** | 元数据写入不推进版本 | **结构/内容真变化**处（改名/默认账户/删分类）推进；**分类/备注/报销状态按既有契约不推进**（`GapCloseTests.testR14` 守卫），已在代码与测试两侧写明理由 |

---

## 三、明确的取舍（不是遗漏）

1. **元数据不推进 Ledger 版本**：既有契约是"版本只表示金融事实"，`GapCloseTests.testR14` 明确守卫。
   审计建议推进版本是为了缓存失效；这里选择**保留契约 + 要求读取时刷新元数据**，
   避免让"改一句备注"推进金融版本、污染重放签名语义。
2. **C-47 用读取隔离而不是给 `type` 加 CHECK 约束**：019 迁移正是为了去掉 CHECK（新增 `adjustment` 时不用重建表）。
   加回去会让"每加一种交易类型就要重建表"的历史重演。
3. **汇率落在审计链而非 `transactions` 列**：零 schema/备份兼容风险；
   将来做汇率回溯报表时再迁移成列（已在 docs/30 记录）。

## 四、遗留清单（下一阶段，非本目标范围）

- **C-12 / B-40 / B-43**：Ask / Agent 工具 / Widget / 主动提醒尚未携带结论门控与完整性（本轮已覆盖四个数值引擎）。
- **A-16 / B-11 残余**：`restoreBackup` 事务内仍有 `await`（`ensureBeneficiaryTag`、`restorePersonalization`）。
- **A-18**：导出 3 次仍可能撕裂，个人化数据 `try?` 另读；**A-05/A-07/A-08/A-13**：见 recheck-a 表。
- **B 线**：分段记账静默丢弃（B-01）、确认幂等仍绑"原文+120s"（B-02）等 20 余条细碎项。
- **C 线**：`wipe` 归零版本无 generation（C-05）、Ask 证据链（C-12）等。

建议下一阶段按审计的阶段 D 后半段（Agent 持久化与自主执行）+ 上述列表推进，
每条继续按"契约 → 实现 → 故障注入测试 → 门禁"的方式做。
