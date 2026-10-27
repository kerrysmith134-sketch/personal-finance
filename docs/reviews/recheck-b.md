# 复核报告 B：`audit-verify-b.md` 中所有“仍存在”条目

> 只读复核，未修改任何源码/测试/脚本，未运行 `swift build` / `swift test` / `xcodebuild`。
> 本文件只写结论，不改代码。

## 统计

| 分类 | 条数 |
| --- | --- |
| 已修 | **4**（B-10、B-17、B-27、B-29） |
| 仍存在 | **32** |
| 不适用/误报 | **0** |
| 合计 | **36** |

## 核查基准

- 复核起点为任务给定的 `HEAD = 8d4c351`；复核过程中仓库被并行推进到
  **`HEAD = 62317dd`（P0-5 收尾：汇率快照随账留存）**。本文结论以 **62317dd** 为准
  （复核时点 2026-10-27 13:25，Asia/Shanghai），行号均按 `git show HEAD:<file>` 校验
  （符号名同时给出，便于行号漂移后定位）。
- 复核时工作区**不干净**，其他并行整改正在改 5 个文件：
  `Sources/YuzhangFinance/Intelligence/FinancialEngines.swift`、
  `Sources/YuzhangData/LedgerStore+Ports.swift`、`App/YuzhangApp/YuzhangApp.swift`、
  `Tests/YuzhangFinanceTests/SafeToSpendCompletenessTests.swift`、
  `Tests/YuzhangProductTests/CrossEngineConsistencyTests.swift`。
  按“只相信已提交代码”的口径，这些改动**不计为已修**；B-13/B-09/B-40 的说明里单独注明。
  因此**工作区行号可能整体下移几十行**，以符号名和 `git show HEAD:` 为准。
- 与旧报告相比，`B-31～B-34` 的修复已进入 HEAD（阶段 A 的 7 条故障注入测试），但它们旧状态是
  “已修（工作区未提交）”，不在本次“仍存在”复核范围。

## 逐条复核

