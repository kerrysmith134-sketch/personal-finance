# 复核报告 A：`audit-verify-a.md` 中「仍存在」22 条的当前状态

> 只读复核。未修改任何源码/测试/脚本（本文件除外），未运行 `swift build` / `swift test` / `xcodebuild`。

## 复核基准

- **代码基准**：`HEAD = 8d4c351`（"P1-4：Agent 检查点落盘…；P1-5：跨引擎一致性证明 + 防复发门禁"）。
  复核开始时 `git status --porcelain` 为空（与任务说明一致）；过程中出现的并行未提交改动见下一条。
- **范围**：`docs/reviews/audit-verify-a.md` 中状态为「仍存在」的 **22 条**（A-11/A-19/A-20 当时已标"已修（仅工作区）"，不在本次范围）。
- **方法**：不采信报告里的行号，按**符号名 / 字符串 / 结构**（`grep -n` + 逐段读文件）在当前代码里重新定位；
  只有当前代码确实按建议改掉、且缺陷不再可达时才判「已修」。不以"存在相关测试"推定已修。
- **并行改动提示（重要）**：复核开始时工作区是干净的；复核过程中**另一个会话在同一工作区开始改 C-08**，
  期间 `git status` 变为 3 个 M：`Sources/YuzhangFinance/Intelligence/FinancialEngines.swift`、
  `Tests/YuzhangFinanceTests/SafeToSpendCompletenessTests.swift`、
  `Tests/YuzhangProductTests/CrossEngineConsistencyTests.swift`（均未提交，不是本报告改的）。
  因此本报告的行号**一律以 `HEAD 8d4c351` 为准**（`git show HEAD:<path>` 取行号）；
  其中 `FinancialEngines.swift` 的未提交改动会在 HEAD 行号上产生 +20～+32 行偏移，
  A-04 的"缺失当 0"一半会被那次 C-08 改动修掉（义务未知 → `insufficientData`），
  但"非空≠可靠 → 仍给 exact"未变，故 A-04 在 HEAD 上仍判「仍存在」。

## 统计

| 状态 | 数量 | 编号 |
| --- | --- | --- |
| **已修** | **9** | A-01、A-02、A-06、A-09、A-10、A-14、A-15、A-21、A-23 |
| **仍存在** | **13** | A-03、A-04、A-05、A-07、A-08、A-12、A-13、A-16、A-17、A-18、A-22、A-24、A-25 |
| **不适用/误报** | **0** | — |

（A-09 ≡ A-23、A-12 ≡ A-22 是同一问题的两次提出，按要求仍按原条目各占一行，未合并计数。）

## 逐条结果

