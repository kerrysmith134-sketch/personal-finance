# 审计核实（C 段 · 第 17–28 轮 P0）

只读核实，不修改源码/测试/脚本。核实对象：`ChatGPT_PRD与AI产品评估_20261027-1207.md` 第 239464–246389 行（11 轮，共 53 条 P0）。

## 核实基准与重要前提

- **代码基准**：工作区 2026-10-27 12:13–12:24（`git HEAD` = c5ef446，2026-10-25；工作区开始核实时为 clean）。
- **核实期间工作区被并发修改**：12:16–12:19 有协作者改动了 4 个文件（`LedgerStore.swift`、`LedgerStore+Ports.swift`、`SQLiteDatabase.swift`、`LedgerCommand.swift`，+285/−56 行，未提交、未编译/test），内容恰好是 `correct()` 事务化、`amend()` 去事务内 await、`advanceLedgerVersionLocked()`、`assertSameRequest`、`assertRecordInvariants` 等。**因此第 6/11 轮有 7 条依赖“工作区未提交修改”判为已修；若以 git HEAD 或修改被回退为基线，这 7 条全部仍存在。** 已在表中逐条注明。
- 本报告未运行 `swift build` / `swift test` / `xcodebuild`，只做读码与 grep。行号以核实时刻工作区为准。
- 状态取值：`已修` / `仍存在`（含“部分修复”，修复不完整时在证据列注明）/ `误报·不适用`。
- 审计条目原文中自评 P1 但标题写成 P0 的两条（R9-4、R10-4）按标题收入，并在状态列注明。

## 逐条核实表

