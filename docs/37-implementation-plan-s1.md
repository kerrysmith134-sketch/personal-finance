# 37 · 重新开发计划 S1：执行信封（Action Envelope）（2026-11-15）

> 配套 docs/36（PRD v3）。目标：让代理**第一次真正"能办事"**——
> 提议 → 授权 → 确定性执行 → 读回验证 → 一键撤销，全部可审计。
> 本阶段只做**本地可验证、不动真钱**的动作，遵守 INV-02/03/08/09/16/21/22。

## 一、范围（S1，2 周量级）

| 动作 | 能力 | 说明 |
| --- | --- | --- |
| 改分类（批量） | `categorize.batch` | 把 N 笔未分类/错分类改为目标分类（已有 AI 分类候选做证据） |
| 改预算 | `budget.adjust` | 给某分类设/改月度预算（已有 BudgetSuggestionEngine） |
| 建目标 | `goal.create` | 代理提议新目标（金额/期限来自画像与结余）；撤销 = 删除目标 |
| ~~标订阅已取消~~ | `subscription.markCancelled` | **移到 S2**：取消的"已验证"语义依赖"下个周期扣款真的消失"，需要与运营结算/Waiting 状态一起做；S1 不做半套 |
| （同批接入框架，可选）建提醒 / 建目标 / 冲销重复 / 补记漏记 | 复用现有执行器 | 只做接线，不新造业务 |

**明确不做**：转账、支付、外部订阅取消 API、自动投资/借贷（P3 或永久不做）。

## 二、数据模型（迁移 0NN）

```sql
CREATE TABLE action_envelopes (
    id TEXT PRIMARY KEY,
    capability TEXT NOT NULL,              -- ActionCapability.rawValue
    intent TEXT NOT NULL,                  -- 用户/代理的一句话（人话，可引用）
    evidence_json TEXT NOT NULL,           -- [EvidenceRef]：事实/交易/记忆/账本版本
    impact_json TEXT NOT NULL,             -- 影响预览（结构化 diff）
    preview_text TEXT NOT NULL,            -- 决策卡正文（人话，含数字来源标记）
    autonomy_level TEXT NOT NULL,          -- L0-L4 快照（授权时点的判定依据）
    state TEXT NOT NULL,                   -- proposed/authorized/executing/verified/failed/expired/revoked
    idempotency_key TEXT NOT NULL UNIQUE,
    undo_json TEXT,                        -- 反向操作所需数据（幂等撤销）
    failure_reason TEXT,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    authorized_at TEXT,
    verified_at TEXT,
    revoked_at TEXT
);
CREATE INDEX idx_envelopes_state ON action_envelopes(state, created_at);

CREATE TABLE action_audit (
    id TEXT PRIMARY KEY,
    envelope_id TEXT NOT NULL REFERENCES action_envelopes(id),
    event TEXT NOT NULL,                   -- proposed/authorized/execute_started/verified/failed/undone
    actor TEXT NOT NULL,                   -- user/agent/runtime
    detail TEXT,
    created_at TEXT NOT NULL
);
```
约束：**表数封顶**——替代现有零散动作表（如存在），不新增第二套动作真相。

## 三、Domain 类型（新文件 `Sources/YuzhangDomain/ActionEnvelope.swift`）

```swift
public enum ActionCapability: String, Codable, Sendable, CaseIterable {
    case categorizeBatch, budgetAdjust, subscriptionMarkCancelled,
         reminderCreate, goalCreate, duplicateRefund, missingBillBackfill
    /// 该能力是否"动真钱"（本阶段必须为 false → 在类型上保证）
    public var movesMoney: Bool { false }
}

public struct EvidenceRef: Hashable, Sendable, Codable {
    public enum Kind: String, Codable, Sendable { case transaction, memory, ledgerVersion, candidate, fact }
    public let kind: Kind
    public let id: String
    public let label: String        // 人话："餐饮连续 3 天超日均" 
}

public enum EnvelopeState: String, Codable, Sendable {
    case proposed, authorized, executing, verified, failed, expired, revoked
}

public struct ActionEnvelope: Hashable, Sendable, Codable { /* 字段同上表 */ }

/// 状态机：**唯一**允许的迁移（非法迁移抛错，绝不静默）
public enum ActionEnvelopeMachine {
    public static func canTransition(from: EnvelopeState, to: EnvelopeState) -> Bool
    public static func transition(_ envelope: ActionEnvelope, to: EnvelopeState, at: Date) throws -> ActionEnvelope
}
```