| 编号 | 原问题 | 当前状态 | 证据（当前 file:line） | 说明 |
| --- | --- | --- | --- | --- |
| A-01 | DecisionEngine 硬约束失败仍可能建议购买 | **已修** | `Sources/YuzhangFinance/Intelligence/DecisionEngine.swift:250-251`（`hardBlocked` 参与分支）、`:223-240`（O2/O3 检查进 `hardGate`）、`:290-292`（硬门失败时 headline 说明原因）；`Sources/YuzhangFinance/Intelligence/DecisionObjectives.swift:69-79` | 「现在买」的 `.feasible` 已收敛到 `if buyable >= 0, !hardBlocked` 分支；硬门失败一律走 else、verdict `.infeasible`。审计指出的"硬门失败却 feasible"不再可达。**残余（不属本条）**：`cashPath` 仍不接收义务事件（`:211-218`），`routinePace = round(pace×30)`（`:197`）与逐日 `round(price)`（`:374`）仍有 ≤15 分差。 |
| A-02 | 三引擎未用完整账本重放的当前余额（期初+本月净流） | **已修** | `Sources/YuzhangFinance/FinancialSnapshot.swift:79-105`（余额唯一来源 = `FinancialStateEngine.replay`）、`Sources/YuzhangFinance/Intelligence/FinancialEngines.swift:669-670`（可用现金只取 `snapshot?.cashTotalMinor`，无快照即 `.unknown`）、`DecisionEngine.swift:110-113,165`、`ScenarioEngine.swift:38-44,50`、`App/YuzhangApp/YuzhangApp.swift:1964-1968`（首页/Siri 传 `snapshot:`）、`:3625-3626`、`:3638` | 审计点名的三个引擎（Safe-to-Spend / Decision / Scenario）已改为消费快照现金；`SourceHygieneTests.testDerivedEnginesConsumeFinancialSnapshot`（`Tests/YuzhangFinanceTests/SourceHygieneTests.swift:545`）把 App 调用点钉住。**残余**：`CashFlowTimelineEngine`（`ProfileAndTimeline.swift:41-44`，调用点 `App.swift:1743`）仍是"期初+本月净流"——是第 4 个引擎，不属本条证据列表。 |
| A-03 | 多引擎把不同币种账户余额直接相加 | **仍存在** | `Sources/YuzhangFinance/Intelligence/ProfileAndTimeline.swift:41-44`（cash/bank/eWallet 无 `currency`/`status` 过滤，`balance = cashLike + flow.netMinor`）、调用点 `App/YuzhangApp/YuzhangApp.swift:1743-1746`（30 天现金流轨迹，用户可见）、`ScenarioEngine.swift:47-48`（旧口径回退，快照缺失时仍会出数）、`DecisionEngine.swift:156-158`（旧口径回退） | 快照路径确实按 `currency == .cny && status == .active` 过滤了（`FinancialSnapshot.swift:94-98`），但**现金流时间轴**这条用户可见链路仍把外币账户期初余额加进人民币余额；两个引擎的旧口径回退同样无过滤，且情景路径在 `trustSnapshot == nil` 时不会拒绝给数（没有 completeness 门）。多币种账户仍只能来自恢复/未来功能，故属"潜在"。 |
| A-04 | Safe-to-Spend「精确值」判定过乐观（非空≠可靠、缺失当 0） | **仍存在** | `Sources/YuzhangFinance/Intelligence/FinancialEngines.swift:263`（`values.compactMap`）、`:291`（`present.count == values.count → .exact`）、`:682-687`（义务 = 周期 `medianAmountMinor`）、`:699-700`（风险调整 = 当月日均外推） | 新增的完整性门只把 degraded/unknown 压成 `approximate`；**"六项非 nil 就给 exact"的判定本身没变**：中位额估算出的义务、按日均外推的风险都被当作确定值。审计建议的六项来源分级（`known/estimated/confirmedZero/unavailable`）在 HEAD 上不存在；并行改动新增的 `InputAvailability.known/.unknown` 只覆盖"义务"一项，不是来源分级。 |
| A-05 | 周期义务把已逾期项目算进未来 30 天 | **仍存在** | `Sources/YuzhangFinance/Intelligence/FinancialEngines.swift:682-688`：`:683` `days = nextExpectedAt - reference`、`:684` `if days <= 30`（无 `days >= 0`）、`:687` `days + intervalDays <= 30` 再加一次 | 逾期未付的周期项（`days < 0`）仍被计入"未来 30 天义务"，且同一期内二次扣费仍会重复计入。 |
| A-06 | SQLite 查询错误被当成"没有数据"/部分结果 | **已修** | `Sources/YuzhangData/SQLiteDatabase.swift:51-60`（`switch sqlite3_step`：ROW 解码 / DONE→nil / 其余抛 `executionFailed`）、`:142-144`（`rows` 保存末次 step，非 DONE 抛错） | `SQLITE_DONE` 与错误码已分流；`rows` 不再把部分结果当完整结果返回。 |
| A-07 | 退款超过当期支出时净额信息被 `max(0,…)` 截断 | **仍存在**（口径未分层，设计取舍） | `Sources/YuzhangFinance/Intelligence/FinancialEngines.swift:70`（refund 冲减）、`:75`（`expenseMinor: max(0, expense)`）、`Sources/YuzhangFinance/Intelligence/BalanceSheet.swift:200`（`netExpense = max(0, expense)`）、`Sources/YuzhangProduct/TransactionListBuilder.swift:124-134` | `CashflowSummary` 仍只有 income/expense/net，**没有 `refundMinor` 字段**；"当月退款 > 支出"的净额信息在引擎层即被裁掉，展示层无从还原。 |
| A-08 | `wipeAllData()` 把版本归零、无账本世代身份 | **仍存在**（设计风险） | `Sources/YuzhangData/LedgerStore+Ports.swift:2393-2427`（`wipeAllData`），其中 `:2415` `UPDATE ledger_metadata SET current_version = 0`；全库 grep 无 `ledger_generation`/`ledgerID` | 清空后版本仍直接归 0，快照/证据 ID 不带世代身份。仍未找到可复现的跨清空版本混淆，保持"设计风险"定性。 |
| A-09 | `refresh()` 读取失败被静默转成空账本、版本回退 0 | **已修** | `App/YuzhangApp/YuzhangApp.swift:1629-1633`（四类数据 + version 全部 `try await`）、`:1634-1638`（catch → `refreshState = .failed` + 明确提示 + `return`，保留上次成功数据） | 不再 `(try?) ?? []` / `version ?? 0`；失败路径不会继续算首页、结论与 Widget。 |
| A-10 | FinancialStateEngine 增量余额无溢出检查 | **已修** | `Sources/YuzhangFinance/FinancialStateEngine.swift:78-88`（`addingReportingOverflow` → 抛 `FinancialStateError.amountOverflow(accountID:)`，`:37`） | 溢出改为失败而非回绕。**残余**：`:78` 的 `-effect.amount.minorUnits` 仍未用 `subtractingReportingOverflow`，金额恒正时不可达。 |
| A-12 | `ledgerVersion` 递增范围不完整（元数据变更不使分析失效） | **仍存在** | `Sources/YuzhangData/LedgerStore+Ports.swift:284-313`(deleteCategory)、`:316-327`(setDefaultAccount)、`:330-335`(renameAccount)、`:337-357`(updateTransactionMetadata)、`:359-377`(setReimbursement) —— 五个写方法内均无 `advanceLedgerVersionLocked()`；缓存键仍只用版本：`App/YuzhangApp/Screens.swift:859`、`:1693` | 只有 `setBeneficiary`（`:857-876`，`db.changes > 0` 才推进）与报销冲抵（`:448`）补上了版本推进。改分类名、改报销状态、删分类、换默认账户后，以版本为键的缓存/Widget 不会失效。审计建议的"版本影响矩阵 / 按域 analysisInputVersion"未出现。 |
| A-13 | 自然语言记账幂等键用固定 120s 时间桶 | **仍存在**（设计取舍，注释已承认） | `Sources/YuzhangFinance/NL/RecordPipeline.swift:622-627`：`:623` `idempotencyWindow = 120`、`:626` `bucket = Int(ts / 120)`、`:627` 键 = `rawInput|bucket` | 仍是"文本 + 时间桶"；审计建议的提交时 `submissionID/operationID` 未引入，同一句话在两个桶内仍是两笔（无"疑似重复"提示）。 |
| A-14 | 余额校准只重放单个账户 | **已修** | `Sources/YuzhangFinance/NL/RecordPipeline.swift:128-132`（`fetchAccounts()` 全量传入 `replay`） | 多账户 / 有转账的用户不再抛 `unknownAccount`；同处还把幂等键改为内容决定（`:146-149`）。 |
| A-15 | 备份恢复写入账本却不递增账本版本 | **已修** | `Sources/YuzhangData/LedgerStore+Ports.swift:1578-1586`（事务内 `insertedTotal > 0 || personalizationRestored > 0` → `advanceLedgerVersionLocked()`，回填 `resultingLedgerVersion`/`advancedLedgerVersion`；无新增不推进） | 版本推进位于 `COMMIT`（`:1587`）之前，失败整笔回滚即版本回滚；"重复导入不推进"的单调性也保住了。 |
| A-16 | 恢复流程事务内部有多个 `await` | **仍存在** | `Sources/YuzhangData/LedgerStore+Ports.swift:1439`(BEGIN IMMEDIATE) 与 `:1587`(COMMIT) 之间仍有：`:1446` `ensureBeneficiaryTag`、`:1481/:1484` `findCategory`/`createCategory`、`:1497/:1500` `findMerchant`/`upsertMerchant`、`:1572` `restorePersonalization` | A-11 在 `amend()` 上已把 await 移到事务前（`:1930-1933` 注释 + `:1965` BEGIN），`restoreBackup` 没做同样处理：写事务期间 actor 让出，同一 SQLite 连接上的其它写调用会落进未提交事务，同时写锁被跨 actor 跳转长时间占用。 |
| A-17 | 恢复容忍事件写失败后仍提交，且自检只看入参 | **仍存在** | `Sources/YuzhangData/LedgerStore+Ports.swift:1550-1566`（事件插入失败仅 `report.inconsistencies.append`）、`:1587` COMMIT、`:1594-1605`（自检的 `accountIDs`/`transactionIDs` 仍由**入参** `accounts`/`transactions` 构造，未从 DB 读回） | 交易行已提交但事件未写 → 该笔永远不参与余额重放（余额偏、且无任何后续修复）；自检不覆盖"库里有交易但缺事件"。UI 会附一句"有 N 处不一致已跳过"（`App.swift:2707,2712`），但仍以"恢复完成：新增 N 条"开头。审计建议的"整批回滚 / 返回 partial 且不显示恢复完成"未做。 |
| A-18 | 备份导出重试耗尽仍生成文件 | **仍存在** | `App/YuzhangApp/YuzhangApp.swift:3145`（`if before == after \|\| attempt >= 3 { break }` 之后照常出文件）、`:3148-3153`（`validateBackup` 只查引用完整性，`Sources/YuzhangFinance/LedgerExporter.swift:130-150`）、`:3164`（`personalization: try? await store.personalizationPayload()` 在抓取循环之外另读，且失败静默为 nil） | 第 3 次仍然 `before != after` 时不会拒绝产文件；`validateBackup` 只能碰巧抓到"事件指向缺失交易"这类撕裂，抓不到账户/分类/个人化数据的版本撕裂；个人化数据读失败会被当成"没有个人化数据"，备份看起来完整。 |
| A-21 | 余额校准差额 `expected - current` / `abs(delta)` 溢出 | **已修** | `Sources/YuzhangFinance/NL/RecordPipeline.swift:136-141`（`subtractingReportingOverflow` → `LedgerError.amountOverflow`、`delta.magnitude` 取模、上界校验）；错误 case：`Sources/YuzhangDomain/LedgerCommand.swift:48` | 不再直接相减、不再 `abs()`（Int64.min 会 trap）；溢出明确失败而非截断。 |
| A-22 | 交易元数据变更没有统一版本失效机制（R6 重复 A-12） | **仍存在** | 同 A-12：`LedgerStore+Ports.swift:284-313,316-327,330-335,337-357,359-377` 五个写方法无版本推进；缓存键 `App/YuzhangApp/Screens.swift:859`、`:1693` | 与 A-12 同一问题的重复提出，同样未修；未见按域失效矩阵。 |
| A-23 | `refresh()` 把读取失败当空数据（R7 重复 A-09） | **已修** | `App/YuzhangApp/YuzhangApp.swift:1629-1638` | 同 A-09。 |
| A-24 | `refresh()` 多次独立读取、无统一快照边界 | **仍存在** | `App/YuzhangApp/YuzhangApp.swift:1629-1633`（accounts/transactions/categories/tags/version 五次独立 actor 调用），随后 `:1653-1654` 再单独读 events + `integrityReport()`；`Sources/YuzhangDomain/Ports.swift` 只有逐个 `fetch*`，全库无 `LedgerReadSnapshot`/读事务接口 | 版本**最后**读：若期间有写入，会拿到"比内容更新的版本号"，以版本为键的缓存/Widget 会把旧内容当新版本；快照构建用的 `accounts` 与 `events` 也可能来自不同版本。 |
| A-25 | `FinancialAPI.confirm()` 吞掉归属写入错误 | **仍存在**（API 层已修，两个 UI 入口仍丢） | 已修部分：`Sources/YuzhangProduct/FinancialAPI.swift:122-188`（`ConfirmOutcome.enrichment = notRequested/applied/failed`，两处 `try?` 已改为 `catch` 回报；`App.swift:3212-3225` 的 `record()` 消费并提示）。**仍丢的部分**：`App/YuzhangApp/YuzhangApp.swift:3324-3334`（`confirmPendingDraft`）与 `:3404-3411`（`confirmAll`）仍调 `api.confirm(...)` 只取 `.transaction`，而这两处正是传入用户手选 `.assign(chosen)` 归属的入口 | 归属写入失败时，账照记、`enrichment == .failed` 被丢弃，用户与调用方都看到"成功"——审计所述"用户选定的事实被静默丢弃"在**主确认队列**仍成立。修法很小：这两个入口改用 `confirmDetailed` 并对 `.failed` 提示。 |

