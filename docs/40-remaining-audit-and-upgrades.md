# 40 · 剩余审计项与升级项（2026-11-17 复查）

> 用户要求「再检查一遍，审计项和升级项还有哪些没做」。
> 本文按当前**代码与测试**逐项核实（不抄旧文档的状态快照），分成：
> A 阻塞（需外部资源/账号/你拍板）· B 代码可做（审计项）· C 升级项（产品/工程）。
> 旧文档里的过时状态已在 docs/38 更新；docs/33 的"可做项清零"是 v2.0 口径，不适用 PRD v3。

## 〇、本轮复查顺手修掉的真缺陷

| 位置 | 问题 | 修法 |
| --- | --- | --- |
| `FinancialImprovementEngine` | 净资产差为 `Int64.min` 时 `abs(delta)` 会 **trap**（S6 新增代码，属 docs/35 同类残留） | 负向饱和差走安全幅值；补回归测试 `testExtremeNetWorthDeltaDoesNotTrap` |

其余新引擎（S1–S6）复查：无 `Int64(Double)`、无 `reduce(0,+)`、无
`Dictionary(uniqueKeysWithValues:)`；`SubscriptionCancellation` 的 `abs(x - y)` 在金额恒正
前提下不会触达 `Int64.min`（已有上限校验）。

## A. 阻塞项（我做不了，需要你/外部资源）

| # | 项 | 证据/影响 |
| --- | --- | --- |
| A1 | **Apple Developer Program 未登录** → TestFlight/App Store/沙盒购买/推送/CloudKit 全链路不可验证 | docs/11 探明无证书/团队；docs/23 上传报 `exportArchive Failed to Use Accounts` |
| A2 | **IAP 商品未创建 + 价格未最终拍板** | 代码有 StoreKit 2 骨架 + `FeatureGate`；ASC 建商品、沙盒测试者、定价（docs/21 建议 ¥38/年+¥88 买断，现文档 ¥68 年）未落地 |
| A3 | **App Store 提审动作**：隐私标签勾选、截图、分类/年龄分级、审核备注 | 材料已备（docs/22/docs/29），实际勾选与提交需账号 |
| A4 | **ICP/App 备案、算法备案评估、商标** | docs/19：需主体资质/专业意见 |
| A5 | **中继服务（Route A relay）未部署** | docs/30-route-a-relay：需机器 + 境外实测或境内备案 |
| A6 | **真机崩溃日志 `yuzhang-*.ips`** | docs/35 §五：本机只有测试宿主 `.ips`；真机形态无法证明 |
| A7 | **真实用户数据**：V7 升档阈值标定、首次记录时长（Time to First Record）、留存 | 引擎/埋点待真实数据 |
| A8 | **真机走查**：docs/24（语音 8 句、3 张真票、冷启动、断网、Siri、通知、小组件、手感） | 模拟器无法替代 |
| A9 | PCC 在中国区不可用（外部限制） | 三层回落在（规则→端侧 FM→云端），不影响可用性 |

## B. 代码可做但未做（审计项）

