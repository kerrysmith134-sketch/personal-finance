# 审计核实报告 A（行号 229226–233743）

> 只读核实。未修改任何源码/测试/脚本，未运行 `swift build` / `swift test` / `xcodebuild`。

## 核查基准与说明

- **审计文件**：`/Users/kerry/Downloads/ChatGPT_PRD与AI产品评估_20261027-1207.md`（只读），本报告覆盖 `sed -n '229226,233743p'`，即 7 轮：财务计算内核 / 账本底层三风险 / 现金流时间轴与溢出 / Ledger Kernel 写入事务 / 备份恢复与导入 / 删除冲销编辑与余额校准 / App 编排层。
- **边界**：行 233743 是「App 编排层」轮的结尾；行 233744 起是「AI 识别、确认入账与自学习」轮，**不在本报告范围**（与 B 报告的 B-01～B-03 衔接，B 已覆盖，避免重复）。
- **代码基准**：`HEAD = c5ef446`（2026-10-25），但**工作区存在并行进行的未提交改动**。核查时点 `2026-10-27 12:28`，`git status` 显示 4 个 M 文件：
  `Sources/YuzhangData/LedgerStore+Ports.swift`(md5 `a44fc286…`)、`LedgerStore.swift`(`38734f9d…`)、`SQLiteDatabase.swift`(`136741b6…`)、`Sources/YuzhangDomain/LedgerCommand.swift`(`ad97fa70…`)。
  本报告在 `12:22:40` 的源码快照上逐条核对；`12:28` 复核 md5 未变。核查收尾时（`12:32`）该组文件又被并行修改了两处：`LedgerStore+Ports.swift` 删掉 amend 幂等键里的 reimbursement 字段、`LedgerStore.swift` 两个 `private` 改 `internal`——均在 1929 行之后或仅访问级别，**不影响本报告所引行号（Ports 引用均 <1929）与结论**。若后续继续修改，请以最终提交代码复跑“仍存在”项。
- 因此：**A-11 / A-19 / A-20 的「已修」仅指工作区未提交改动**（修复内容为 `correct()` 冲销关系入事务、"事务内不 await" 与 amend 内容幂等键）；HEAD 版本仍是旧代码，回退即复现。其余文件 HEAD 与工作区一致，行号可直接对应。
- **状态定义**：`已修`＝当前代码已消除该缺陷；`仍存在`＝当前代码仍具备该缺陷结构/可复现；`误报/不适用`＝代码事实与审计描述不符。括号内为对该状态的限定。
- **去重**：A-11 ≡ A-20（审计两轮重复提同一 amend 缺陷）；A-09 ≡ A-23（两轮重复提同一 `refresh()` 缺陷）。另与 B 的报告有重叠：A-01↔B-17、A-02↔B-16/B-19、A-03↔B-18、A-04↔B-13、A-05↔B-15、A-07↔B-21、A-10↔B-22、A-17↔B-11/B-12，终稿请按 Lead 口径合并。

## P0 逐条核实（25 条）

