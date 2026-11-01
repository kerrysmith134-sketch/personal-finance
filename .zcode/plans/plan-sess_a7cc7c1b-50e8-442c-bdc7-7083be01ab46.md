# 多币种 + 汇率换算 + 单笔汇率校正

## Context

用户需要在国外消费：记外币账（JPY/USD/EUR…），且**信用卡账单里的实际汇率（含货币转换费）常与中间价不同**，需要能校正。

调查结论（探索已完成）：**账本真值语义已闭环**（`Transaction.amount` 保留原币种 + `effectAmount` 按账户币种 + 写入时快照 `fxRate` + 重放校验 `EconomicEventFactory.swift:62-69`），但有四处缺口：

1. **统计口径残缺**：`CashflowEngine`/`SpendingEngine`/`LedgerAnalytics`/`ForecastEngine` 全部按 `t.amount.currency == currency` 过滤——外币交易被**整体排除**而非折算（`FinancialEngines.swift:75,119`、`LedgerAnalytics.swift:59`）。记一笔"12000 日元"（CNY 账户）后余额动了，但这笔支出从所有消费报表里消失。
2. **fxRate 只在审计链字符串**：`LedgerStore.swift:295-298` 把 `"ok fx=0.052 USD→CNY"` 写进 `audit_events.result`，transactions 表无 fx_rate/effect_amount 一等列（`001_initial.sql:32-48`）——统计层拿不到快照汇率。
3. **JPY/KRW/KWD 两套 minor unit 约定并存**：NL 解析路径无条件 ×100（`ChineseRuleParser.swift:550`，"12000 日元"→1,200,000 minor），CSV 导入按 `minorUnitScale`（`LedgerImporter.swift:149-156`，"1000 日元"→1,000 minor）——同一笔钱两条路径差 100 倍，且各自有测试锁死。
4. **无币种选择器、无"原币+折算"双显、确认卡硬编码 ¥**（`YZMoney.format(minor:)` 不接币种）。

用户已拍板：①外币**全部折算进统计**；②范围=记账主路径+单笔汇率校正（账单文件导入留下一轮）；③校正形态=**单笔交易改入账金额**；④折算用**写入时快照汇率**（与账本效应金额完全一致，不引入第二个真相）。

## 工作单元（按序，每单元 TDD + 门禁绿 + commit/push）

### U1 精度统一：NL 路径按 minorUnitScale（TDD）
- `ChineseRuleParser.swift:550` 的无条件 `value *= 100` 改为按币种 scale 换算（复用 `LedgerImporter.swift:149-156` 的同一口径：`for _ in 0..<scale { scaled *= 10 }`）。
- 更新锁定 ×100 约定的测试（`TDDRounds2.swift:43-55`、`RecordPipelineTests.swift:99-122`）：JPY 12000 → 12,000 minor（不再 1,200,000）；新增 KWD（3 位小数）边界测试。
- 同步修正过时文档：`docs/02-domain-ledger.md:28`、`RecordPipeline.swift:706`、`Money.swift:24-26` 的"统一 ×100 / JPY v1 同样 ×100"注释改为指向 minorUnitScale。

### U2 Schema：fx_rate/effect_amount 一等列（迁移 019）
- `Sources/YuzhangData/Migrations.swift` 加 `migration019FxSnapshot`：`ALTER TABLE transactions ADD COLUMN fx_rate REAL`、`ADD COLUMN effect_amount_minor INTEGER`、`ADD COLUMN effect_currency_code TEXT`（SQLite 加列不重建表，与 015/017 同模式）。
- `LedgerStore.confirm` 写入路径（`RecordPipeline.swift:475-528` → `LedgerStore.record`）把 `resolveEffect` 产出的 rate/amount/currency 落列；审计链字符串保留（双写，不动既有审计）。
- `LedgerStore.transaction(from:)`（`LedgerStore.swift:686-724`）读回三列（旧库行为 nil → 统计层回落"排除"口径，不崩）。
- 测试：迁移升级用例（老库带数据升 019，外币交易读回带 fx）+ `ImportCurrencyTests` 风格的 round-trip。

### U3 统计折算：引擎消费快照汇率（TDD，本单最大的一块）
- `Transaction` 增加便捷只读属性 `effectAmountMinor: Int64?` / `effectCurrency: CurrencyCode?`（从新列读，nil = 旧库无快照）。
- `FinancialEngines.swift` 抽一个共享口径函数：
  ```swift
  /// 一笔交易对"本位币统计"的贡献额（分）：同币种原额；外币用写入时快照汇率折算；无快照 → nil（排除）。
  static func settledMinor(for t: Transaction, base: CurrencyCode) -> Int64?
  ```
