# 审计核实报告 B（行号 233744–239463）

> 只读核实，未修改任何源码/测试/脚本，未运行 `swift build` / `swift test` / `xcodebuild`。

## 核查基准与说明

- **审计文件**：`/Users/kerry/Downloads/ChatGPT_PRD与AI产品评估_20261027-1207.md`（只读），本报告覆盖 `sed -n '233744,239463p'`。
- **代码基准**：仓库 `HEAD = c5ef446`（2026-10-25）。任务说“仓库已推进到 10-27”，但本 checkout 没有任何 10-26/10-27 的提交；实际变化是**工作区里正在被并行修改的未提交改动**，核查时点 `2026-10-27 12:23` 时 `git status` 显示 4 个 M 文件：
  `Sources/YuzhangData/LedgerStore+Ports.swift`、`Sources/YuzhangData/LedgerStore.swift`、`Sources/YuzhangData/SQLiteDatabase.swift`、`Sources/YuzhangDomain/LedgerCommand.swift`（md5 依次 `a44fc286…`、`38734f9d…`、`136741b6…`、`ad97fa70…`）。
- 因此：**B-31～B-34 的“已修”仅指工作区未提交改动**（修复帧为 `correct()` / `amend()` 事务内校验与内容幂等键），其余文件在 HEAD 与工作区一致，行号可直接对应当前代码。若后续继续并行修复，表中“仍存在”需以最终提交后的代码复跑确认。
- **边界**：本范围首 3 条（B-01～B-03）属于上一轮“AI 识别、确认入账与自学习闭环”的尾部（行 233744 恰是该轮 `# chatgpt response` 标题），若 A 也覆盖请合并去重。
- **状态定义**：`已修`＝当前代码已消除该缺陷；`仍存在`＝当前代码仍可复现/仍具备该缺陷结构；`误报/不适用`＝当前代码没有审计描述的机制，或该风险不成立。
- 去重关系：B-26/B-29 与 B-08 同源；B-28 与 B-05 同源；B-42 与 B-24 同源；B-43 与 B-40 同源（B-43 在原审计中标题写 P1、正文写“优先级：P0”，按 P0 列入）。

## P0 逐条核实

