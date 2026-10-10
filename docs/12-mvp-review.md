# 12 · 复盘：引擎已实现 vs 产品已暴露（用户质疑的正式回答）

日期：2026-10-09 ｜ 触发：用户质疑「约 + 两位小数」「看不到全部功能」「感觉不到 AI-native」「只有一个柱状图」

## 一、三个质疑的正式回答

### 1. 为什么「约 ¥12,062.74」？
两个独立问题，都已修复：
- **「约」是正确的**：Safe-to-Spend 冻结公式有 6 项输入，缺项时只能给估算档（docs/01 §4），
  标「约」是诚实，不是含糊。
- **两位小数是 bug**：`12,062.74` 是「现金 − 按日均推算的剩余消费」的浮点尾数。
  对 30 天前瞻值显示到分＝假精确（冻结规格明令禁止）。已改为 `YZMoney.format`：
  近似档取整到百元（→ **约 ¥12,100**），精确档有分才显示分。

### 2. 公式喂料不足（同批修复）
原实现只喂了「可用现金 + 剩余消费节奏」。本轮接入完整 6 项：
`可用现金 + 可靠预期收入（IncomeModel，30 天内到期）− 未来 30 天周期义务（RecurringEngine，含二次扣费）
− 目标月供（GoalEngine）− 现金缓冲（宪法，待 Me 页配置）− 风险调整（日均节奏 × 剩余天数）`

### 3. 「看不到全部功能 / 感觉不到 AI」—— 成立，这是**产品层暴露缺口**
引擎层与产品层脱节是客观事实，下表是精确清单。

## 二、P0 12 能力：引擎 ✅ / 产品暴露状态

| 能力 | 引擎 | 之前 | 本轮后 |
|---|---|---|---|
| 01 自然语言记账 | ✅ | ✅ 首页 | ✅ |
| 02 可靠 Ledger | ✅ | ✅ 账本 | ✅ |
| 03 Financial World & State | ✅ | 🟡 仅 Safe-to-Spend | ✅ 全公式 |
| 04 Personal Model | ✅ 学习闭环（已记住） | ❌ 不可见 | ❌ **待做：Me「语账如何理解我」** |
| 05 AI 财务分析 | ✅ AskEngine | 🟡 单人问答 | ✅ 首页 AI 观察卡片（Brief）+ 本周回顾 |
| 06 Forecast | ✅ P10/P50/P90 | ❌ 不可见 | ✅ 本月预测卡（含区间可信度门槛） |
| 07 Goals | ✅ GoalEngine + ActionKernel | ❌ 不可见 | ✅ 目标卡（进度/状态/月供）+ 一句话建目标 |
| 08 Decision & What-if | ✅ DecisionEngine/Scenario | ❌ 不可见 | ❌ **待做：Ask 接「能不能买」+ What-if** |
| 09 Financial Planning | ✅ PlanningEngine | ❌ 不可见 | ❌ **待做：计划/偏离卡** |
| 10 Safe Actions | ✅ ActionKernel（授权四段） | 🟡 建目标 | 🟡 **待做：提醒调度 UI、Action 历史** |
| 11 Trust/Evidence/Privacy | ✅ 证据链 | 🟡 证据下钻 | ✅ Me 审计链 + 证据 sheet |
| 12 Proactive Chief-of-Staff | ✅ ProactiveEngine/Episode/周报 | 🟡 仅通知 | 🟡 **待做：干预 Work Queue UI、Episode 卡** |

## 三、为什么「只有一个柱状图」—— 说明与后续

柱状图只是**账本页**的 7 日趋势（Charts 渲染）。真正的分析能力在引擎里，本轮开始逐张暴露为卡片。
首页现在的信息层级（对齐冻结产品设计 Home = Command Center）：

```
Safe-to-Spend（全公式，禁假精确）
→ 记账输入条
→ AI 观察（Brief：重点 1 条 + 提示 ≤2 条；「一切正常」与「积累中」区分）
→ 本月预测（P50 + 结余 + 区间可信度门槛）
→ 目标（进度条/状态/月供 + 一句话建目标）
→ 最近交易
→（入口）本周回顾
```

**阈值说明**：Brief 的支出异常门槛为「+15% 且绝对增量 ≥ 2 万元」（材料性），
小数据量下不触发是**设计正确**（避免打搅）；阈值在 `BriefPolicy` 可配置。

## 四、差距收敛清单（按冻结 P0 剩余）

1. **Ask 接决策**：问「能不能买 ¥3,000 的电脑」→ DecisionEngine 答案卡（No-Action/最低现金路径/What Would Change This）
2. **Me「语账如何理解我」**：Memory/商户映射可视化 + 可撤销（Trust 承诺）
3. **干预 Work Queue**：ProactiveEngine 队列作为首页次级区（Episode 卡）
4. **计划与偏离**：PlanningEngine 里程碑卡（severe/constraintBreach 时升级到 AI 观察）
5. **现金缓冲配置**：Me 页宪法输入（设为精确档的最后一环）
6. **Action 面**：提醒调度 UI、Action 历史与撤销
7. **iCloud 同步 / Widget / TestFlight**：外部依赖（见 docs/10/11）

> 这份清单是下一次迭代的输入；每项都已有引擎与测试，工作量为「接线 + UI」，非重写。


## 五、AI 全量暴露进展（2026-10-09 夜，本轮完成）

| 差距项 | 状态 |
|---|---|
| Ask 接决策引擎 | ✅ 问题路由三路：决策（能不能买）→ DecisionEngine 卡；假设（如果少花/多存）→ ScenarioEngine 卡；其余 → AskEngine。决策卡含强制 No-Action、不可行缺口、What Would Change This、可展开计算口径、免责声明 |
| Me「语账如何理解我」 | ✅ 学习映射可视化（商户→分类 + 徽章）+ 左滑撤销（Trust 承诺） |
| 干预 Work Queue | ✅ 首页「待关注」区（计划偏离/收入断档/订阅临近），规则可解释 |
| 计划与偏离 | ✅ 目标卡显示预计完成 + 里程碑进度；severe/constraintBreach 升级进队列 |
| 现金缓冲配置 | ✅ Me 页「安全底线」输入 → 六项齐全时 Safe-to-Spend 转精确档 |
| 目标预计完成/里程碑 | ✅ 目标卡附计划行 |
| 首页 AI 层（前轮） | ✅ AI 观察（Brief）/ 本月预测 / 目标 / 本周回顾 |

**剩余（非代码阻塞）**：Action 历史持久化与撤销 UI、iCloud 同步、Widget、TestFlight（外部依赖）。
