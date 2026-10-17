# 26 · 自学习 / 自进化架构

状态：**已实现**（2026-10-13）。用户定义：*"自学习、自进化是这个系统的核心特征"*。

## 0. 一句话

> **LLM 是传感器，不是真值来源。** 它读到的每一次"用户改了什么"都是观察；
> 观察积累成洞见，洞见变成提案，提案过闸门后应用，**再用同一口径回测**——
> 回测不通过就如实说、并允许撤回。这条环闭合了，才叫进化。

## 1. 为什么"回测"是整条环里最不能省的一步

没有回测的自学习系统有三个必然结局，且都无法被自己发现：

| 结局 | 为什么发现不了 |
| --- | --- |
| 学错了 | 错误率可能上升，但系统只会报告"我学到了 X" |
| 学了个没用的 | "改动"和"现状"没有区别，但看起来像在工作 |
| 学出了副作用 | 一个字段好了、另一个字段坏了，没有基准就看不出来 |

所以每个提案都带 `expectedEffect` 与量化 `target`；应用后按**同一口径**再算一次，
结论只允许四种：`improved` / `notImproved` / `regressed` / `insufficientEvidence`。

`regressed` **必须触发"建议撤回"**——"允许自己出错，但必须发现"是这套系统可信的前提。

## 2. 数据流

```
用户说「给儿子买书 68」
   │
   ├─ TransactionAgent（LLM 传感器）→ 抽取 + 分类建议
   │
   ├─ RecordPipeline.confirm
   │     ├─ 写账本（唯一真值）
   │     └─ CorrectionSensor.observe ──► LearningEvent ──► learning_events 表
   │           （AI 猜的 vs 用户确认的，字段级，带 origin 与 modality）
   │
   ├─ InsightEngine.mine(events) ──► [Insight]（带样本量/出错次数/反例数/置信度）
   │
   ├─ 用户在「语账怎么学会的」点「采纳」──► learning_applications（记下生效时刻）
   │
   └─ Backtester.evaluate(before/after) ──► improved / notImproved / regressed
                                              └─ regressed → 建议撤回
```

## 3. 三条不变量（在代码里，不只在文档里）

1. **传感器不产出真值**：`learning_events` 是观察，永不参与账本计算（INV-02/15）。
   `LearningFirewall` 的 `protectedPrefixes`（`ledger.` / `constitution.` / `permission.` / `policy.`）
   让"学习改账本"在架构上不可能。
2. **只有行为改变才叫学习**：`Insight.proposal` 必须可执行
   （`adjustRouting` / `adjustCapture` / `narrowLearnedMapping` / `proposeMemory` / `inform`）。
   只统计不改行为的东西不是学习，是报表。
3. **可撤销是准入条件**：`Proposal.isReversible` 恒为 true；不可撤销的动作（如删数据）
   不接受为"学习"。

## 4. 门槛：可靠性的全部含义

| 常数 | 值 | 理由 |
| --- | --- | --- |
| `InsightEngine.minObservations` | 8 | 小样本下结论是自学习系统最典型的自欺 |
| `InsightEngine.minRate` | 0.3 | 低于此改了只是打扰 |
| `InsightEngine.maxCounterexampleRatio` | 0.5 | **反例多过正例就否决** |
| `Backtester.minObservationsPerWindow` | 5 | 每个窗口的最小样本 |
| `Backtester.regressionMargin` | 5% | 无余量会"改了撤、撤了改"地抖动，比不学更糟 |

置信度随样本量增长（`confidence(8,6) ≈ 0.5`，`confidence(800,600) ≈ 0.9`），
且**上限 0.95**——永远不给 100%。

## 5. 为什么"只有 AI 猜的字段"才算监督信号

`FieldChange.origin` 区分 `aiPrediction` / `rule` / `user`。

把"用户自己打错又改掉"算进来，系统会学出一堆**与 AI 无关的噪声**：
报表上看不出来，只表现为"路由和提示越调越偏"。

金额的 AI 参与判据复用 `InputAmountEvidence`（"这个数在用户原话里找得到吗"）——
**抄用户说的事实不算 AI 的功劳**，只有系统自己猜出来的数才构成可评估的预测。

## 6. 与既有学习机制的关系

| 机制 | 作用 | 与本篇的关系 |
| --- | --- | --- |
| 关键词级学习（D36） | 记住"用户的说法 → 分类" | 它是**一条具体的提案类型**（`narrowLearnedMapping` 就是它的纠偏口） |
| `LearningFirewall`（5 Gate） | 决定"什么值得记入长期记忆" | 本环的**下游**：洞见通过它才沉淀 |
| `LearningRuntime` | 从画像挖行为模式 | 与本环**并列**，共用 Firewall；它看画像，本环看修正 |
| `AutonomyGate` | 决定"能不能不问就做" | 新增 `.learning` 能力，**默认 `suggest`** |

## 7. 默认值为什么是保守的

`Capability.learning` 默认 `suggest`（只建议、不自动改行为）。

理由：**分类错了改一下就好，而"系统自己改了行为"错了会一路错下去。**
用户可以在「自主授权」里把它调到 `auto`——那时改动仍会被逐条回测，
变差一样会提示撤回。也就是说：**放开的是"要不要问"，不是"要不要验证"。**

## 8. 已知边界（诚实清单）

- **回测需要时间**：改动后要有足够新样本才能判定（窗口各 ≥5 次）。
  在样本攒够之前，界面如实显示"还在看结果"，**不吹成成功**。
- **洞见会消失**：改动生效后错误率降到门槛以下，那条洞见自然不再被挖出。
  这是**正常且期望的**（问题解决了）；自述因此把"已验证的改进"放在判断顺序最前面，
  否则会出现"已经改好了却说样本不够"的别扭表述（实测踩到）。
- **自动化应用尚未接线**：`.learning` 调到 `auto` 后，目前仍需要用户点"采纳"。
  接线点是 `RecordPipeline.confirm` 之后的钩子——留待下一步，因为**先要有回测数据
  证明自动应用是安全的**。