- `CashflowEngine.cashflow`/`SpendingEngine.byCategory`/`compareWithBaseline`/`contribution`、`LedgerAnalytics` 六函数、`ForecastEngine`、`SpendingPace`、`SavingsEngine.summary`、`NetWorthHistory` 的同币种过滤改为"同币种原额 OR 折算"（逐引擎替换 `t.amount.currency == currency` 守卫为 `settledMinor != nil`，金额取折算值）。
- 外币账户余额（`FinancialSnapshot.cashTotalMinor`）暂仍只算 CNY 账户——多币种净值是 V10 全球线卖点，本轮不做（`BalanceSheet.swift:87` 现状保留）。
- 测试：新增 `MultiCurrencyStatsTests`——记 JPY 12000（快照 0.052）后：本月支出含 ¥624、分类榜出现该笔、储蓄率分子正确；无快照的旧外币行仍被排除（不崩）；同币种路径零回归（全量门禁）。

### U4 记账主路径：币种选择 + 双显 + 确认卡
- **输入层**：`RecordInputView`（`RecordViews.swift:100`）收尾处加币种胶囊（默认账户币种，点开菜单选 JPY/USD/EUR/HKD/GBP/KRW——取 `Knowledge.swift:283-287` 已支持的六种+ CNY）；选中币种注入 `TransactionExtraction.currency`（解析器已产 currency 候选时以解析为准，选择器为兜底/覆盖）。
- **确认卡**（`YuzhangApp.swift:5971` 附近）：金额显示改为带币种的 `MoneyText.format(minor:currencyCode:)`（`YuzhangShared.swift:156` 已有）；外币时第二行显示「≈ ¥624（汇率 0.052，写入时快照）」——折算值来自 confirm 前的 FX 预查（`CachedFXProvider` 已有 prime 机制）。
- **列表/分析页**：`TransactionListBuilder` 已显示 ISO 前缀（保持）；消费报表经 U3 自动包含折算后，无需改 UI。
- 测试：确认卡双显快照测试（`ConfirmEnrichmentTests` 风格）+ 解析器币种优先级（说"12000 日元"选 JPY 而非默认 CNY）。

### U5 单笔汇率校正（信用卡实际汇率）
- **数据**：`Transaction` 新增 `fxManualOverride: Bool`（是否用户改过）；改金额入口复用既有 amend 链路（`store.correct`，`YuzhangApp.swift:3238`）——校正=改 `effect_amount_minor`，不动原币金额与 fx_rate 快照（审计链如实记录两套数字：银行入账 vs 中间价折算）。
- **UI**：交易详情 sheet（`TransactionDetailSheet`）外币交易显示三行——原币金额 / 按快照汇率折算 / **「银行实际入账 ¥633（含 1.5% 费用）？」可点改**；改后该笔在统计里用校正后的 effect 金额（fxManualOverride 标记进详情展示"已校正"徽标）。
- 校正只影响该笔的 effect 列与统计，不改全局汇率偏好（用户已选单笔形态）。
- 测试：校正后统计口径变化（`MultiCurrencyStatsTests` 扩展）+ 幂等（同一笔改两次）+ 撤销（改回快照值时 override 清除）。

### U6 汇率来源可靠性补强（顺手）
- `CachedFXProvider`（`FXService.swift:10-53`）当前 12h TTL；海外消费场景一天内汇率波动可忽略，保持。
- frankfurter.app 不含小币种（VND/THB 等）——`resolveEffect` 现有 Fail Closed（无汇率拒绝入账 + 明确文案 `fxRateUnavailable`）已正确，补一条测试：无汇率币种入账报错文案含双边币种（`RecordFlow.swift:325` 已有，锚定）。

## 验证
- 每单元 `swift test` 全量绿（现 1,833 为基数新增）+ `gate.sh` 产物断言过。
- U3 后：模拟器记「午饭 1200 日元」→ 账本页列表显示 "JPY 1,200"、首页本月支出含折算额、分析页分类榜出现该笔。
- U5 后：交易详情点「银行实际入账」改 ¥633 → 首页/分析页统计随之变化，详情显示"已校正"。
- 真机安装走 `YZ_SKIP_WIDGET=1 ./scripts/run-device.sh`（装后还原 project.yml + xcodegen）。
- 铁律自检：INV-01（原币+快照汇率+校正后 effect 三者都是事实，审计链可回溯）；INV-02（折算不产生新真值，只消费写入时快照）；旧库外币行无快照 → 统计排除而非编数（Fail Closed）；跨币种转账仍不支持（显式拒绝，不在本轮范围）。