| # | 审计条目（缩写） | 状态 | 证据（file:line） | 最小修复建议 |
|---|---|---|---|---|
| C-01 | R1-1 七类写入口不推进任何版本（改分类/报销/归属/删分类/改账户名/默认账户/分类预算） | 仍存在 | `LedgerStore+Ports.swift:337`(updateTransactionMetadata)、`:359`(setReimbursement)、`:738`(setBeneficiary)、`:284`(deleteCategory)、`:330`(renameAccount)、`:316`(setDefaultAccount)、`:1563`(setCategoryBudget) 均无 `current_version` 更新；全仓版本递增只有 `LedgerStore.swift:350` 一处（record/correct/amend） | 给这些入口统一包 `BEGIN IMMEDIATE` 并调用 `advanceLedgerVersionLocked()`；分类/预算/账户配置建议另设 `analysis_input_version`，避免把“账本事实版本”和“分析输入版本”混为一谈。 |
| C-02 | R1-2 `refresh()` 把读取失败变成空账本/版本 0 | 仍存在 | `App/YuzhangApp/YuzhangApp.swift:1584-1591`（`(try? await store.fetchAccounts()) ?? []` 四连、`currentLedgerVersion() ?? 0`），失败后仍继续 `buildIntelligenceSnapshot()`/`makeHomeState()`/`writeWidgetSnapshot()` | `refresh()` 改 do/catch，失败保留上一份成功快照并置 `RefreshState.failed`；失败时不得构建/发布结论、不得写 Widget。 |
| C-03 | R1-3 Widget 快照不保存账本版本 | 仍存在 | `YuzhangProduct/WidgetSnapshot.swift:19-27`（只有文案字段，无 ledgerVersion）；`:154` 新鲜度只看 `updatedAt` | 快照加 `ledgerVersion`+`inputVersion`（schemaVersion+1，旧版解码按 stale 降级）；`read()` 版本不等直接返 `.stale`。 |
| C-04 | R1-4 Widget `safeToSpendText` 丢失 exact/approximate 语义 | 仍存在 | `YuzhangApp.swift:2695-2699`（`.exact` 与 `.approximate` 同走 `approximate: true`）；`YuzhangShared.swift:110-134` 近似档会舍入到 2 位有效数字且无“约”标记 | `.exact` 用 `approximate: false`；快照存结构化状态+数值，展示文本由 Widget 生成。 |
| C-05 | R1-5 清空账本把版本重置为 0，破坏单调性 | 仍存在 | `LedgerStore+Ports.swift:2252`（`UPDATE ledger_metadata SET current_version = 0`）；全仓无 generation/epoch | 加 `generation`(UUID/epoch) 列，wipe/restore 换新 generation；缓存与 Widget 以 `(generation,version)` 为身份。 |
| C-06 | R1-6 备份恢复无版本与快照契约 | 仍存在 | `LedgerStore+Ports.swift:1297-1462`（全程不更新 `current_version`）；`:1424-1429` 单条事件失败仅记 inconsistencies；`YuzhangApp.swift:2617-2627` 恢复后 `refresh()` 读到的仍是旧版本 | 恢复成功末尾推进一次版本（或换 generation），并清 Widget 快照；恢复结果用结构化 `RestoreResult` 区分 complete/partial。 |
| C-07 | R2-1 决策硬约束失败仍可能判定可行 | 仍存在 | `DecisionEngine.swift:212` 算出 `hardGate`，但 `:219-224` 仍以 `if buyable >= 0` 决定 `.feasible`，`hardGate` 只被附带返回 | verdict 改为 `hardGate.blocked ? .infeasible : …`；hardGate 缺失/无法验证时输出 undetermined，不出“可行”。 |
| C-08 | R2-2 Safe-to-Spend 把“义务未知”按 0 处理 | 仍存在 | `FinancialEngines.swift:259-269`（`safe = v ?? 0`，缺项仍返回 `.approximate`）；`:677` 无周期义务时 `expectedObligationsMinor: nil` | 六项输入改带 availability；`expectedObligations` 为 unknown 时返回 `.insufficientData`/阻止发布，而不是 `.approximate`。 |
| C-09 | R2-3 Safe-to-Spend/Decision/CashFlow 不共享同一套事实 | 仍存在 | `DecisionEngine.swift:131-141`、`FinancialEngines.swift:638-642`、`ScenarioEngine.swift:50-57`、`ProfileAndTimeline.swift:45-51` 各自用“期初余额 + 本月净流”近似当前余额；`FinancialStateEngine.replay()` 未参与 | 抽 `FinancialInputSnapshot`（currentBalance 唯一来源=账本 replay），四个引擎只消费快照。 |
| C-10 | R2-4 现金流预测只比期初期末，不按时间顺序 | 仍存在 | `ScenarioEngine.swift:59-62`（`baseMin = baseEnd`、`scenarioMin = scenarioEnd`，注释自认匀速假设）；`:63-70` 击穿也只按 `scenarioEnd` 判 | 复用逐日路径算 `min`/`breachDate`；情景差异按日叠加，不得用期末值代替最低点。 |
| C-11 | R2-5 未来义务无统一调度规则 | 仍存在 | `FinancialEngines.swift:655-666`（`if days <= 30` 无下界，第二次扣费用 `nextExpectedAt + intervalDays`）；`DecisionEngine.swift:147-154`（用 `lastOccurredAt` 推算）；`ProfileAndTimeline.swift:58-72`（`offset < 0` 的逾期义务直接丢弃） | 建 `ObligationSchedule`（future/overdue/paid/cancelled + 日历规则），三处只消费同一到期事件列表。 |
| C-12 | R3-1 Ask 证据验证结果不控制输出 | 仍存在 | `YuzhangApp.swift:3576-3582`：`grounded` 计算后仍 `lastAskResult = .analysis(answer)`（原始 answer），无 coverage 门禁；`ClaimVerification.finalStatement` 全仓无消费方（grep 只在 TrustPlane 定义），UI 只加一个 authority 标签、正文仍是原答案（`YuzhangApp.swift:4411-4422`） | 赋值前过 `AnswerReleaseGate`：未全支持→展示 `finalStatement`/拒绝发布；coverage<1 不出原金额。 |
| C-13 | R3-2 空主张集合=100% 覆盖率 | 仍存在 | `YuzhangTrust/TrustPlane.swift:266-268`（`guard !claims.isEmpty else { return 1 }`）；`Tests/YuzhangFinanceTests/TrustPlaneTests.swift:105` 把 1.0 固化成断言 | 空集合返回 0（或“不可判定”），同步改测试；门禁不应把“无主张”当“无缺口”。 |
| C-14 | R3-3 数值主张验证过宽，证据可无关 | 仍存在 | `TrustPlane.swift:246-250`（numeric/comparative 只检查存在 `authority >= .observed` 的证据，不校验金额/币种/计算绑定）；`AnswerEvidence.swift:114-121` 主张只带 headline 文本 | 数值主张要求“计算证据金额/币种 == 主张金额”，否则降级为描述；补金额不一致的反例测试。 |
| C-15 | R3-4 Safe-to-Spend 近似值把未知义务按 0（与 C-08 同源） | 仍存在 | 同 C-08：`FinancialEngines.swift:259-269`、`:677` | 同 C-08。 |
| C-16 | R3-5 Safe-to-Spend 用非权威余额（与 C-09 同源） | 仍存在 | 同 C-09：`FinancialEngines.swift:638-642` | 同 C-09。 |
| C-17 | R3-6 逾期义务混入未来 30 天（与 C-11 同源） | 仍存在 | 同 C-11：`FinancialEngines.swift:655-666` | 同 C-11。 |
| C-18 | R4-1 硬约束不控制判定（重复 C-07）+ 缓冲 nil 当 0 | 仍存在 | `DecisionEngine.swift:143`（`constitutionBufferMinor ?? 0`）；`:212-224`（同 C-07） | 区分“未设置”与“明确为 0”：nil 时硬门输出 undetermined，不得当作 0 缓冲放行。 |
| C-19 | R4-2 可用现金非统一账本余额（重复 C-09） | 仍存在 | `DecisionEngine.swift:131-141` | 同 C-09。 |
| C-20 | R4-3 期末余额当作最低余额（重复 C-10） | 仍存在 | `ScenarioEngine.swift:59-62` | 同 C-10。 |
| C-21 | R4-4 Scenario 与现金流的退款语义不一致 | 仍存在 | `ScenarioEngine.swift:87-96`（只累加 income/expense，无 `.refund` 分支）；对比 `FinancialEngines.swift:70`（退款冲减支出） | `netDailyPace` 对 refund 取负，并抽“类型→符号”唯一映射供 Cashflow/Scenario/Timeline 共用。 |
| C-22 | R4-5 日均节奏掩盖集中付款风险 | 仍存在（部分缓解） | `ProfileAndTimeline.swift:52`/`:75`（历史均值均摊到每天）；`:58-72` 周期义务已按真实到期日展开（较审计时已有改善），但用固定 `intervalDays`、不筛状态 | 分“确定性事件（真实到期日）+ 统计日节奏”两层；月度义务用日历规则生成，已知大额不并入日均。 |
| C-23 | R4-6 现金流时间线金额无统一溢出防护 | 仍存在 | `ProfileAndTimeline.swift:51`/`:75-79`（`balance += Int64(netDaily.rounded())` 等裸运算）；`ScenarioEngine.swift:59-62`（Double→Int64）；`Money.swift:52-67` 仅 `MoneyCalculator.add` 有 checked | 建 `MoneyArithmetic.checkedAdd/checkedMultiply`，引擎溢出返回结构化失败而非截断/回落。 |
| C-24 | R5-1 FinancialState 外层版本与账户余额版本不一致 | 仍存在 | `FinancialStateEngine.swift:94`（`initialState(ledgerVersion: 0)`）；`:79`（`apply` 用 `state.ledgerVersion` 写 AccountBalance）；`:101`（外层才用入参版本） | replay 结束后把 balances 的 `ledgerVersion` 统一置为入参版本（或 apply 内直接用事件版本），并加“重放后所有 AccountBalance.ledgerVersion == state.ledgerVersion”测试。 |
| C-25 | R5-2 FinancialStateEngine 整数溢出/边界 | 仍存在 | `FinancialStateEngine.swift:79`（`existing.minorUnits + delta`，delta 为取负结果）；无 `addingReportingOverflow` | 用 checked 加减；溢出抛新增 `FinancialStateError.overflow`，不得返回部分更新的状态。 |
| C-26 | R5-3 BalanceSheet 缺失余额静默回退期初余额 | 仍存在 | `BalanceSheet.swift:69`（`balances[account.id]?.minorUnits ?? account.initialBalanceMinor`） | 返回 `(sheet, completeness)`；缺失余额的账户不计入净值，并在 UI/Ask 标注“余额不完整”。 |
| C-27 | R5-4 BalanceSheet 把负余额计入流动性资产 | 仍存在 | `BalanceSheet.swift:90`（`liquid += balance` 在 `balance >= 0` 分支之外） | 流动性只累加非负余额，透支单列冲减；`liquidityDays` 同步加完整性标记。 |
| C-28 | R6-1 `correct(.reverse)` 冲销关系写在 COMMIT 之后 | 已修（工作区未提交，12:1x） | `LedgerStore+Ports.swift:1651-1690`（关系链移入事务）+`:1686` 新增 `assertCorrectionInvariants`；git HEAD 版 `:1676-1706` 仍存在 | 提交该修改，并补“关系插入失败→整体回滚”的故障注入测试。 |
| C-29 | R6-2 `amend()` 在事务内 await | 已修（工作区未提交） | `LedgerStore+Ports.swift:1782-1800`（`fetchAccounts` 等读取全部提到 `BEGIN IMMEDIATE` 之前），事务内改走 `fetchTransactionLocked` | 提交并补“并发两次编辑同一交易”测试，验证只产生一个替代交易。 |
| C-30 | R6-3 更正幂等键依赖秒级时间 | 已修（工作区未提交） | `LedgerStore+Ports.swift:1920-1937`（`amendIdempotencyKey` 由内容指纹生成）＋`:1879` 写 `transaction_operations`＋`:1938` `assertSameAmendment` | 提交并补“同秒两次不同编辑不撞键 / 隔秒重试回同一笔”测试。 |
| C-31 | R6-4 余额校准非原子，可能基于过期余额 | 仍存在 | `RecordPipeline.swift:116-147`（先 `FinancialStateEngine.replay(ledgerVersion: 0)` 读余额，再单独 `ledger.record`）；`:132` `expectedMinor - current.minorUnits` 无溢出保护；且 `:125-128` 传入全量 `fetchEvents()` 却只给 `[account]`，多账户账本会先撞 `unknownAccount` | 把校准下沉到 LedgerStore：事务内锁内读余额+算差额+写 adjustment+推进版本（或按版本做 CAS 重试）。 |
| C-32 | R6-5 恢复允许部分事件失败仍算成功 | 仍存在 | `LedgerStore+Ports.swift:1424-1429`（事件 catch 后只 append inconsistencies 并继续，随后 COMMIT 返回报告） | 默认整批回滚；确有坏记录时显式返回 `.partial` 状态，且 UI 不得说“恢复完成”。 |
| C-33 | R6-6 恢复后不推进账本版本 | 仍存在 | `LedgerStore+Ports.swift:1297-1462` 无任何 `current_version` 更新；`YuzhangApp.swift:2619-2627` 恢复后只 `refresh()` | 恢复成功末尾 `advanceLedgerVersionLocked()`（或换 generation）并清 Widget 快照。 |
| C-34 | R7-1 CSV 账户解析只匹配名称，不匹配币种/类型 | 仍存在 | `LedgerStore.swift:151-156`（`first(where: { $0.name == name })` 忽略 type/currency）；`LedgerImporter.swift:271-276`（同样只按名）；`:205` 账户列表是静态快照（新账户不会回填，导致 `accountsCreated` 虚高；因 `ensureAccount` 会重查库，不会重复建账户） | `ensureAccount/resolveAccount` 匹配 `(normalizedName, currency, type)`；多候选时返回歧义让该行失败，不要静默取第一个；本次导入维护动态账户索引。 |
| C-35 | R7-2 CSV 金额对所有币种固定 ×100 | 仍存在 | `LedgerImporter.swift:152`（`let scaled = amount * 100`）；`Money.swift:14-21` `CurrencyCode` 无最小单位表，且已声明 `.usd/.jpy/.eur` | 建 `MoneyNormalizer.currencyScale`（JPY=1、CNY/USD/EUR=100、KWD=1000），导入/展示/备份/FX 统一走它。 |
| C-36 | R7-3 `int64Value` 溢出保护不完整 | 仍存在 | `LedgerImporter.swift:148-153`（只校验舍入前的 `scaled`，未校验舍入后的终值；`.int64Value` 未做范围验证） | 舍入后再用 Decimal 精确比较一次范围，失败报 `ImportError`，不得截断/归零。 |
| C-37 | R8-1 转账模型只支持同币种 | 误报·不适用 | `EconomicEventFactory.swift:72-80` 对 `dest.currency != effectAmount.currency` 明确抛 `currencyMismatchWithAccount`；`RecordPipeline.swift:560-579` 只支持单边 `effectAmount` | 审计给的另一条验收（“明确拒绝”）已满足，不存在“静默按同币种入账”。跨币种转账属功能缺口（P1）；要做需双边 effectAmount + 换汇快照。 |
| C-38 | R8-2 EconomicEventFactory 未建立完整事件不变量 | 仍存在 | `EconomicEventFactory.swift:47-95` 只做金额/币种/转账目标等基础校验；全仓无 `EconomicEventValidator`（grep 无匹配） | 在 Domain 增 `EconomicEventValidator`：按类型校验效应条数、账户关系、退款/作废语义；恢复/迁移时全量跑。 |
| C-39 | R8-3 退款与原支出缺乏强制关联 | 仍存在 | 只有报销场景的 `LedgerStore+Ports.swift:385-420` `linkReimbursement`；无 `RefundAllocation`/退款→原支出关系（grep 无） | 增退款分配关系（表或 `transaction_relations` 新类型），分析层按分配冲减；未匹配退款保留为未分配，不强行抵某个分类。 |
| C-40 | R8-5 作废/冲销关系/财务效应无终局一致性校验 | 仍存在 | 全仓无 `LedgerIntegrityChecker`；`FinancialStateEngine.swift:91-99` 只依赖 `isVoided`；恢复路径 `LedgerStore+Ports.swift:1424-1429` 允许事件缺失 | 实现 `LedgerIntegrityChecker`（交易↔事件↔效应↔关系↔版本），在恢复、迁移、Release 门禁调用；P0 修复后以它做回归断言。 |
| C-41 | R9-1 坏事件被跳过后仍生成看似正常的余额 | 仍存在 | `LedgerStore.swift:263-318`（`fetchEvents` 跳过坏行并 `recordSkips` 计数）；`FinancialStateEngine.swift:89-102`（replay 只接收成功事件，完整性不进结论层） | 把 `IntegrityReport` 传入 replay/结论层；有跳过时余额只能标“部分/不可用”，禁止发布确定结论。 |
| C-42 | R9-2 坏效应被跳过后事件仍保留 | 仍存在 | `LedgerStore.swift:296-311`（effect 解析失败 `continue`，但事件照常 append，`effectsByEvent[...] ?? []`，可能出现 0 效应/少边事件） | 效应解析失败时整条事件隔离（或标 partial），不得进入 replay；补“坏效应→事件不可用”测试。 |
| C-43 | R9-3 未知事件类型静默转成 `.adjustment` | 仍存在 | `LedgerStore.swift:311`（`EconomicEventType(rawValue:) ?? .adjustment`）；`EconomicEventFactory.swift:39` 同款兜底 | 未知类型进 `IntegrityReport` 并隔离事件；写侧用显式 switch，禁止 default 兜底。 |
| C-44 | R9-4 `fetchEvents()` 完整性计数只存在于当前实例（审计自评 P1） | 仍存在 | `LedgerStore.swift:38`（`private var integrity = IntegrityReport()`）、`:55-62` 实例内累计，新实例即归零 | 落库或每次读取返回结构化完整性；Release/设置页门禁读持久值，而不是实例计数。 |
| C-45 | R9-5 `replay()` 收不到完整性信息 | 仍存在 | `FinancialStateEngine.swift:89-102`（签名只有 accounts/events/version） | replay 返回 `(state, completeness)` 或接受 `IntegrityReport`；SafeToSpend/Decision/Ask 消费该状态。 |
| C-46 | R10-2 economic_events/effects 外键不足以保证账本完整 | 仍存在 | `Migrations.swift:71-89`（`transaction_id` 仅普通索引；无“每事件≥1效应”约束；event_type/effects 与交易语义无约束）；无 checker | 先落 `LedgerIntegrityChecker` 并在迁移后/恢复后跑（依赖 C-40）；事件基数语义定稿前不要贸然加 UNIQUE(transaction_id)。 |
| C-47 | R10-3 迁移 19 去掉 `transactions.type` 枚举约束 | 仍存在 | `Migrations.swift:329-355`（`type TEXT NOT NULL` 无 CHECK）；更危险的是读侧 `LedgerStore.swift:513` 把未知 type 静默 `?? .expense` | 读侧改严格解析（未知→IntegrityReport 跳过），或加阶段校验；若坚持无 CHECK，至少补 Schema 触发器/应用侧统一校验并测试。 |
| C-48 | R10-4 迁移原子性不能替代完整性检查（审计自评 P1，“若带病继续写入才升 P0”） | 误报·不适用 | `Migrations.swift:234-247`（applyStep 失败 throw）、`:257-278`（rebuild 失败回滚 + `PRAGMA foreign_key_check`）；`LedgerStore.swift:105-114` 打开失败抛 `LedgerOpenFailure`，不会带病写入 | P0 前提不成立；若要满足审计，加“迁移后语义校验”（复用 C-40 的 checker）即可。 |
| C-49 | R11-1 `correct(.reverse)` 关系写在提交后（与 C-28 同源） | 已修（工作区未提交） | 同 C-28：`LedgerStore+Ports.swift:1651-1690`、`:1686` | 同 C-28。 |
| C-50 | R11-2 `amend()` 事务内 await（与 C-29 同源） | 已修（工作区未提交） | 同 C-29：`LedgerStore+Ports.swift:1782-1800` | 同 C-29。 |
| C-51 | R11-3 版本递增未校验元数据行/溢出 | 仍存在（部分修复） | 已修部分：`LedgerStore.swift:350-360`（`db.changes == 1` 校验，record/correct/amend 均改用）；未修：无 `Int64.max` 溢出保护；`currentLedgerVersion:240-242` 仍 `?? 0`（元数据缺失伪装成版本 0） | `advanceLedgerVersionLocked` 增加上限拒绝（或 SQL `CHECK`）；`currentLedgerVersion` 缺失行时抛 invariantViolation，不得返回 0。 |
| C-52 | R11-4 幂等键未定义“是否同一业务请求” | 已修（工作区未提交） | `LedgerStore.swift:183-188`（命中键后 `assertSameRequest`）＋`:367-383`（同键不同内容抛 `idempotencyConflict`） | 提交并补测试：同键同内容→原交易；同键不同金额→冲突；两笔真实相同消费（不同键）→分别入账。 |
| C-53 | R11-5 写入后缺少不变量验证 | 已修（工作区未提交） | `LedgerStore.swift:224-228`（记录版本后调 `assertRecordInvariants`）＋`:389-430`（交易/事件/效应/版本成套校验） | 提交并补故障注入测试（交易已写但事件/版本失败→全部回滚）。 |