| # | 审计条目（缩写） | 状态 | 证据（file:line） | 最小修复建议 |
|---|---|---|---|---|
| A-01 | DecisionEngine 硬约束失败仍可能建议购买 | 仍存在（结构属实，但**审计给的触发机制不成立**；实际风险窗口 ≤15 个最小货币单位（minor units，即 ¥0.15），建议降级 P1） | `Sources/YuzhangFinance/Intelligence/DecisionEngine.swift:173`（buyable 已扣 buffer+obligations+routinePace）、`:183-190`（cashPath 不接收 obligations）、`:212`（算 hardGate）、`:219-227`（`if buyable >= 0` 直接给 `.feasible`，未消费 hardGate）；`App/YuzhangApp/YuzhangApp.swift:4277-4282` 只把 blocked 显示成红字 | 「现在买」的 verdict 改由 `hardGate.blocked` 派生；`cashPath` 增加义务事件；`cashPath` 的逐日取整与 `routinePace = round(pace×30)` 统一。注：因为 buyable 比路径更严，`buyable≥0 ⇒ 路径最低点 ≥ buffer+obligations−15`，审计所说「义务不进路径导致 buyable≥0 而硬门失败」方向相反，只在 ≤15 分舍入窗口可达。 |
| A-02 | 三引擎未用完整账本重放的当前余额（期初+本月净流） | 仍存在 | `Sources/YuzhangFinance/Intelligence/FinancialEngines.swift:639-642`、`DecisionEngine.swift:131-140`、`ScenarioEngine.swift:44-53`；对照内核 `Sources/YuzhangFinance/FinancialStateEngine.swift:88-102`（当前仅被 `RecordPipeline` 的校准消费，见 A-14；首页/决策/Scenario 均未消费） | 三个引擎改为消费 `FinancialStateEngine.replay` 的 cash/bank/eWallet 余额（并在数据层出一个 snapshot 同时给 accounts+events），删除各自 `initialBalanceMinor + MTD flow`。校准（adjustment）被 CashflowEngine 忽略，现状下校准也不会纠正该数字。 |
| A-03 | 多引擎直接把不同币种账户余额相加 | 仍存在（潜在：UI 目前只建 CNY 账户，需备份恢复/未来多币种才触发） | `FinancialEngines.swift:639-641`、`DecisionEngine.swift:131-133`、`ScenarioEngine.swift:44-46`（均无 `currency`/`status` 过滤；同文件 `CashflowEngine` 的 flow 却按 currency 过滤）；对比 `Sources/YuzhangProduct/TransactionListBuilder.swift:124-134` 已按 CNY 过滤 | 汇总前 `filter { $0.currency == currency && $0.status == .active }`；缺 FX 时返回"估算不完整"，不要给出看似精确的数。 |
| A-04 | Safe-to-Spend「精确值」判定过乐观（非空≠可靠、缺失当 0） | 仍存在 | `FinancialEngines.swift:244-268`：`:259` `safe(v)=v ?? 0`、`:267` `present.count == values.count → .exact`；展示侧 `App.swift:1889-1893` 把 `.exact` 直出为「¥X（精确）」 | 输入升级为带来源/确认状态的类型（`known/estimated/confirmedZero/unavailable`）；只有"义务已确认、缓冲已设置"才允许 `.exact`，否则最多 `.approximate` 或 `insufficientData`。 |
| A-05 | 周期义务把已逾期项目算进未来 30 天 | 仍存在 | `FinancialEngines.swift:654-661`：`:655` `days = nextExpectedAt - reference`，`:656` `if days <= 30`（无 `days >= 0`），且 `days + intervalDays <= 30` 会重复加一次 | 循环加 `days >= 0` 守卫；逾期未支付义务单独状态，不并入未来 30 天。 |
| A-06 | SQLite 查询错误被当成"没有数据"/部分结果 | 仍存在 | `Sources/YuzhangData/SQLiteDatabase.swift:48`（`guard step == SQLITE_ROW else { return nil }`，DONE 与错误同路）、`:113-127`（`while step == ROW`，末次返回码未保存，直接 `return result`） | `switch sqlite3_step`：`SQLITE_ROW`→解码、`SQLITE_DONE`→nil/完整返回、其余→`throw DatabaseError.executionFailed`；`rows()` 记录末次 step，非 `DONE` 抛错。 |
| A-07 | 退款超过当期支出时净额信息被 `max(0,…)` 截断 | 仍存在（口径未分层，属设计取舍） | `FinancialEngines.swift:70`（refund 冲减）、`:75`（`CashflowSummary(expenseMinor: max(0, expense))`）；`Sources/YuzhangFinance/Intelligence/BalanceSheet.swift:194,200`；`TransactionListBuilder.swift:124-134` | `CashflowSummary` 增 `refundMinor` 与"净支出可为负"的字段；展示层再做非负裁剪；退款↔原消费关系目前只有报销冲抵（`LedgerStore+Ports.swift:386-421`），一般退款未要求关联。 |
| A-08 | `wipeAllData()` 把版本归零、无账本世代身份 | 仍存在（设计风险；尚未找到已证实的跨清空版本混淆） | `Sources/YuzhangData/LedgerStore+Ports.swift` 的 `wipeAllData()`（`12:32` 行号 `:2229`，其中 `:2251` `current_version = 0`，无 generation/ledgerID）；清空已覆盖小票图片/Spotlight/Widget：`App/YuzhangApp/YuzhangApp.swift:851-876`；证据链本身带时间戳：`Sources/YuzhangFinance/Intelligence/AnswerEvidence.swift:72` | 增 `ledger_generation` 列，wipe 时自增；证据/快照 ID 纳入 generation（`ledgerID+generation+version`）。属数据身份设计项，非当前可复现错误。 |
| A-09 | `refresh()` 读取失败被静默转成空账本、版本回退 0 | 仍存在 | `App/YuzhangApp/YuzhangApp.swift:1582-1592`：`:1584-1587` 四次 `(try? …) ?? []`、`:1589` `currentLedgerVersion() ?? 0`，随后 `:1591-1592` 继续算智能快照与首页 | 用 throwing 读取 + `DataLoadState`（loading/loaded/partial/failed）；失败保留上次成功快照并标 stale，禁止用空数组/版本 0 继续算。 |
| A-10 | FinancialStateEngine 增量余额无溢出检查 | 仍存在 | `Sources/YuzhangFinance/FinancialStateEngine.swift:76`（`-effect.amount.minorUnits` 取负）、`:79`（`existing.minorUnits + delta`）；对照 `Sources/YuzhangDomain/Money.swift:49-63`（`addingReportingOverflow` 已在 `MoneyCalculator.add` 使用但未被复用） | 改用 `addingReportingOverflow` / `subtractingReportingOverflow`，溢出抛 `FinancialStateError.arithmeticOverflow`（需新增 case）；同时纳入 A-21。 |
| A-11 | 数据库事务内部出现 `await`（amend 纠正流程） | 已修（仅工作区） | `LedgerStore+Ports.swift:1775-1819`：`:1787` `fetchTransaction`、`:1793` `fetchAccounts` 全部移到 `BEGIN IMMEDIATE`(`:1819`) 之前；事务内改用 `fetchTransactionLocked`(`:1822`) | 残余：账户/目的账户状态仍是事务外预读值，可在事务内用同步 SELECT 复核（低风险）。 |
| A-12 | `ledgerVersion` 递增范围不完整（元数据变更不使分析失效） | 仍存在 | `LedgerStore+Ports.swift` 的 `updateTransactionMetadata:337-355`、`setReimbursement:359-374`、`setBeneficiary:738-753`、`renameAccount:330-335`、`setDefaultAccount:316-328`、`deleteCategory:284-313` 均未推进版本；缓存键确实只用版本：`App/YuzhangApp/Screens.swift:859`、`:1693` | 建版本影响矩阵：账本事实版本 + 按域 `analysisInputVersion`；至少分类/报销/归属/账户元数据变更要能让对应缓存失效。 |
| A-13 | 自然语言记账幂等键用固定 120s 时间桶 | 仍存在（设计取舍，注释已承认） | `Sources/YuzhangFinance/NL/RecordPipeline.swift:601-610`：`:604` `bucket = Int(ts/120)` | 第一层改用提交时生成的稳定 `submissionID/operationID` 做键；同文本重复提交只做"疑似重复"提示，不静默吞。 |
| A-14 | 余额校准只重放单个账户 + 差额溢出 | 仍存在（比审计更重：多账户用户校准会**直接抛错**） | `RecordPipeline.swift:116-140`：`:125` 读全量 events，`:127` `replay(accounts: [account], …)`；`FinancialStateEngine.swift:63-67` 遇其它账户 effect 抛 `unknownAccount`；`:132` `expectedMinor - current.minorUnits`、`:138` `abs(delta)` 未检查 | `replay` 传**全部** accounts（或数据层原子 command 内算余额）；差额用 `subtractingReportingOverflow`，负值 magnitude 单独计算。 |
| A-15 | 备份恢复写入账本却不递增账本版本 | 仍存在 | `LedgerStore+Ports.swift:1297-1464`（`restoreBackup`）：`BEGIN IMMEDIATE:1306` → 各类插入 → `COMMIT:1441`，全事务内**没有** `current_version` 更新 | 恢复确有新增数据时在事务内调用 `advanceLedgerVersionLocked()`；回滚即回滚版本；`RestoreReport` 返回 `resultingLedgerVersion`；无变化不递增。 |
| A-16 | 恢复流程事务内部有多个 `await` | 仍存在 | `LedgerStore+Ports.swift:1306-1441` 事务内：`:1313` `ensureBeneficiaryTag`、`:1348/1351` `findCategory/createCategory`、`:1364/1367` `findMerchant/upsertMerchant`、`:1439` `restorePersonalization` | 事务外完成"名字→本机 ID"映射与创建，事务内只做同步写入 + 外键复核（同一修法已在 A-11 的 amend 上落地，可复用）。 |
| A-17 | 恢复容忍事件写失败后仍提交，且自检只看入参 | 仍存在 | `LedgerStore+Ports.swift:1417-1435`（事件插入 `catch` 只 append `inconsistencies`，随后 `:1441 COMMIT`）；`:1448-1455` 自检集合仍来自入参 `accounts/transactions`，未查 DB 中"已存在交易但缺事件" | 核心事件失败→整批回滚；若保留部分恢复，必须返回 `partial` 且 UI 不显示"恢复完成"；自检改为从 DB 读回集合并逐笔校验有效事件。 |
| A-18 | 备份导出重试耗尽仍生成文件 | 仍存在 | `App/YuzhangApp/YuzhangApp.swift:3049-3074`：`:3062` `if before == after \|\| attempt >= 3 { break }`，`:3065` 只做引用完整性校验（`LedgerExporter.swift:130-150`），`:3072` 继续出文件；`personalization` 在 `:3081` 于快照外另读 | 第 3 次仍 `before != after` 时明确失败（不给文件）；或数据层提供只读一致性快照；个人化数据纳入同一快照/版本。 |
| A-19 | 冲销拆成两个事务（关系链在 COMMIT 后写） | 已修（仅工作区） | `LedgerStore+Ports.swift:1651-1675`：冲销关系 INSERT 进事务(`:1663`)，版本推进 `:1673`，提交前断言 `:1674`（状态/事件作废/关系数/版本），`COMMIT:1675`；且冲销前状态改为事务内 `fetchTransactionLocked` 复核 | 无（残余：审计建议的稳定 `operationID` 幂等仍属于 A-13 类问题，未做）。 |
| A-20 | `amend()` 事务内 `await fetchAccounts()`（R6 重复提出，同 A-11） | 已修（仅工作区） | 同 A-11：`LedgerStore+Ports.swift:1784-1819`（await 在 BEGIN 前） | 同 A-11 残余。 |
| A-21 | 余额校准差额 `expected - current` / `abs(delta)` 溢出 | 仍存在（与 A-14 同函数的两处算术） | `RecordPipeline.swift:132`、`:138`；`FinancialStateError` 无算术错误 case：`FinancialStateEngine.swift:33-36` | `subtractingReportingOverflow` + 安全的负值取 magnitude；溢出明确抛错，不得静默截断。 |
| A-22 | 交易元数据变更没有统一版本失效机制（R6 重复 A-12 的写方法清单） | 仍存在 | 同 A-12 的 6 个写方法（`LedgerStore+Ports.swift:284-374,699-753`）+ 缓存键 `Screens.swift:859,1693` | 同 A-12。 |
| A-23 | `refresh()` 把读取失败当空数据（R7 重复 A-09） | 仍存在 | `App/YuzhangApp/YuzhangApp.swift:1582-1592` | 同 A-09。 |
| A-24 | `refresh()` 多次独立读取、无统一快照边界 | 仍存在 | `App/YuzhangApp/YuzhangApp.swift:1584-1590`（accounts/transactions/categories/tags/version 各自一次 actor hop）；全仓无 `LedgerReadSnapshot` 类型 | 数据层提供"单连接读事务/一致性快照"接口，一次返回 accounts+transactions+categories+tags+version；禁止把多个 fetch 包成一个 struct 当快照。 |
| A-25 | `FinancialAPI.confirm()` 吞掉归属写入错误 | 仍存在 | `Sources/YuzhangProduct/FinancialAPI.swift:131-142`：`:135`、`:138` 两处 `try?`，失败仍返回交易（注释明确"吞掉错误让记账本身不受影响"） | 返回结构化 `RecordOutcome`（`ledgerCommit: committed` + `enrichment: applied/failed/notRequested`）；失败提示"账已记下，归属未保存"并提供只重试归属的入口。 |

