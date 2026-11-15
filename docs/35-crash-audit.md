# 35 · 崩溃专项：根因诊断与加固（2026-11-15）

> 背景：用户反馈「App 经常崩溃」。本文件记录**能查到的真实证据**、修掉的缺陷、
> 仍待真机日志确认的部分，以及本轮加上的回归网。

## 一、能查到的真实崩溃证据

本机 `~/Library/Logs/DiagnosticReports/` 里有 **4 条 `.ips`（2026-11-09，bug_type 309）**，
全部来自**测试宿主进程（xctest）**，没有一条 `com.yuzhang.app` 的 App 崩溃报告：

| 时间 | exception | 关键栈帧 | 触发 |
| --- | --- | --- | --- |
| 16:46 | `EXC_BREAKPOINT / SIGTRAP`（Trace/BPT trap: 5） | `Swift runtime failure: arithmetic overflow` ← `CashflowEngine.cashflow`（FinancialEngines.swift:98） | 溢出探针 |
| 17:06–17:11 | 同上 | `arithmetic overflow` ← `LedgerAnalytics.savingsCurve`（LedgerAnalytics.swift:234） | 溢出安全测试 |

这 4 条都早于对应修复（`62f5312`、`28dfbda`），之后 6 天无同类崩溃。

**但审计发现同一类缺陷仍有 30+ 处残留**（下面 §三）。也就是说：
真实崩溃报告证明的是"这类 trap 会崩"，而不是"只剩那一处"。

## 二、结论：最可能的崩溃源（按概率）

1. **Int64 金额算术 trap**（`EXC_BREAKPOINT`）：`reduce(0,+)`、`+`/`-` 裸运算、
   `Int64(Double)`（NaN/∞/越界即 trap，不是抛错）、`abs(sum-total)`（差溢出 + `abs(Int64.min)`）、
   `Double(Int64.max)` 当边界的**假护栏**（它实际是 2^63）。
   可达性已坐实：CSV 导入用 `NSDecimalNumber.int64Value`（饱和接受巨额行）、
   OCR/模型输出同样不受信。
2. **`Dictionary(uniqueKeysWithValues:)` 重复键**（`Fatal error: Duplicate values for key`）：
   `categories.name` 在 schema 里**没有 UNIQUE 约束**（只有应用层去重），
   App 用小票拆行时以分类名为键 → 库里一旦有同名分类就崩。
3. **`DateInterval(start:end:)` 非法区间**（end < start 直接 trap）：时钟回拨/注入时钟可达。
4. **`precondition` 在云端脱敏组件**：正则编译失败 → 每次云端调用崩。
5. SwiftUI `ForEach` 重复 id、OOM（大数据量整图入内存）——需真机日志才能定论。

## 三、本轮修掉的（崩溃加固）

| 位置 | 问题 | 修法 |
| --- | --- | --- |
| `Shared/SafeInt64` | 缺 Double→Int64 安全转换与差幅 | 新增 `converting`（nil）、`convertingSaturating`（钳制）、`differenceMagnitude`（安全 `|a-b|`） |
| `Domain/CategorySplit` | `reduce(0,+)`、`abs(sum-total)`、`residual`/`gap` 裸算（3 处双 trap） | 全部改安全实现（Domain 新增对 Shared 的依赖，复用唯一口径） |
| `Domain/Beneficiary` | `attributedMinor` reduce、未归属与按标签累计裸 `+` | 安全饱和 |
| `Finance/FinancialEngines` | 5 处 `Int64(Double.rounded())`、predict 分位索引上限 | 安全转换 + 索引钳制 |
| `Finance/BudgetSuggestionEngine` | 4 处（reduce/+、Double→Int64） | 安全实现 |
| `Finance/ScenarioEngine` | `toMinor` 假护栏（2^63 会漏） | 统一走 `SafeInt64` |
| `Finance/DebtEngine` | `principal+interest`、提前还款分支 3 处转换/减法 | 安全实现（实测原版在极端本金下 trap） |
| `Finance/ProfileAndTimeline` | `Int64(clamping: Int64(x.rounded()))` 假护栏 | 安全转换 |
| `Finance/DecisionEngine` | `balance -= Int64(dailyPace.rounded())` 一行两 trap | 安全转换+饱和减 |
| `Finance/ProactiveNudgeEngine` | `DateInterval` 构造在守卫之前；`Int(percent.rounded())` 可 trap | 先守卫再构造；安全转换 |
| `Finance/RecurringAndBrief`、`InsightFacts` | `Int64(Double.rounded())` | 安全转换 |
| `App/YuzhangApp` | `Dictionary(uniqueKeysWithValues:)` 用分类名（重复即崩）；订阅月费转换 | `uniquingKeysWith` 保留首个；安全转换 |
| `AI/CloudScrubber` | `precondition(compileVerified)` → 整 App 不可用 | 改 **fail closed**：`scrub` 返回 `String?`，不可用时拒绝出网（新增 `LLMGatewayError.sanitizationUnavailable`） |
| `Tests/LargeLedgerMemoryTests` | `after &- baseline` 在常驻下降时**回绕成 17 PB** → 误报 | 有符号差 + 只守量级上界 |

## 四、回归网

新增 `Tests/YuzhangFinanceTests/CrashHardeningTests.swift`（11 条）：
用"极端但合法"的输入穿过每一个曾崩过的 API——拆分一致性/尾差、受益归因、
现金流决策路径、债务摊销与提前还款、情景推演、预测、主动洞察（时钟回拨）、
洞察事实包、Double→Int64 三件套。**断言只要求"不 trap"，不给引擎强行规定业务结论。**

## 五、仍需真机日志确认（无法在本机证明）

用户侧"经常崩溃"的具体形态需要真机崩溃报告：
**iPhone 设置 → 隐私与安全性 → 分析与改进 → 分析数据 → `yuzhang-*.ips`**（或 Xcode Organizer /
TestFlight 崩溃页）。重点看 `exception type`：
- `EXC_BREAKPOINT` → 本轮修的算术 trap 类；
- `EXC_BAD_ACCESS` → 并发/内存，另查；
- `EXC_RESOURCE / jetsam` → OOM（`refresh()` 全量载入、小票整图入内存）。

拿到 `.ips` 后按栈帧直接定位，比盲猜快一个数量级。