## 四、执行协议（新文件 `Sources/YuzhangFinance/ActionExecution.swift`）

```swift
public protocol ActionExecuting: Sendable {
    associatedtype Payload: Codable & Sendable
    var capability: ActionCapability { get }
    /// 执行（幂等）：同一 envelope 重复调用返回同一结果，不重复改账。
    func execute(_ payload: Payload, envelopeID: ActionEnvelopeID) async throws -> ActionOutcome
    /// 撤销：把"执行后"精确恢复成"执行前"；**不依赖 LLM**。
    func undo(_ payload: Payload, envelopeID: ActionEnvelopeID) async throws -> ActionOutcome
    /// 读回验证（传输/域/财务三段，复用 ActionVerification 的既有语义）
    func verify(_ payload: Payload, envelopeID: ActionEnvelopeID) async throws -> ActionVerificationResult
}

public enum ActionOutcome: Sendable, Equatable { case verified(detail: String), failed(reason: String) }
```

**INV-21 强制**：`LedgerStore`/配置写入的公共入口之外，新增 `ActionEnvelopeStore` 作为
代理动作的唯一写通道；SourceHygiene 增加检查（禁止 ActionKernel 之外直接调用执行器）。

## 五、运行时接线（`ActionKernel` 产线化）

```
候选（deterministic 或 建议引擎）
  → EnvelopeBuilder：建 envelope（proposed + 证据 + 影响预览）
  → AutonomyGate：按能力/金额/时间窗判定（L0 留档 / L1 只说 / L2 要确认 / L3 自动+事后审计）
  → 确认（Face ID / 点击）→ authorized
  → ActionExecutor（事务内）→ executing
  → verify（读回）→ verified / failed
  → 写入 audit；10 秒内提供 undo（undo → revoked，写审计）
```
失败/超时/Unknown：状态机区分 `failed` 与 `expired`（INV-10 Unknown ≠ Failed）。

## 六、UI（Home 决策卡 + Me 审计）

1. **决策卡（首页首位，1 张）**：标题=它想做什么；展开=证据链（每条可点开）+ 影响 diff
   （改哪笔/多少/哪张卡会变）；按钮：批准 / 改一下 / 不做（不做要留档理由）。
2. **执行后**：卡变"已办 ✓"摘要（含"可撤销"按钮，10s 后变为审计入口）。
3. **Me · 它做过什么**：动作时间线（含被撤销/失败/过期），可按能力筛选；
   每条形如「08:12 把 3 笔餐饮改成外卖 · 依据 3 条正确 ↑ · 未撤销」。
4. 注意力约束：首页最多 1 张决策卡 + 2 条次要提示；其余进审计（INV-23）。

## 七、测试清单（先红后绿）

1. 状态机：illegal transition 抛错；expired 不可执行；verified 只能 undo/revoked；
2. 幂等：同 envelope 执行两次只改一次账；undo 两次不重复恢复；
3. undo 精确性：执行前快照 == 撤销后状态（逐字段）；
4. verify：故意让执行失败（mock 写入跳过）→ failed 且带原因，不谎报 verified；
5. 授权：L2 未确认不可执行；授权过期不可执行；`movesMoney` 能力一律拒绝（本阶段）；
6. 审计完整性：每个状态迁移都有 audit 行；缺行即测试失败；
7. 注意力：同一天最多 1 primary（ControlTower 唯一入口）；
8. 崩溃回归：坏 JSON evidence/undo → 解不出时标 failed 而不是崩。

## 八、执行顺序（每步跑门禁）

