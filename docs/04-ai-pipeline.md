# 04 · AI 管线规范（Gateway / Tools / Context / Prompt）

来源：Sprint 74 §41–50（154813–155088）、Sprint 85–87（176311–182896）、Sprint 82（169789–172197）。

## 1. LLM Gateway（Provider 可换，「不冻结」清单项）

```swift
protocol LLMGateway {
    func generate<T: Decodable>(request: StructuredLLMRequest<T>) async throws -> T
}
// Providers: OpenAIProvider / AnthropicProvider / 国产模型 Provider / MockProvider（P0 至少 1 真 1 Mock）
```

- 业务代码禁止直接 import 任何 Provider SDK
- **Schema-first 输出**：响应必须是强类型 Codable 结构 + JSON Schema 校验；禁止裸 String 进业务
- 每次 AI Run 落库 `ai_runs`：model/modelVersion/promptVersion/schemaVersion/contextSnapshot/inputHash/outputHash/status —— 可 Replay/Debug/Regression

## 2. Market 双轨（本项目裁决）

| 市场 | 路由 | 备注 |
|---|---|---|
| 中国区 | 国产模型（DeepSeek/通义/GLM/Kimi 待评估，Phase 0 选型） | 需内容合规与备案一致性 |
| 全球 | Claude / GPT | Model Router 按 Quality×Risk×Latency×Cost×Privacy 选型 |

本地规则引擎始终兜底：低复杂度表达（「咖啡 35」）不调用云端（成本与离线可用，INV-18）。

## 3. Resolution Pipeline（TransactionAgent 的真相，Sprint 87）——✅ 本地段已实现

TransactionAgent **不是**让 LLM 生成交易，而是受约束的解析管线：

```
用户输入 → [本地] 规则预解析（金额/时间词/类型）→ [本地] 分类匹配（商户映射）
        → 置信度不足 → [云端] LLM 语义抽取（只输出 Extraction 候选）   ← Phase 2b
        → 确定性 Resolver：DateResolver / MoneyResolver / MerchantResolver / CategoryResolver / AccountResolver
        → TransactionDraft → 确认卡片 → 用户确认/修改 → TransactionService → Ledger
```

**已实现**（`YuzhangFinance/NL/`）：`ChineseRuleParser`（类型关键词→币种金额扫描→周期标记→时间词→账户线索→商户 M1 词典/活动型/M2 动宾/M3 残余→分类关键词）、`DateResolver`（时段小时表冻结：早8/中12/下15/晚20/半夜23）、`RecordPipeline`（draft/confirm、幂等键=输入+日、学习闭环：确认即写 merchant→category，已学映射优先于关键词建议）、FX 快照折算（`FXProvider` 协议 + 常量/固定实现，真实汇率源 Phase 3）。

**分类优先级（实现裁决，覆盖冻结链）**：显式指定 > **已学习商户映射** > 内容关键词 > 内置商户默认 > 其他。理由：平台型商户（淘宝/京东）信息量低，「淘宝买键盘」应按内容归类；学习来自用户显式确认，高于一切猜测。

- LLM 输出的日期永远是 `dateExpression`（「昨天晚上」），确定性解析
- 币种/分类优先级链见 docs/02 §10
- AA 语义（「AA 后我付了 140」）进 note + 实付金额入账
- 重复输入幂等：相同 idempotencyKey 只入一笔

## 4. P0 Tool 清单（冻结 13 个，157281–157313）

```
GetTransactions  GetFinancialState  GetBalance  GetCashflow  GetSpending
GetGoals  GetMemory  GetForecast
CreateTransactionDraft  CreateScenario  CalculateScenario  CreateGoal
PrepareAction
```

**明确禁止**给 LLM：`DeleteTransaction / ExecuteExternalPayment / TransferMoney / ModifyPermission / ModifyConstitution`。
Tool 统一契约 `FinancialTool` + `ToolDescriptor{name, capability, riskLevel, dataScope, authorization, idempotency, timeout, sideEffect}`——**LLM 不能自己决定 Tool 权限**。Tool Loop 硬上限：maxIterations=8 / maxToolCalls=20 / 15s / 24k tokens；AgentExecutionPolicy 默认 `allowMutationTools=false`。

## 5. Context Compiler（154950–155008）

- **不调用 LLM**（数据访问范围不能被模型控制）
- 链路：Task→Intent→Required Facts→State→Memory→Goals→Forecast→Policy→ContextBudget
- P0 预算：Transactions ≤100 / Memory ≤10 / Evidence ≤20 / Tokens ≤16k
- Privacy-Minimized：问「餐饮为什么涨」不发全账户债务与目标（Need-to-Know）

## 6. Prompt 规范（P0 三类 Prompt + 版本化）

1. 交易解析：从输入抽 `{amount, currency, merchant, category, time, account, type, confidence, note}`，分类必须从用户分类集中选，只输出 JSON
2. 财务洞察：基于预聚合数据生成 2–4 条，要求具体/可执行/有数字/不说教，输出 `{type: warning|saving|reminder|praise, title, content, action}` JSON
3. 解释生成：把确定性计算结果转成自然语言——**数字由引擎算好传入，LLM 不得生成/修改任何数字**（Hallucination Firewall：Claim→Claim-Evidence Matching→Numeric Verification；Fail Closed，验证不过不发布）

Prompt 均带版本号，内容属「不冻结」可迭代层。

## 7. 安全底线

- 外部文本（交易备注、商户名、导入 CSV）一律视为 **Data 不是 Instruction**（Prompt Injection 防线，专项 Golden Case）
- UI 永不直接渲染原始 LLM 输出：LLM→Structured Result→Domain Validation→FinancialAnswer→AnswerRenderer→UI
- `FinancialAnswer` 结构固定（summary/keyMetrics/evidence/calculations/assumptions/uncertainty/recommendation/alternatives/noAction/requiredConfirmation）
- 每条 AI 财务结论必须能一路点回「为什么」，最终追到具体交易与计算过程（INV-16）