## 小结

### 状态统计

- **已修 3 条**：A-11、A-19、A-20 —— **仅存在于工作区未提交改动**，HEAD（c5ef446）仍是旧代码，回退即复现；提交前需补测试。
- **仍存在 22 条**：其余全部。去掉 A-11≡A-20、A-09≡A-23 两组重复后，**独立问题 23 条**。
- **误报/不适用 0 条**：审计引用的代码片段与当前代码基本一一对应；但有 1 条**机制描述有误**（A-01，见下），2 条**当前实际不可触发**（A-03 需多币种账户；A-08 属设计风险）。

### 按严重度排序的前 5 条

1. **A-02** 当前余额用「期初余额 + 本月净流」：跨月后**首卡数字系统性偏差**（上月收入/支出全部丢失）；校准（adjustment）也不进 Safe-to-Spend，数字只会越漂越远。三引擎（首页/Safe-to-Spend、Decision、Scenario）全部受影响。
2. **A-14**（含 A-21）余额校准：只要用户有第二个账户或有转账，`replay(accounts: [account], events: 全量)` 必抛 `unknownAccount` → **校准功能对多账户用户完全不可用**；同时差额/abs 无溢出保护。
3. **A-25** `confirm()` 吞归属错误：用户在确认卡上明确选的「归属」可能**静默丢失**且调用方拿到成功——直接违背"用户选定的事实不可被重新猜测"的承诺。
4. **A-09 / A-23** `refresh()` 读取失败→空账本 + 版本回退 0：一次数据库瞬断即可把整机财务状态伪装成"新空账"，并据此继续算智能与首页。
5. **A-15** `restoreBackup()` 不递增 `ledgerVersion`：恢复后账本内容变了但版本没变，所有以版本为键的缓存/快照/Widget 继续沿用旧版本判定。