| 步 | 内容 | 产物 |
| --- | --- | --- |
| 1 | 迁移 + Domain 类型 + 状态机 + 测试 | `ActionEnvelope.swift`、迁移、MachineTests |
| 2 | EnvelopeStore（CRUD + 状态迁移事务 + 审计行）+ 测试 | `ActionEnvelopeStore.swift` |
| 3 | 三个执行器（batch categorize / budget adjust / subscription mark）+ verify + undo + 测试 | `ActionExecutors/*.swift` |
| 4 | ActionKernel 接线 + AutonomyGate 判定 + 测试 | 产线首次真正执行 |
| 5 | Home 决策卡 UI + 执行后状态 + undo 按钮 + Me 审计列表 | 可手动验收 |
| 6 | Golden Case 走查 + `./scripts/gate.sh` + E2E（模拟器） | 记录到 docs/17 |

## 九、验收（Golden Cases）

- **G1**：用户说"餐饮预算太紧"→ 代理提议把预算从 ¥1,200 调到 ¥1,500（引用近 3 个月实际），
  批准后预算生效，10 秒内可撤销，撤销后与执行前完全一致，审计可查。
- **G2**：记 5 笔未分类支出 → 代理提议批量归为「餐饮」（每笔证据：商户/词命中），
  批准后全部落库；撤销后 5 笔回到未分类。
- **G3**：未配云端 Key、断网 → 上述动作仍可完成（INV-18/24）；
  云端不可用时决策卡"证据"仍完整。

## 十、风险与对策

| 风险 | 对策 |
| --- | --- |
| 代理动作绕过账本纪律 | INV-21 写门 + SourceHygiene 检查 + 审计完整性测试 |
| 撤销不彻底 | undo 用"执行前快照"逐字段恢复；undo 后再 verify |
| LLM 影响真值 | LLM 只产意图/措辞；payload 由确定性构建器生成；证据必须引用真实 id |
| 新增表超上限 | 复用/替换现有动作表；迁移前先盘点表数（docs/03 封顶 35–45） |
| 用户不信任自动动作 | 默认 L2（需确认）；自动仅限"低风险且可撤销"；撤销入口常驻 |


---

# S1 进度（滚动更新）

| 步 | 状态 | 证据 |
| --- | --- | --- |
| 1. Domain 信封 + 状态机 | ✅ | `ActionEnvelope.swift`；ActionEnvelopeTests 9 条（非法迁移矩阵/终态/过期/失败原因/能力闸门） |
| 2. 迁移 030 + EnvelopeStore/审计 | ✅ | `action_envelopes` + `action_audit`；ActionEnvelopeStoreTests 6 条（幂等/每步审计/非法迁移不留痕/过期清扫）；隐私 wipe 已覆盖 |
| 3. 执行器 + verify + undo | ✅ | 三个执行器（改预算 / 批量改分类 / 建目标）；ActionExecutorsTests 10 条（含"改一半回滚""部分不存在即整体失败""撤销恢复旧值/无值"） |
| 4. Runner（授权→执行→验证→撤销编排） | ✅ | `ActionEnvelopeRunner`；ActionEnvelopeRunnerTests 7 条（未授权不可执行/校验失败→failed/执行抛错→failed/撤销未确认保持 verified/缺执行器报错） |
| 5. Home 决策卡 + Me 审计 UI | ✅ | 首页决策卡（依据折叠/批准/不做）+ 已办卡（撤销）+ Me「它做过什么」审计时间线；AppModel 装配 runner/候选（预算建议源）；`ForEach` 身份与用户动作不静默返回均按纪律修 |
| 6. Golden Cases G1–G3 | ✅ 自动化 | GoldenCaseTests 5 条：G1 预算建议→批准→生效→撤销（含审计链）；G2 两笔批量改分类→撤销回未分类；G3 建目标全本地（不注入任何 AI/网络）；候选构建器噪音闸门与幂等键稳定性 |

## S1 收尾结论（2026-11-16）

- 执行信封全链路可用：**提议 → 授权 → 执行 → 读回验证 → 撤销/留档**，每步审计可查。
- 三个本地动作（改预算 / 批量改分类 / 建目标）均**不动真钱**，由 `ActionCapability.movesMoney`
  在类型层保证；G2/G3 目前经自动用例验收，UI 候选源先接预算建议（下一步接学习映射→批量分类候选）。