## 小结

**统计**：共 53 条 P0。**仍存在 44 条**（其中 C-51 为部分修复）；**已修 7 条**（C-28/C-29/C-30/C-49/C-50/C-52/C-53，全部依赖 12:16–12:19 并发协作者引入的**未提交**修改，git HEAD 上仍存在，且未编译/未测试）；**误报·不适用 2 条**（C-37 跨币种转账已明确拒绝；C-48 审计自评 P1 且“带病写入”前提不成立）。另有 6 条同源重复（C-15/16/17 重复 C-08/09/11，C-18/19/20 重复 C-07/09/10，C-49/50 重复 C-28/29），已在上表注明，统计仍按条目计。

**最该先修的 2 条**：

1. **C-02（`refresh()` 失败即空账本/版本 0）**：这是所有结论的入口。一次读取失败会把交易、账户、版本全部变成空/0，随后仍照常构建快照、首页和 Widget，等于用“零余额 + 空账本”生成一份看起来完整的财务结论；下游 SafeTo-Spend、Decision、Ask、Siri 全部被污染，且用户与日志都难以发现。修它是“数据可信”的底线，且只需改一处入口 + 保留上一份成功快照。
2. **C-08（Safe-to-Spend 把未知义务按 0 处理）**：这是每天都在发生的偏差，不是边缘故障。Builder 在“没识别到周期义务”时传 nil，`compute()` 按 0 参与公式并降级为 `.approximate`，于是最需要保守的用户（还没录入房租/还款/保险的人）反而拿到偏高的“可放心花”，且只标一个“约”字。它与 C-07（硬门不控制 feasible）叠加时，会同时污染首页数字和“买得起”的判定。

> 附带提醒：C-07/C-18（硬门不控制 verdict）与 C-12（Ask 绕过证据门禁）紧随其后——它们不制造错误的底层数字，但会把“算出来有风险”改写成“可行/确定”，风险等级同样高。