| # | 项 | 现状与风险 | 建议 |
| --- | --- | --- | --- |
| B1 | **恢复备份与代理数据/事件队列不一致** | `restoreBackup` 清 `agent_runs/tool_results/import_batches`，但**不清** `action_envelopes / action_audit / domain_events / subscription_cancellations / goals / memory_items`。恢复后：旧信封指向已不存在的交易（执行会失败/卡片点进去空）、旧 pending 事件会被消费、订阅验证记录可能指向旧账本 | 恢复事务里按"账本世代"清理/过期代理数据；补测试 |
| B2 | **事件消费未做按 kind 的 handler 注册表** | 当前所有 kind 都走"重新评估候选 + 订阅验证"（docs/39 边界） | 引入 `DomainEventHandler` 注册表；kind 已留扩展点 |
| B3 | **后台任务不排空事件队列** | `BackgroundRefresh.runOnce` 只做云端洞察；事件只在启动/回前台/refresh 后排空 | 后台成功路径里调用一次 `drainDomainEvents()`（需 App 侧接线） |
| B4 | **UI 自动化覆盖缺口** | 10 条 UI 测试只覆盖：记账闭环、Ask 建议问题、画像页、走查截图、可访问性 dump。**无**：决策卡批准/不做/撤销、订阅验证闭环、Me 审计/信任/教育、Ask 键盘输入、通知深链、StoreKit 购买 UI | 补 3–5 条 UI 测试（决策卡、Me 审计、教育已读） |
| B5 | **CI 不跑 UI/E2E/产物断言** | `.github/workflows/ci.yml` 只有 `swift test` + App 编译；UI 测试、StoreKit E2E、`gate.sh` 的产物/Release 断言都不在 CI | 加 macOS job：`scripts/gate.sh`；UI/E2E 作为 nightly |
| B6 | **迁移 032 的存量库升级路径缺端到端测试** | 现有测试建最新 schema + 迁移重试；无"v31 有数据 → v32"的落库升级验证 | 用一个 v31 fixture 跑迁移并断言事件表可用 |
| B7 | **性能审计未覆盖新引擎** | `FinancialDataQuality.duplicateSuspectCount` 每次 refresh 全量扫描交易；Me 新增成长/信任/教育计算 | 10 万笔基准加一条；超阈值采样/增量 |
| B8 | **无障碍审计** | 新 Section（成长/信任/教育）未走查 VoiceOver/动态字体/对比度；现有 dump 只证明可遍历 | 真机 VoiceOver 走查 + `accessibilityLabel` 补全 |
| B9 | **并发审计（`@unchecked Sendable`）** | S6 为接事件运行时给 `AppModel` 加了 `@unchecked Sendable`；严格并发编译已过，但这是承诺 | 审计所有跨 actor 访问；尽量改成 `@MainActor` 约束而非 unchecked |
| B10 | **App 内"编辑交易分类/账户/时间"** | 详情页可编辑（`TransactionDetailSheet`），但账本页改分类仍走"删除重记"路径（docs/10 旧项，需产品确认是否补） | 若确认：账本页内联改分类 |
| B11 | **Ask 键盘焦点/回答不渲染（iOS 27 模拟器）** | 已用 `XCTSkip` 标注，不伪装通过 | 真机验证；若真机复现再修 |
| B12 | **文档一致性**：docs/38 采纳矩阵已过时 | 矩阵仍写 IA 未决/教育未做/事件总线未做 | 本轮已更新为 ✅ + 指向本文 |

## C. 升级项（产品/工程，非 bug）

| # | 项 | 说明 | 依赖 |
| --- | --- | --- | --- |
| C1 | **PRD v3 S4 余项** | ①账单议价话术包（生成议价方案/话术，只做"准备"不代打）②换汇成本归因（跨境消费/换汇的手续费与汇率成本可见）③订阅清理"准备到一键"的操作指引（现在只有清单+决策卡，没有"怎么取消/跳转系统订阅"） | 代码可做（C1 不需外部） |
| C2 | **V7 自适应授权升档接线** | `AutonomyPolicy.observe/correct` 引擎在，但 App 未把真实接受/纠正事件喂进去；阈值未标定 | 真实数据 + 代码 |
| C3 | **V8 外部执行**（订阅取消 API/账单谈判） | PRD v3 S5/P3，需合规与责任主体 | 战略决策 |
| C4 | **V9 iCloud 同步/家庭共享** | 需 entitlement 与产品决策 | 账号/决定 |
| C5 | **锁屏/交互式小组件 + App Groups** | widget 扩展已有（systemSmall/Medium）；App Groups 未启用 → 走"打开 App 同步"降级；锁屏 family 未实现 | 开发者账号 + App Groups |
| C6 | **自学习自动化接线** | `.learning = auto` 仍要用户点"采纳"（docs/26 明确留待回测数据） | 代码 + 数据 |
| C7 | **端侧适配器训练**（v2.0 护城河） | 用匿名记账语料专精中文口语 | Apple 能力 + 语料/时间 |
| C8 | **GRDB 替换评估** | 工程债，封装接口已隔离 | 团队扩张后再定 |
| C9 | **定价再校准** | 国内 ¥68 vs 建议 ¥38/年+¥88 买断；海外 $59.9–79 | 你拍板 |
| C10 | **iPad 支持** | v1.0 刻意排除（`TARGETED_DEVICE_FAMILY=1`，避免 iPad 强制缩放）；要做需四方向+分栏 | 产品决策 |
| C11 | **本地化/无障碍产品化** | 仅简体中文；动态字体走 YZTypography 但未全量走查 | 代码 + 设计 |
| C12 | **信用账户/负债语义**（v1.2 余额口径升级） | 当前单账户余额 + 净资产；信用额度/账单周期语义未做 | 代码（需设计确认） |

## 建议执行顺序（无外部依赖优先）

1. **B1 恢复语义**（数据一致性风险最高，纯代码）
2. **B3 后台排空事件 + B6 迁移 032 存量库测试**（S6 收尾）
3. **B5 CI 跑 `gate.sh`**（防回归，纯配置）+ **B4 补 3 条 UI 测试**（决策卡/Me 审计/教育）
4. **C1 PRD v3 S4 余项**（议价话术包 / 换汇成本归因 / 取消指引）
5. **B7/B8/B9** 性能/无障碍/并发审计（可与 C1 并行）
6. **C2 V7 升档** 需真实数据；A 组各项需你推进账号/备案/决定