- 未做（明确记录）：订阅"标已取消"（依赖周期验证，S2）；外部执行（P3，需合规/协议）；
  真机 UI 走查（模拟器构建通过，交互需人工过一遍）。


---

# S2 进度（滚动更新）

| 项 | 状态 | 证据 |
| --- | --- | --- |
| 批量分类候选接入 UI（学习映射，确定性证据） | ✅ | `ActionCandidateBuilder.batchCategorizeFromLearnedMappings`；AppModel 候选优先级：预算 → 批量分类；ActionCandidateBuilderTests 覆盖单笔/未知商户/已分类/收入拒绝 |
| 语音建目标统一走执行信封（INV-21：消灭 ActionKernel 旁路） | ✅ | `goalCreateExplicit`（不要求"有结余"，幂等键按 120 秒桶）；AppModel.createGoal 改为 propose→authorize（用户指令即授权）→execute→verify；可在 Me 撤销 |
| ControlTower 唯一入口（决策卡进仲裁、消灭第二通道） | ✅ | 信封转 `IntelligenceCandidate`（`ActionAttention.swift`）；首页决策卡 = 塔选出的唯一动作候选；「本周关注」改用塔的次级计划（≤2），不再直接读 proactiveNudges；动作候选从 workQueue 剔除（同一件事只呈现一次）。CrossModuleConsistency 抓到 `action:` episodeKey 未路由 → 已补 `.home` |
| 事件驱动触发（写入即评估） | 🟡 部分 | 记账/确认后 `refresh()` 已同步触发候选评估（`pendingTowerTrigger=.transactionRecorded`）；尚未覆盖所有 LedgerCommand 路径（冲销/编辑/导入）→ 下一批补钩子 |
| 订阅"标已取消"（等待下周期扣款消失验证） | ✅ | Domain 值类型 + 引擎（awaiting/verified/chargedAgain，±25% 同额匹配、退款/收入不算续费）+ 迁移 031 表 + 执行器（execute/verify/undo）+ 候选构建器；AppModel 候选第三优先级 + 每次刷新回算状态；首页长期观察显示"已验证取消年省"与"取消后仍在扣款"告警 |

## S2 验收（2026-11-16）

自动化验收 `S2AcceptanceTests`（3 条）全部通过：
- **A1 唯一注意力入口**：动作候选与洞察同台仲裁 → 唯一主决策项 + 次级 ≤2 + 不重复呈现；
- **A2 授权分级**：策略允许时自动执行（审计 actor=`policy:auto`、可撤销）；默认策略永远要求确认；
- **A3 订阅取消验证闭环**：记录 → 账本无扣款 → verified（年化省下 30,417 分）；出现同额扣款 → chargedAgain 且不计入节省。

补充说明：事件驱动评估已在所有 Ledger 写入路径生效（记账/确认/编辑/冲销均 `await refresh()`，
刷新时把 pendingTowerTrigger 入档并重跑 ControlTower 与候选），没有新增每写一次都要跑的独立循环，
避免"同一次写入重复评估"的抖动；后续若遇到"某些写入路径没刷新"的具体问题，再补明确钩子。


---

# S3 进度（滚动更新）

| 项 | 状态 | 证据 |
| --- | --- | --- |
| ① 动作结果回流（降权/降级/暂停自动） | ✅ | `ActionOutcomeStats`（撤销/失败/"不做"率，样本 <3 不下结论）；候选按权重降 materiality、失败率 ≥50% 从 P1 降到 P2；`autoExecuteIfAllowed(stats:)` 在建议非 keep 时拒绝自动；测试 9 条 |
| ③ 本周运营结算 | ✅ 引擎 + UI | `WeeklyOpsReview.compose`：办成/失败/撤销/不做计数 + 订阅取消验证省下；headline 诚实（没办事就说没办）；Me「它做过什么」顶部展示 |
| ② Memory 作为代理一等上下文 | ✅ | `ActionMemoryContext`：只让生效记忆参与（撤销/取代/低置信/过期一律排除）；按能力确定性选证据（预算→消费模式、目标→收入规律、其余→双字片段重叠 ≥2）；用户硬偏好（`preference.action.<capability>.disabled`）可**否决**提议并给出路；Me 展示"它的说明"（收回的记忆 + 被降级能力）。`ActionCandidateMemory` 在 Product 做候选丰富/否决 |