## 范围外但顺手确认（A-11 / A-19 / A-20：当时仅工作区"已修"）

现在已在 HEAD 里，且核对无误：

- **A-19（冲销关系链入事务）**：`LedgerStore+Ports.swift:1755` BEGIN → `:1797-1817` 关系链在事务内插入 → `:1819` 版本推进 → `:1821` COMMIT，状态用事务内 `fetchTransactionLocked` 复核。
- **A-11 / A-20（`amend()` 事务内不 await）**：`:1930-1933` 注释 + `:1933/:1949` 事务前读完原记录与账户，`:1965` 才 BEGIN；`:2051` 版本推进、`:2061` COMMIT。

## 最该修的前 3 条（"仍存在"里）

1. **A-25** —— `App.swift:3324-3334` / `:3404-3411`：用户在手选归属后写失败，主确认队列仍静默成功。
   改法：两处改调 `confirmDetailed`，`enrichment == .failed` 时给提示。**1 处改动、直接兑现"用户选定的事实不可被重新猜测"。**
2. **A-17** —— `LedgerStore+Ports.swift:1550-1566, 1587`：恢复时事件写失败仍 COMMIT，交易进了账本却永远不进余额；
   自检（`:1594-1605`）只看入参。改法：交易/事件同生共死，或返回 `partial` 且文案不以"恢复完成"开头；自检改为从 DB 读回。
3. **A-12 / A-22** —— `LedgerStore+Ports.swift:284-377` 五个元数据写方法不推进 `ledgerVersion`，缓存键只有版本
   （`Screens.swift:859,1693`）。改法：内容有变化即走 `advanceLedgerVersionLocked()`（`db.changes > 0`），
   与 `setBeneficiary` / 冲抵 / 恢复保持同一规则。

> 次优先：**A-24**（refresh 无原子读边界，版本可能比内容新）与 **A-16**（restore 事务内 await）是同一处数据层的两个"看起来正常、其实不可信"入口；
> **A-18** 与 **A-17** 是备份/恢复的一对镜像缺陷，建议同批处理。
