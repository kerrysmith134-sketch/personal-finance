# 39 · 常驻事件运行时 + 财务教育（S6，2026-11-17）

> 对应 ChatGPT《重构语账定位》§四「Event-driven Intelligence / Event System 支持幂等和恢复」
> 与 §3.6「Financial Education」。两项都由用户点名（"做 4 和 5"）。

## 一、事件队列 + 常驻运行时（4）

### 问题
此前评估是"写入后立刻 `refresh()`"的内存动作：进程一崩，这次评估就永远丢了，
下次启动没人知道"上一版账本还没被评估过"。也没有可审计的"事件是否处理成功"。

### 设计（迁移 032 `domain_events`）
- **事件**（Domain）：`DomainEvent{kind, occurredAt, dedupeKey, payloadJSON}`；
  kind = ledgerChanged / goalChanged / budgetChanged / subscriptionDetected。
  载荷只放标识/原因，**不放财务事实**（INV-02/03）。
- **入队幂等**：`dedupe_key UNIQUE` + `INSERT OR IGNORE`，`changes()` 判断是否新插入。
- **运行时**（Finance `DomainEventRuntime`）：`publish` + `drain`：
  - 处理成功 → `processed`；失败 → `failed` + 错误 + attempts；
  - **同一次 drain 内失败不立即重试**（重试属于下次启动/回前台），避免一次烧光重试预算；
  - 达到 `maxAttempts` 后不再取，但保留记录可查（不无限重试同一坏事件）。
- **App 接线**：`refresh()` 发现账本版本变化 → 发布 `ledger:\(version)` 事件（幂等）→
  排空事件（每条 = 重新评估候选 + 订阅验证，只读评估、不写账本）。
  若此刻崩溃，事件仍 pending，下次启动继续消费——这就是崩溃恢复。
- 队列表已加入 `wipeAllData`（隐私承诺：清空必须覆盖每一张用户数据表，卫生测试守着）。

### 测试
`DomainEventRuntimeTests`（5）：幂等发布、批量消费、失败重试上限、一条失败不影响后续、崩溃恢复。
`DomainEventStoreTests`（5）：入队/查询/幂等/处理后出队/失败次数与上限/按发生时间排序。

## 二、财务教育（5）

### 实现（Finance `FinancialEducation.swift`）
- 10 篇通识课：记账、现金流最小化、订阅审计、储蓄率、债务顺序、应急金、净资产、
  分类习惯、月度复盘、目标拆解。
- 每篇有 `stage`（阶段专属）、`minLevel`（成长等级门槛）、`action`（看完立刻可做的小动作）。
- `FinancialEducationEngine.recommend(stage:journey:readIDs:limit:)`：阶段专属优先、
  已读不再推、等级不够不出现、最多 3 条、同输入稳定（可重放）。
- **内容纪律**：不出现买卖指令/收益率/产品推荐（测试用禁用词扫描钉住）；统一免责声明。

### 界面
Me「学一点」：折叠卡片（标题 + 一句说明 → 展开正文 + 可执行动作 + 「标记已读」），
已读持久化在 `yuzhang.education.read.v1`。

### 测试
`FinancialEducationTests`（6）：阶段优先、等级门槛、已读过滤、上限与确定性、
内容安全（禁用词/空正文/重复 id）、债务阶段推荐债务课。

## 三、验证
- 全量 **2315 用例 0 失败**（2299 → +16）
- `./scripts/gate.sh` 绿（App 模拟器构建 + 产物断言）
- App：事件运行时接入 refresh 链路；Me 新增「学一点」段。

## 四、明确的边界（未做）
- 事件的**消费仍是"重新评估"而不是独立事件处理器注册表**：真正的 per-kind handler 分派
  （budgetChanged → 预算引擎等）留待后续；当前 kind 只用于语义区分与未来扩展。
- 没有后台常驻进程/推送唤醒（iOS 限制）：消费时机 = 启动/回前台/每次 refresh 后排空。
- 教育内容为纯文本（无插图/章节进度）；用户可标记已读，但不能搜索。