验收口径（S3 全量完成后补充 `S3AcceptanceTests`）：结果回流改变排序/授权而不改账本（INV-15）；
周结算数字全部可复核；记忆引用可点开。


## S3 验收（2026-11-17）

`S3AcceptanceTests` 4 条全部通过：
- **A1 结果回流不碰账本**：撤销率高的能力退回确认、候选降权；账本交易（id/金额）前后完全一致（INV-15）；
- **A2 Memory 一等上下文**：记忆作为 `.memory` 证据（id = memory key 可回查）；用户硬偏好能否决并给出路；
- **A3 周结算可复核**：本周计数与引擎年化节省口径一致，上周信封不计入；
- **A4 可解释**：收回的记忆与降级能力都能给出人话解释。

补充：S3 的 Memory 目前覆盖"已存在的学习记忆/用户偏好"；**从自然语言里抽取新的用户约束**（"以后别动应急金"）需要 NLP 侧的写入路径，属下一批（S4）。


---

# S4 进度（滚动更新）

| 项 | 状态 | 证据 |
| --- | --- | --- |
| ① 自然语言硬约束捕获 | ✅ | `ActionConstraintParser`（Product，确定性）：禁止语 + 能力词 + 长期语气三重门槛；捕获为 `userStatement` 记忆（预算/分类/目标/订阅/提醒/全局/应急金）；记账入口优先路由，写入失败会说话且不当成账记 |
| ② 否决链路端到端 | ✅ | `ConstraintCaptureTests` 2 条：说话→记忆→候选被否决；收回记忆→恢复；全局约束否决所有能力；约束不误伤其它能力 |
| 防误伤 | ✅ | 负向测试：`别买奶茶 20`/`以后旅游预算 5000`/`今天午饭 35，别放辣椒`/`存 3 万旅行基金`/`订阅会员 25` 均不识别为约束 |

## S4 验收结论（2026-11-17）

- 用户说「以后别自动改我的预算」→ 记入用户声明记忆 → 该类动作候选被**否决**（并给出"还是办吧"的出路）；
- 「以后别自动动我的钱」→ 全局约束；
- 收回记忆后候选恢复（否决只依赖记忆状态，不写死在代码里）；
- 全部自动化验收（`ActionConstraintParserTests` 6 条 + `ConstraintCaptureTests` 2 条），全量 2273 用例 0 失败。

## 明确未做（S4 之后）

- 约束的**语义级**理解（"我不想在周末花钱"这类非能力型约束）需要更细的规则/模型辅助，当前只覆盖能力禁用与缓冲金保护；
- 外部执行（订阅取消 API、账单议价）仍属 P3（需合规/责任主体/协议）；
- 真机 UI 走查与崩溃日志（`yuzhang-*.ips`）仍待用户侧确认。


---

# S6（2026-11-17）：常驻事件运行时 + 财务教育

| 项 | 状态 | 证据 |
| --- | --- | --- |
| ④ 事件队列 + 常驻运行时 | ✅ | 迁移 032 `domain_events`；`DomainEventRuntime`（幂等/失败重试上限/崩溃恢复）；App 在账本版本变化入队并在 refresh 后排空；`DomainEventRuntimeTests` 5 + `DomainEventStoreTests` 5 |
| ⑤ 财务教育 | ✅ | `FinancialEducation` 10 篇阶段化课程 + 推荐引擎（阶段优先/等级门槛/已读过滤/上限/确定性）；Me「学一点」折叠卡片 + 标记已读；`FinancialEducationTests` 6 |

详见 docs/39-event-runtime-and-education.md。全量 2315 用例 0 失败，门禁通过。