| # | 审计条目（缩写） | 状态 | 证据（file:line） | 最小修复建议 |
|---|---|---|---|---|
| B-01 | 多笔记账静默丢弃无法解析的片段 | 仍存在 | `Sources/YuzhangFinance/NL/RecordPipeline.swift:156-192`（173-174 仍 `guard … else { continue }`）；对外仅返回 `[TransactionDraft]`：`App/YuzhangApp/YuzhangApp.swift:3118` | `draftEntries(from:)` 改为返回逐片段结果（draft/missingAmount/parseFailed），失败片段不得静默 `continue`；`RecordOrchestration` 与待确认 UI 展示“未处理片段”。 |
| B-02 | 确认幂等键绑定原始文本而非最终内容 | 仍存在 | `RecordPipeline.swift:362-382`、`RecordPipeline.swift:601-608`（`rawInput|120s 桶`，窗口 120 秒） | `confirm()` 改用草稿创建时生成的稳定 `confirmationOperationID`，键=操作 ID；业务身份（同文本是否再记一笔）另用显式字段表达。 |
| B-03 | 草稿阶段就写正式业务实体 | 仍存在 | `RecordPipeline.swift:241`、`:267`（`ensureAccount`）、`:310`、`:346`（`ensureCategory`）、`:351`（`upsertMerchant`，注释还写着“确认时创建”但实际在 draft 内执行） | `draft(fromResolved:)` 只产出 `PendingEntityProposal`，把 `ensureAccount/ensureCategory/upsertMerchant` 移到 `confirm()` 的事务路径内。 |
| B-04 | 报销冲抵匹配不按币种过滤 | 仍存在 | `Sources/YuzhangDomain/Ports.swift:187-191`、`:209-217`（`exact` 只比较 `minorUnits`）；调用方 `Sources/YuzhangData/LedgerStore+Ports.swift:381-395` 传入 `currency` 但未使用 | `ReimbursementMatcher.bestMatch` 改收 `Money`/`currency`，在 `eligible` 里先按同币种过滤；跨币种报销需显式汇率依据。 |
| B-05 | 余额校准拒绝零余额 | 仍存在 | `RecordPipeline.swift:119-121`（`guard expectedMinor > 0`）；测试钉住该行为：`Tests/YuzhangFinanceTests/BalanceCalibrationTests.swift:97` | 校准入口改收 `SignedAmount`（允许 0，负值按账户类型策略），差额 0 返回 `alreadyAccurate`。 |
| B-06 | 跨币种折算缺零金额/舍入边界 | 仍存在（溢出已防护，零仍靠下游兜底） | `RecordPipeline.swift:560-575`（`converted >= 0` 有护栏，但无 `rate > 0`；舍入后 0 由 `Sources/YuzhangDomain/EconomicEventFactory.swift:55` 以 `invalidAmount` 兜底）；`Sources/YuzhangFinance/FXService.swift:41-53`（新鲜值校验 `>0`，但 `prime()` 可注入 0/负） | `resolveEffectAmount` 增 `guard rate > 0 else { fxRateUnavailable }`；舍入后为 0 抛专用“低于最小记账单位”错误。 |
| B-07 | 跨币种转账双边共用一个金额 | 误报/不适用 | `Sources/YuzhangDomain/EconomicEventFactory.swift:27-29`（双边同一 `effectAmount`）、`:74-81`（目标币种不符显式拒绝） | 当前版本未承诺跨币种转账且 Fail Closed，不构成错误行为；建议在 PRD/错误文案写明“不支持跨币种转账”；若要做需 `TransferCommand` 双金额+汇率快照。 |
| B-08 | 余额校准并发竞态可重复调整 | 仍存在 | `RecordPipeline.swift:116-155`（`fetchAccount`→`fetchEvents`→`replay`→`record` 跨多次 await，无事务/版本校验） | 新增数据层原子 command：事务内读余额→算差额→写 adjustment；或先加串行化 + `expectedLedgerVersion` 校验。 |
| B-09 | 坏经济事件跳过后仍用不完整账本算余额 | 仍存在 | `Sources/YuzhangData/LedgerStore.swift:21-41`（`IntegrityReport` 仅内存计数）、`:258-267`（`fetchEvents` 跳过坏行）；`integrityReport()` 在 `Sources/` 内无生产消费者（仅测试） | 建 `LedgerIntegrityGate`：`replay` 入口在 `skippedEvents>0` 时返回“余额不可信”，Home/决策/Widget 统一消费该状态。 |
| B-10 | `applyAddColumn()` 把其他迁移错误误判为已执行 | 仍存在（当前实际风险低，属迁移框架隐患） | `Sources/YuzhangData/Migrations.swift:213-227`；015 迁移本身含 `CREATE TABLE`+`ALTER TABLE` 两条语句（`Migrations.swift:706-712`），符合审计描述的多操作场景 | 仅当识别到 duplicate-column 且该迁移**全部**后置 schema 满足时才补版本；多语句迁移逐步校验后置条件。 |
| B-11 | 备份恢复容忍经济事件写失败后继续提交 | 仍存在 | `Sources/YuzhangData/LedgerStore+Ports.swift:1417-1434`（事件插入 `catch` 后仅记录并继续，`:1441` COMMIT） | 事件/效应按严格一致性恢复：核心事件失败则整批回滚，或明确产出 `recoveryMode = partial` 且 UI 不显示“恢复完成”。 |
| B-12 | 恢复后自检使用原始备份集合 | 仍存在 | `LedgerStore+Ports.swift:1448-1455`（`accountIDs`/`transactionIDs` 仍来自入参 `accounts`/`transactions`） | 自检改为从最终 DB `SELECT` 读回集合，并逐交易核对“存在有效事件”；同 ID 不同内容纳入冲突报告。 |
| B-13 | Safe-to-Spend 把缺失数据当零 | 仍存在 | `Sources/YuzhangFinance/Intelligence/FinancialEngines.swift:255-269`（`safe(_:)=v ?? 0`、缺项→`.approximate`）、`:300-311`（`explain` 同口径） | `SafeToSpendInput` 增逐项 completeness/未知原因；缺失项不得按 0，输出 `provisional/blocked` 而不是近似金额。 |
| B-14 | 首页/Siri/装配器时间区间口径不一致 | 仍存在 | `FinancialEngines.swift:636`（`duration: reference.timeIntervalSince(monthStart)`，无 +1）对比统一函数 `:29-32`（`+1`） | `SafeToSpendInputBuilder.build` 改用 `currentMonthToDateInterval(reference:calendar:)`，并让一次计算共享同一 `reference`。 |
| B-15 | 未来固定支出未排除已逾期义务 | 仍存在 | `FinancialEngines.swift:654-661`（只判 `days <= 30`，无 `days >= 0`） | 周期义务循环加 `days >= 0`，逾期未确认义务单独处理，不并入未来 30 天。 |
| B-16 | Safe-to-Spend 与购买决策两套模型 | 仍存在 | `Sources/YuzhangFinance/Intelligence/DecisionEngine.swift:131-173`（自算 `cashLike`+MTD 现金流+义务+日常节奏）对比 `FinancialEngines.swift:639-643` | `DecisionEngine.evaluate()` 改为消费 `SafeToSpendInputBuilder`/共享 `FinancialSnapshot`，删除自建现金与义务计算。 |
| B-17 | 硬约束结果未绑定最终可行性 | 仍存在（UI 仅追加提示） | `DecisionEngine.swift:212`（算 `hardGate`）与 `:219-224`（`verdict: .feasible` 只看 `buyable >= 0`）；`App/YuzhangApp/YuzhangApp.swift:4277-4282` 只把 `blocked` 显示成红字 | “现在买”选项的 verdict 由 `hardGate.blocked` 决定（blocked→`.infeasible`），把门禁作为发布条件而非旁注。 |
| B-18 | 多币种账户余额被直接相加 | 仍存在 | `FinancialEngines.swift:639-643`、`DecisionEngine.swift:131-140`、`ProfileAndTimeline.swift:42-50`、`ScenarioEngine.swift:44-53`（均无 currency/status 过滤） | 汇总前按目标币种过滤（或经 FX 折算并保留汇率依据），规则收敛到 `AccountBalancePolicy`/`FinancialStateProvider`。 |
| B-19 | 用“期初余额+本月净现金流”估算当前现金 | 仍存在 | `FinancialEngines.swift:642-643`、`DecisionEngine.swift:140`、`ProfileAndTimeline.swift:50`、`ScenarioEngine.swift:53` | 统一改用 `FinancialStateEngine.replay` 的账户余额，删除各引擎的 initial+MTD 估算；calibration/转账/冲销自然纳入。 |
| B-20 | 现金账户筛选未统一处理归档状态 | 仍存在 | `FinancialEngines.swift:639-641`、`DecisionEngine.swift:132-133`、`ProfileAndTimeline.swift:43-44`、`ScenarioEngine.swift:45-46`（对比 `Sources/YuzhangFinance/Intelligence/BalanceSheet.swift:66` 已过滤 `status == .active`） | 领域层引入 `countsTowardAvailableCash/status` 策略，各引擎统一调用，禁止各自写 `type == .cash || …`。 |
| B-21 | 退款处理跨引擎口径差异（超出支出被截断） | 仍存在 | `FinancialEngines.swift:70`（`expense -= refund`）、`:75`（`max(0, expense)`）；`SavingsEngine` 同口径截断 `BalanceSheet.swift:200-201` | `CashflowSummary` 增 `refundMinor`/净现金流字段，支出与退款分开表达；禁止用 `max(0,expense)` 吞掉超额退款。 |
| B-22 | 金融内核金额加减无统一溢出保护 | 仍存在（防御性 P0） | `Sources/YuzhangFinance/FinancialStateEngine.swift:76-79`（`-effect.amount.minorUnits` 与 `existing.minorUnits + delta` 均未检查） | 用 `addingReportingOverflow` 与 checked negate，溢出抛 `FinancialStateError`；`BalanceSheet`/`NetWorthHistory` 汇总处同改。 |
| B-23 | 资产负债表缺失余额回退到期初余额 | 仍存在 | `BalanceSheet.swift:69`（`balances[account.id]?.minorUnits ?? account.initialBalanceMinor`） | 缺失余额时标记 incomplete/不发布精确净值；删除 `?? initialBalanceMinor`，由调用方保证完整重放输入。 |
| B-24 | `FinancialState.ledgerVersion` 与内部余额版本不一致 | 仍存在 | `FinancialStateEngine.swift:94`（初态版本 0）、`:76-79`（apply 写 `state.ledgerVersion`）、`:101`（外层回填传入版本） | `replay()` 结束后统一回填 `balances[*].ledgerVersion = ledgerVersion`，或删除 `AccountBalance.ledgerVersion`。 |
| B-25 | 资产负债表流动性资产被负余额拉低 | 仍存在 | `BalanceSheet.swift:90`（非信用卡分支无条件 `liquid += balance`，负余额已同时计入 liabilities） | `liquid` 只累加正资产；另设 `netLiquidPosition = liquidAssets − shortTermLiabilities` 单独表达。 |
| B-26 | 余额校准并发竞态（同 B-08） | 仍存在 | `RecordPipeline.swift:116-155` | 同 B-08：校准做成数据层原子 command（事务内读→算→写）。 |
| B-27 | 校准差额计算整数溢出 | 仍存在 | `RecordPipeline.swift:132`（`expectedMinor - current.minorUnits`）、`:138`（`abs(delta)`） | 改 `subtractingReportingOverflow`，`Int64.min` 场景拒绝且不回退；`FinancialStateEngine.apply` 同改（B-22）。 |
| B-28 | 校准拒绝零余额（同 B-05） | 仍存在 | `RecordPipeline.swift:119-121` | 同 B-05：按余额语义（SignedAmount）校验，允许 0。 |
| B-29 | 校准幂等键无稳定操作身份（同 B-08） | 仍存在 | `RecordPipeline.swift:136`（键 = 账户+目标+**秒级时间**） | 键改为稳定 `operationID` 或内容指纹，并写入 `transaction_operations` 以便重试核验。 |
| B-30 | 校准结果与调整交易无持久化业务闭环 | 仍存在 | `RecordPipeline.swift:130-149`（前值只存在 note 文本里）；`Migrations.swift:63-69` 仅 `transaction_operations` 幂等登记，无校准操作状态表 | 建 calibration operation 记录（目标余额/前值/账本版本/状态/交易 ID），与 adjustment 同事务写入；失败/冲突也要留状态。 |
| B-31 | `correct()` 事务外检查且不验更新结果 | 已修（工作区未提交） | 工作区 `LedgerStore+Ports.swift:1609-1618`（状态在 `BEGIN IMMEDIATE` 后用 `fetchTransactionLocked` 复核）、`:1673-1675`（提交前 `assertCorrectionInvariants` 校验状态/事件/关系/版本） | 修复正确；补“并发双冲销”与“UPDATE 影响 0 行”回归测试后提交。 |
| B-32 | `correct(.reverse)` 冲销关系在提交后写入 | 已修（工作区未提交） | 工作区 `LedgerStore+Ports.swift:1651-1671`（关系写入移入事务）、`:1686-1705`（`assertCorrectionInvariants` 校验关系唯一） | 修复正确；补“关系插入失败→整体回滚”的失败注入测试。 |
| B-33 | `amend()` 事务开启后 `await fetchAccounts()` | 已修（工作区未提交） | 工作区 `LedgerStore+Ports.swift:1793`（`fetchAccounts` 移到 `BEGIN` 之前）、`:1819` 才开始事务、事务内用 `fetchTransactionLocked` | 修复正确；补 actor 重入/并发编辑测试。 |
| B-34 | `amend()` 幂等键依赖秒级时间戳 | 已修（工作区未提交） | 工作区 `LedgerStore+Ports.swift:1810-1817`（内容指纹键+同键同请求校验+返回首次结果）、`:1920-1954`（`amendIdempotencyKey`/`assertSameAmendment`）、`:1834-1840` 写 `transaction_operations` | 修复正确；同键不同内容已显式冲突；补“响应丢失后重试”测试。 |
| B-35 | 批量导入缺持久化批次状态、部分成功难恢复 | 仍存在 | `Sources/YuzhangFinance/LedgerImporter.swift:195-256`（`imported/failed/categoriesCreated` 全为局部变量）、`:243` 逐行 `recordIfNew`；无 `import_batch` 表（`Migrations.swift` 建表清单无该表） | 建 `import_batch`/`import_row_state`，逐行持久化 pending/committed/failed/duplicate，恢复时续跑而非重新猜测。 |
| B-36 | 导入用旧账户快照，可能重复建账户 | 仍存在 | `LedgerImporter.swift:200`（循环前只取一次 `accounts`）、`:271-275`（用旧列表查名）；`Sources/YuzhangData/LedgerStore.swift:151-156`（`ensureAccount` 先查后建，非事务原子） | `resolveAccount` 每行重查（或由 store 原子解析）；`ensureAccount` 用 `(name,currency)` 唯一约束+事务内查重。 |
| B-37 | 不能把 `ledgerVersion` 当成所有数据唯一版本 | 误报/不适用（当前无版本缓存） | 无按版本键的缓存；预算/目标写入后全量 `refresh()`（`App/YuzhangApp/YuzhangApp.swift:2429`、`:2584`）；`ledgerVersion` 甚至被 PersonalModel 忽略：`Sources/YuzhangFinance/Intelligence/PersonalModel.swift:239`（`_ = ledgerVersion`） | 当前无需改；若将来引入“按版本复用”，必须拆 `FinancialInputVersion`/`PolicyVersion` 等并规定递增职责。 |
| B-38 | 财务计算未基于同一份不可变快照 | 仍存在 | `App/YuzhangApp/YuzhangApp.swift:1582-1590`（accounts/transactions/categories/tags 分别读取，最后才读 version）、`:2738`（事件表另读一次） | 增 `LedgerReadSnapshot`：单读事务内取 version+accounts+transactions+events+effects；`refresh()`/`ensureFinancialStateLoaded()` 消费同一快照。 |
| B-39 | 读取失败伪装成“没有数据” | 仍存在 | `YuzhangApp.swift:1584-1587`、`:1607`、`:1633`、`:2738`、`:1793` 等大量 `(try? await …) ?? []` | 用 `DataAvailability<T>` 包装读取；失败置 `unavailable` 并阻断财务结论，禁止转空集合。 |
| B-40 | 财务结论缺统一发布门禁 | 仍存在 | `FinancialEngines.swift:255-257`（仅“现金缺失”降级）、`Sources/YuzhangProduct/FinancialAPI.swift:11-22`（仅 exact/approximate/unavailable 三态展示）；全仓无 `FinancialConclusionGate`（grep 无实现/消费者） | 建 `FinancialConclusionGate`：输入完整性/快照一致性/新鲜度/硬约束→verified/estimated/provisional/blocked；Home/Ask/Siri/Widget/决策统一消费。 |
| B-41 | 缓存键必须覆盖全部实质性输入 | 误报/不适用（当前无此缓存） | 无按 `ledgerVersion` 键的计算缓存；唯一持久化结果是 `WidgetSnapshot`，仅按时间判新鲜：`Sources/YuzhangProduct/WidgetSnapshot.swift:24`、`:86`（6h），不含任何版本/输入身份 | 当前无失效；若引入结果缓存，键需含 budget/goal/obligation/policy 版本；建议给 Widget 快照补 `ledgerVersion` 绑定。 |
| B-42 | `replay()` 版本问题（同 B-24） | 仍存在 | `FinancialStateEngine.swift:94`、`:101` | 同 B-24：重放结束统一回填内部余额版本或删除冗余字段。 |
| B-43 | 发布门禁（原审计标题 P1、正文“优先级：P0”，同 B-40） | 仍存在 | 同 B-40；另见 `FinancialEngines.swift:257`（唯一降级只覆盖“现金缺失”） | 同 B-40：门禁必须真正控制 Home/Ask/Siri/Widget/决策/主动提醒的发布，而不只是加状态字段。 |