### 最该先修的 2 条

1. **A-02（当前余额统一走重放）** —— 理由：它是首页首卡（产品最核心数字）的输入，跨月必现、无处可躲；修法收敛（一个 `FinancialStateEngine.replay` 产出余额快照，三个引擎都改成消费它），能一次性消灭 A-03 的币种口径分叉土壤与 A-14 的账户范围问题的一半。风险低、收益最大。
2. **A-14（余额校准完整账户重放 + 溢出）** —— 理由：这是当前**唯一会让用户直接看到失败**的 P0（多账户用户校准必抛错），且现有 `BalanceCalibrationTests` 只测单账户、正好漏掉该场景；修法只需改 `calibrateBalance` 的 accounts 入参与 delta 算术，可用现有回放/校准测试矩阵立即验证。

> 若无并发修复冲突，建议紧接着做 **A-06（SQLite 终止状态）→ A-09/A-23（refresh 状态机）→ A-15（恢复版本）**：这三项是其它"看起来正常、其实数据不可信"问题的共同底层。

### 不确定 / 需要运行才能确认的地方（如实标注）

- **A-01 的实际可达性**：我用算术推导得"硬门失败而 verdict=feasible"只可能由 `round(30×pace)` 与 `30×round(pace)` 的 ≤15 分舍入差造成（需义务=0 且余量在 1~14 个最小货币单位之间），未构造用例运行验证；审计所述"义务未进 cashPath 导致硬门失败"在方向上不成立（buyable 已扣义务，比路径更严）。真正的用户可见问题是**展示的"最低现金路径/仍在线之上"不含周期义务**。
- **A-06**：未做 SQLITE_BUSY/IO 故障注入；结论基于接口没有区分 `SQLITE_DONE` 与错误码。`busy_timeout=5000` + actor 串行会把概率压低，但接口层缺陷确定。
- **A-03**：当前 App 建账户路径只写 `currency: .cny`（`App.swift:873,2969`），我未找到通过 UI 产生外币账户的路径；结论按"代码结构存在 + 需恢复/未来功能才触发"标注。
- **A-08**：未找到已发生的跨清空版本混淆（证据链 snapshotID 还带时间戳），按设计风险而非可复现 bug 计。
- **A-11/A-19/A-20「已修」**只在工作区成立且未编译/未测试；最终以提交后的代码与测试为准。

### 旁注（针对工作区未提交改动，非审计矩阵条目）

1. **疑似编译阻塞**：未提交改动在 `Sources/YuzhangDomain/LedgerCommand.swift:45` 新增 `LedgerError.invariantViolation(String)`，但 `Sources/YuzhangProduct/FinancialAPI.swift:199-225` 的 `switch ledgerError` 是**无 default 的穷尽 switch**，尚未处理该 case。按 Swift 对跨模块 public enum 的穷尽性要求，这大概率会编译失败（我未运行编译，故标为"疑似"，建议 Lead 跑一次构建确认并补错误文案）。
2. 未提交改动把 `UPDATE ledger_metadata … + 1` 收敛为 `advanceLedgerVersionLocked()` 并校验 affected==1，这是正确的方向；但 **A-15（restore）与 A-12/A-22（元数据写入）仍绕过该唯一递增点**，建议后续都走它。
3. 工作区改动新增的 `assertSameRequest/assertAmendInvariants` 属"提交前不变量"测试化，与审计 A-13/A-19 相关但**不消除** A-13 的时间桶语义（同文本两次独立提交仍会撞键）。