| 编号 | 原问题 | 当前状态 | 证据(file:line) | 说明 |
| --- | --- | --- | --- | --- |
| B-01 | 多笔记账静默丢弃无法解析的片段 | 仍存在 | `Sources/YuzhangFinance/NL/RecordPipeline.swift:186-187`、`:203`；`Sources/YuzhangProduct/FinancialAPI.swift:105-106` | 分段解析仍是 `try?` + `guard … else { continue }`，返回类型仍只有 `[TransactionDraft]`；没有“未处理片段”结果类型，UI 与调用方无从知道少记了几笔。 |
| B-02 | 确认幂等键绑定原始文本而非最终内容 | 仍存在 | `Sources/YuzhangFinance/NL/RecordPipeline.swift:396`、`:625-630`；`Sources/YuzhangDomain/EconomicEvent.swift:139-161` | `confirm()` 仍用 `idempotencyKey(rawInput:reference:)`（原文 + 120s 桶）；`TransactionDraft` 没有稳定操作 ID。确认卡改金额后仍用原话生成键：同键不同内容会冲突，隔窗重试会再记一笔。 |
| B-03 | 草稿阶段就写正式业务实体 | 仍存在 | `Sources/YuzhangFinance/NL/RecordPipeline.swift:254`、`:280`、`:323`、`:359`、`:364` | `draft(fromResolved:)` 内仍直接 `ensureAccount` / `ensureCategory` / `upsertMerchant`；`:364` 的注释还写着“确认时创建”，实际在草稿阶段执行。 |
| B-04 | 报销冲抵匹配不按币种过滤 | 仍存在（写入已缓解） | `Sources/YuzhangDomain/Ports.swift:187-217`（`:209` 只比 `minorUnits`）；`Sources/YuzhangData/LedgerStore+Ports.swift:402-421` | 写入侧已由 `RefundAllocationPolicy.validate`（`:417`）按币种拒绝，坏关系不会再落库；但 `bestMatch` 仍不收币种，可能先选中异币种候选、随后校验抛错并被 `Sources/YuzhangFinance/NL/RecordPipeline.swift:532` 的 `try?` 吞掉——合法的同币种冲抵反而被中止。 |
| B-05 | 余额校准拒绝零余额 | 仍存在 | `Sources/YuzhangFinance/NL/RecordPipeline.swift:121`；`Tests/YuzhangFinanceTests/BalanceCalibrationTests.swift:94-99` | `guard expectedMinor > 0` 原样保留，测试 `testNonPositiveExpectedBalanceIsRejected` 仍把 0 钉成非法输入。 |
| B-06 | 跨币种折算缺零金额/舍入边界 | 仍存在 | `Sources/YuzhangFinance/NL/RecordPipeline.swift:585-596`；`Sources/YuzhangDomain/EconomicEventFactory.swift:63`；`Sources/YuzhangFinance/FXService.swift:47-53` | 仍无 `rate > 0`；`converted >= 0` 放行 0，舍入后 `Money(minorUnits: 0)` 合法，最后由工厂的 `effectAmount.minorUnits > 0` 报 `invalidAmount`。零汇率/低于最小单位仍被错误分类为“金额非法”，而不是 `fxRateUnavailable`/专用错误。 |
| B-08 | 余额校准并发竞态可重复调整 | 仍存在 | `Sources/YuzhangFinance/NL/RecordPipeline.swift:122-158` | `fetchAccount → fetchAccounts/fetchEvents → replay → record` 跨多次 `await`，没有事务、没有版本校验；`LedgerRecordCommand` 也没有 `expectedLedgerVersion`。并发的两次校准仍可各自基于旧余额写出一笔 adjustment。 |
| B-09 | 坏经济事件跳过后仍用不完整账本算余额 | 仍存在（部分缓解） | `Sources/YuzhangData/LedgerStore.swift:306-370`（跳过 + `defer` 计数）；`Sources/YuzhangFinance/FinancialStateEngine.swift:96-110`（replay 不收 integrity）；`App/YuzhangApp/YuzhangApp.swift:1654`（已消费 summary）但 `:2953`、`:2798-2804` | 完整性已传播到快照并门控 Safe-to-Spend/决策（这是新增的有效缓解）；但重放入口本身仍不拒绝不完整输入，资产负债表（`balanceSheet()`）与 Widget 仍按跳过坏行后的余额发布净值/健康度。 |
| B-10 | `applyAddColumn()` 把其他迁移错误误判为已执行 | **已修** | `Sources/YuzhangData/Migrations.swift:292-313`；`:216-217` | 只有 `duplicate column name` 且登记列全存在才补版本戳（`isDuplicateColumnFailure`）；其他错误原样抛出。另每次打开都跑 `reconcileIndexes` + `verifySchema`，015 丢失的索引与“版本号对但 schema 半残”都有兜底。 |
| B-11 | 备份恢复容忍经济事件写失败后继续提交 | 仍存在 | `Sources/YuzhangData/LedgerStore+Ports.swift:1550-1567`、`:1587` | 事件插入 `catch` 后只向 `inconsistencies` 追加一条，循环继续，最后照常 `COMMIT`；没有 `recoveryMode = partial`，界面仍显示“恢复完成”。 |
| B-12 | 恢复后自检使用原始备份集合 | 仍存在 | `Sources/YuzhangData/LedgerStore+Ports.swift:1593-1603` | 自检的 `accountIDs`/`transactionIDs` 仍来自入参 `accounts`/`transactions`，事件也仍遍历入参 `events`；没有从最终 DB 回读，也未核对“同 ID 不同内容”。 |
| B-13 | Safe-to-Spend 把缺失数据当零 | 仍存在 | `Sources/YuzhangFinance/Intelligence/FinancialEngines.swift:269-293`、`:327`、`:705` | 只有余额有完整性门；收入/缓冲/风险为 `nil` 时仍按“跳过（等价 0）”计算并返回 `.approximate`，`explain` 仍是 `safe(_:) = v ?? 0`。义务缺失也仍是 `nil`（`:705`），只在“约”里体现。*复核时工作区有未提交的 C-08 草案，只给“义务未知”加了 availability，收入/缓冲/风险仍按缺省→约，因此不计为已修。* |
| B-14 | 首页/Siri/装配器时间区间口径不一致 | 仍存在 | `Sources/YuzhangFinance/Intelligence/FinancialEngines.swift:661` 对比 `:29-32` | `SafeToSpendInputBuilder` 仍用 `DateInterval(start: monthStart, duration: reference.timeIntervalSince(monthStart))`，没有统一函数的 `+1`；首页 flow 已改，但 builder 内算日常节奏用的仍是少 1 秒的区间。 |
| B-15 | 未来固定支出未排除已逾期义务 | 仍存在 | `Sources/YuzhangFinance/Intelligence/FinancialEngines.swift:682-689` | 周期义务循环仍只有 `if days <= 30`，没有 `days >= 0`；`nextExpectedAt` 已过期的未确认义务仍被并入“未来 30 天固定支出”。 |
| B-16 | Safe-to-Spend 与购买决策两套模型 | 仍存在 | `Sources/YuzhangFinance/Intelligence/DecisionEngine.swift:156-198` 对比 `Sources/YuzhangFinance/Intelligence/FinancialEngines.swift:669-710` | 现金在“调用方传了快照”时已统一；但决策仍自建 obligations（按 `lastOccurredAt`/`intervalDays` 判到期、×2）与 routine pace，未消费 `SafeToSpendInputBuilder`，两套模型只合并了一项。 |
| B-17 | 硬约束结果未绑定最终可行性 | **已修** | `Sources/YuzhangFinance/Intelligence/DecisionEngine.swift:250-251`、`:255`、`:290` | `hardGate.blocked` 已进入“现在买”分支：`buyable >= 0, !hardBlocked` 才给 `.feasible`；硬门失败时 headline 直接说明硬约束原因，不再是旁注。 |
| B-18 | 多币种账户余额被直接相加 | 仍存在 | `Sources/YuzhangFinance/Intelligence/ProfileAndTimeline.swift:42-48`；`Sources/YuzhangFinance/Intelligence/DecisionEngine.swift:156-158`；`Sources/YuzhangFinance/Intelligence/ScenarioEngine.swift:46-48` | 快照与资产负债表已按币种过滤；但 30 天现金流轨迹（`CashFlowTimelineEngine`，首页/简报在用：`App/YuzhangApp/YuzhangApp.swift:1743`）与两个引擎的“兼容回退”仍把各币种 `initialBalanceMinor` 直接相加。 |
| B-19 | 用“期初余额+本月净现金流”估算当前现金 | 仍存在 | `Sources/YuzhangFinance/Intelligence/ProfileAndTimeline.swift:42-56`；`Sources/YuzhangFinance/Intelligence/DecisionEngine.swift:156-165`；`Sources/YuzhangFinance/Intelligence/ScenarioEngine.swift:46-55`；`App/YuzhangApp/YuzhangApp.swift:1743`；`Sources/YuzhangAI/AgentTools.swift:283` | App 的决策/情景已传快照；但 `CashFlowTimelineEngine.project` 仍用 `cashLike + flow.netMinor`，且 App 调用未传快照；Agent 的 `calculate_scenario` 也未传 `availableCashMinor`，走旧口径。 |
| B-20 | 现金账户筛选未统一处理归档状态 | 仍存在 | `Sources/YuzhangFinance/Intelligence/ProfileAndTimeline.swift:42-44`；`Sources/YuzhangFinance/Intelligence/DecisionEngine.swift:156-158`；`Sources/YuzhangFinance/Intelligence/ScenarioEngine.swift:46-48` | 这三处 filter 仍只有 `type == .cash/.bank/.eWallet`，不含 `status == .active`；快照（`Sources/YuzhangFinance/FinancialSnapshot.swift:95-99`）与 `Sources/YuzhangFinance/Intelligence/BalanceSheet.swift:66` 已过滤 active。 |
| B-21 | 退款处理跨引擎口径差异（超额退款被截断） | 仍存在 | `Sources/YuzhangFinance/Intelligence/FinancialEngines.swift:70`、`:75`；`Sources/YuzhangFinance/Intelligence/BalanceSheet.swift:194`、`:200` | 仍是 `expense -= refund` + `max(0, expense)`；P0-6 修的是冲抵关系可追溯，没有改现金流/储蓄口径，超额退款仍被吞掉。 |
| B-22 | 金融内核金额加减无统一溢出保护 | 仍存在（部分） | `Sources/YuzhangFinance/FinancialStateEngine.swift:78-84` 已修；但 `Sources/YuzhangFinance/Intelligence/BalanceSheet.swift:76`、`:80`、`:85`、`:88`、`:94`，`Sources/YuzhangFinance/Intelligence/NetWorthHistory.swift:51`、`:56` 仍直接 `+=` | 重放主路径已用 `addingReportingOverflow`；资产负债表汇总、净值历史累计仍是裸 `+`，极端金额仍可 trap/回绕。 |
| B-23 | 资产负债表缺失余额回退到期初余额 | 仍存在 | `Sources/YuzhangFinance/Intelligence/BalanceSheet.swift:69` | `balances[account.id]?.minorUnits ?? account.initialBalanceMinor` 原样保留；没有 incomplete 标记，缺失重放结果时会把期初当余额发布。 |
| B-24 | `FinancialState.ledgerVersion` 与内部余额版本不一致 | 仍存在 | `Sources/YuzhangFinance/FinancialStateEngine.swift:88`、`:102`、`:109` | `initialState` 固定用 0，`apply` 写 `state.ledgerVersion`（因此余额上的版本恒为 0）；`replay` 只给外层 `FinancialState.ledgerVersion` 回填真实版本，`AccountBalance.ledgerVersion` 仍未统一。 |
| B-25 | 资产负债表流动性资产被负余额拉低 | 仍存在 | `Sources/YuzhangFinance/Intelligence/BalanceSheet.swift:90` | 非信用卡分支的负余额已计入 liabilities（`:87-88`），但仍无条件 `liquid += balance`，流动性资产被同一笔负余额拉低。 |
| B-26 | 余额校准并发竞态（同 B-08） | 仍存在 | `Sources/YuzhangFinance/NL/RecordPipeline.swift:122-158` | 同 B-08：读→算→写跨多次 await，无数据层原子 command / 版本校验。 |
| B-27 | 校准差额计算整数溢出 | **已修** | `Sources/YuzhangFinance/NL/RecordPipeline.swift:136-141` | `subtractingReportingOverflow` + `delta.magnitude` + `magnitude <= Int64.max` 校验，溢出抛 `LedgerError.amountOverflow`（不截断）。 |
| B-28 | 校准拒绝零余额（同 B-05） | 仍存在 | `Sources/YuzhangFinance/NL/RecordPipeline.swift:121` | 同 B-05：0 仍被 `guard expectedMinor > 0` 拒绝。 |
| B-29 | 校准幂等键无稳定操作身份（同 B-08） | **已修** | `Sources/YuzhangFinance/NL/RecordPipeline.swift:143-149`；`Sources/YuzhangData/LedgerStore.swift:514-523` | 幂等键改为内容指纹（账户 + 目标余额 + 校准前余额），并随 `record()` 写入 `transaction_operations`；重试可命中同一笔记账，不再依赖秒级时间。 |
| B-30 | 校准结果与调整交易无持久化业务闭环 | 仍存在 | `Sources/YuzhangFinance/NL/RecordPipeline.swift:146-159`；`Sources/YuzhangData/Migrations.swift:63-69` | 校准前值只拼进 note 文本；迁移里只有 `transaction_operations` 幂等表，没有 calibration operation 表记录目标余额/前值/账本版本/状态。失败与冲突仍不可查询。 |
| B-35 | 批量导入缺持久化批次状态、部分成功难恢复 | 仍存在 | `Sources/YuzhangFinance/LedgerImporter.swift:195-198`、`:244`；`Sources/YuzhangData/Migrations.swift` 建表清单无 `import_batch` | `imported/failed/categoriesCreated` 仍是局部变量，逐行 `recordIfNew`；P1-2 只用测试证明“重跑会收敛”，没有持久化批次/行状态——重启后仍无法知道哪些行失败、该不该续跑。 |
| B-36 | 导入用旧账户快照，可能重复建账户 | 仍存在 | `Sources/YuzhangFinance/LedgerImporter.swift:200`、`:212`、`:220`；`Sources/YuzhangData/LedgerStore.swift:175-179`；`Sources/YuzhangData/Migrations.swift:13-23` | 循环前只 `fetchAccounts()` 一次，`resolveAccount` 用旧列表查名；`ensureAccount` 仍是“先查后建”，`accounts` 表也没有 `(name, currency)` 唯一约束。 |
| B-38 | 财务计算未基于同一份不可变快照 | 仍存在 | `App/YuzhangApp/YuzhangApp.swift:1629-1633`、`:1653` | accounts/transactions/categories/tags 仍是四次独立 `await`，最后才读 version；events 与 integrity 在发布之后另读一次。没有单读事务/`LedgerReadSnapshot`，读到一半的账本仍可被拼成一份“完整”状态。 |
| B-39 | 读取失败伪装成“没有数据” | 仍存在 | `App/YuzhangApp/YuzhangApp.swift:1713`、`:1730`、`:2821`（以及 `:1850`、`:1873` 等） | 核心 `refresh()` 已改为失败保留上一份快照；但旁路读取仍是 `(try? await …) ?? []`。尤其 `cachedEvents = (try? await store.fetchEvents()) ?? []` 会让资产负债表/分析在读取失败时静默变成“没有数据”。 |
| B-40 | 财务结论缺统一发布门禁 | 仍存在（部分） | `Sources/YuzhangFinance/FinancialConclusionGate.swift:1-60` 已存在；`Sources/YuzhangFinance/Intelligence/FinancialEngines.swift:268-269`、`Sources/YuzhangFinance/Intelligence/DecisionEngine.swift:133` 已消费；未接入：`Sources/YuzhangFinance/Intelligence/AskEngine.swift:231`、`Sources/YuzhangAI/AgentTools.swift:283`、`Sources/YuzhangProduct/WidgetSnapshot.swift:20-26`、`App/YuzhangApp/YuzhangApp.swift:2345-2368` | 门禁类型和 Home/Safe-to-Spend/决策的接线已落地；但 Ask 普通问答、Agent 工具、Widget 快照、主动提醒仍未携带 completeness/verdict，同一份坏账本仍可从这些入口发布无标注结论。 |
| B-42 | `replay()` 版本问题（同 B-24） | 仍存在 | `Sources/YuzhangFinance/FinancialStateEngine.swift:88`、`:102`、`:109` | 同 B-24：余额上的 `ledgerVersion` 恒为 0，未在 replay 结束统一回填，也未删除冗余字段。 |
| B-43 | 发布门禁（同 B-40） | 仍存在（部分） | 同 B-40；另 `App/YuzhangApp/YuzhangApp.swift:2345-2368` | 门禁尚未真正控制 Ask / Widget / Agent / 主动提醒的发布；目前只覆盖 Safe-to-Spend 与购买决策。 |

## 与旧报告的差异（仅“仍存在”集合内）

- **新判定为已修**：B-10（P1-1 迁移错误分类 + 索引/schema 对账）、B-17（硬门绑定 verdict）、
  B-27（校准溢出）、B-29（校准内容化幂等键）。
- **部分缓解但仍存在**：B-04（写入被 `RefundAllocationPolicy` 拦下，匹配仍不看币种）、
  B-09（完整性已传播并门控两个引擎，资产负债表/Widget 仍发布）、
  B-22（重放主路径已修，汇总处未修）、B-40/B-43（门禁已建，Ask/Widget/Agent/主动提醒未接入）。
- 其余条目在 HEAD 上仍是原结构，未见对应修复。

## 不在本次范围

旧报告中状态不是“仍存在”的 7 条：B-07、B-37、B-41（误报/不适用）与
B-31～B-34（已修）。其中 B-31～B-34 的修复已随 `f76ee5e` 进入 HEAD；
其“并发双冲销 / UPDATE 影响 0 行 / 关系插入失败回滚 / 响应丢失重试”的补测是否齐全，
需要单独复核，不在本文件结论内。