## 小结

- **仍存在：36 条**（去重后 35 个独立问题；B-26/B-29≈B-08、B-28≈B-05、B-42≈B-24、B-43≈B-40）。
- **已修：4 条**（B-31～B-34，仅工作区未提交改动，核查时点 12:23 快照；需补回归测试后提交并复跑）。
- **误报/不适用：3 条**（B-07 跨币种转账属产品范围且代码 Fail Closed；B-37、B-41 当前不存在按 `ledgerVersion` 的判断/缓存，失效靠全量 `refresh()` 承担）。

**最该先修的 2 条：**

1. **B-13（连带 B-40/B-43）——缺失数据按零 + 无发布门禁。** 这是唯一直接“高估用户还能花多少”的缺陷：义务/缓冲/收入读数失败或缺失时 `safe()=v ?? 0` 仍给出 `approximate` 金额，而 Home、Siri、Ask、决策各自发布，没有统一拦截。修复面集中在 `SafeToSpendEngine`/`SafeToSpendInput` 与一个门禁类型，投入小、对用户误导最直接。
2. **B-18/B-19（连带 B-16/B-20）——多币种直接相加 + “期初余额+本月净流”估算现金。** 这是“一个错误源头 × 全部入口”：同一段 `cashLike = filter(type).reduce(initialBalanceMinor)` 复制在 Safe-to-Spend、DecisionEngine、CashFlowTimeline、ScenarioEngine 四处，既混币种、又漏历史交易，会让首页、Siri、购买决策、现金流预测同时给出错误的现金基数。应先落地 `FinancialStateProvider`（账本重放唯一入口）再改各引擎。

**不确定/需注意：** B-10 按当前 015 迁移（确含两条语句）属真实隐患但今日触发概率低；B-22 为防御性（正常金额不会触界）；B-06 已有溢出/负值护栏，“仍存在”指零汇率与舍入为 0 的错误分类不清晰；若按“已防护即不算 P0”口径，B-06 可降为 P1。
