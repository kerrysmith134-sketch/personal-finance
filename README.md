# 语账 Yuzhang

**个人 AI Financial OS** —— 以记账为入口，逐步理解个人财务状态、行为、目标和决策。

> 说一句话，账就记好了。用得越久，语账越懂你的钱。

本仓库是「语账 Financial OS v1.0 — Architecture Frozen」的实现工程。
冻结规格来源：2.7MB 产品共创记录（`PRD与AI产品评估.md`，约 97 个 Sprint），
蒸馏后的可执行规格见 [docs/](docs/)。**规格冲突时以 docs/（蒸馏自最终冻结版）为准。**

## 文档

| 文档 | 内容 |
|---|---|
| [00-evaluation](docs/00-evaluation.md) | 项目评估报告（本仓库的起点依据） |
| [01-architecture](docs/01-architecture.md) | 冻结架构：9 层、5 Agent、Kernel/Runtime、20 条架构不变量 |
| [02-domain-ledger](docs/02-domain-ledger.md) | Domain 类型规则与 Ledger 写入契约 |
| [03-database](docs/03-database.md) | SQLite Schema（迁移 001）与事务边界 |
| [04-ai-pipeline](docs/04-ai-pipeline.md) | LLM Gateway / 工具清单 / Context Compiler / Prompt 规范 |
| [05-product](docs/05-product.md) | 4 Tab IA、三条 Golden Path、Safe-to-Spend 唯一公式 |
| [06-testing](docs/06-testing.md) | Golden Case 体系、Property Tests、Release Gates |
| [07-compliance](docs/07-compliance.md) | 中国区 + 全球合规清单、商标 M0、定价待办 |
| [27-development-invariants](docs/27-development-invariants.md) | **四条开发铁律**（写入路径清单 / 门禁信退出码 / 备份覆盖个人化数据 / 迁移幂等），每条都有静态检查兜底 |

## 环境前提（任一未满足会伪装成"项目坏了"，见 [docs/29](docs/29-environment-check.md)）

```bash
sudo xcodebuild -license accept        # 许可
sudo xcodebuild -runFirstLaunch        # Xcode 组件（缺失时 xcodebuild 直接 exit 70）
security find-identity -v -p codesigning   # 上架必须有 Apple Distribution
```

能解析到 `xcodegen`（`brew install xcodegen`，或放到 `.tools/xcodegen/bin/`——两个发布脚本会自动发现）。
**换过 Xcode 版本后先 `rm -rf .build/out`**，否则测试会因旧工具链产物加载失败（signal 5）。

## 提交前必跑

```bash
./scripts/gate.sh          # 构建 → 全部测试（信退出码）→ App 模拟器构建
```

**不要**用 `swift test | grep -c 'error: -['` 判断是否全绿——
编译失败时那个计数是 0，会把"构建挂了"误报成"全绿"（真发生过两轮）。
详见 [四条开发铁律](docs/27-development-invariants.md)。

## 工程结构（冻结）

```
YuzhangDomain   纯领域语言。禁 SwiftUI/SQLite/Network/LLM
YuzhangFinance  确定性金融内核：Ledger/World/State/引擎
YuzhangAI       Agent、Runtime、Tools、LLM Gateway、Prompts
YuzhangTrust    横切信任面：Policy/Authorization/Evidence/Audit
YuzhangData     自研 SQLite 封装（WAL + 迁移 + actor 串行），Repository 依赖倒置
YuzhangProduct  SwiftUI：Home / Ledger / Ask / Me（四 Tab，不加第五个）
YuzhangShared   基础工具（日志、时间、Hash）
```

依赖方向（INV-20，禁止反向）：

```
Product → AI → Finance → Domain
                    Data → Domain（经 Protocol 依赖倒置）
             Trust（横切）
```

核心纪律：**Ledger 是唯一金融事实源；LLM 不产生金融真值、不算钱、不写账；先 Truth 后 AI。**

## 开发

```bash
swift build && swift test   # 内核与数据层（macOS 可跑）
# iOS App target 使用 Xcode 打开（后续添加）
```

## 里程碑

- [x] **Phase 0** 规格蒸馏（docs/ 八件套）+ 7 Package 骨架 + CI
- [x] **Phase 1** Ledger Truth 内核（12 步事务契约 / 幂等 / Replay / Transfer Neutrality）
- [x] **Phase 2a** 中文 NL 解析管线（本地规则引擎 + DateResolver + RecordPipeline + 商户学习闭环 + FX 快照 + 33 条 Golden Cases）
- [x] **Phase 2b** TransactionAgent（规则引擎+云端补全合并）+ OpenAI 兼容 Provider（一套客户端通吃国产模型/OpenAI）+ FinancialAPI 门面 + SwiftUI 确认卡片/Home 视图
- [x] **Phase 3a** 财务智能引擎（现金流/基线折算/贡献度/**Safe-to-Spend 唯一公式三档**/预测 P10-P90/目标进度）+ Ask 语账 v0（先计算再解释）
- [x] **Phase 3b** 周期/订阅检测 + AI Brief（注意力预算仲裁）+ Xcode App 工程（`cd App && xcodegen generate` 生成工程，App/ 下可运行 iOS 壳）
- [x] **Phase 4a** Prompt Injection 红队（8 类载荷）+ PrivacyInfo.xcprivacy + CSV 导出/JSON 备份
- [x] **Phase 4b** CSV 导入/导出往返（幂等键 import:<id>）+ JSON Backup
- [x] **Phase 5b** ActionKernel v0（授权四段隔离 + 目标持久化，迁移 002）+ 每周 Review + Ask 解释层（数字幻觉防火墙）
- [x] **Phase 5c** What-if/Scenario + Planning（Plan Drift 分级）+ IncomeModel + LifeEventDetector + AutonomyPolicy（自主阶梯）+ ProactiveEngine（注意力预算队列）+ CachedFXProvider（会话缓存）+ Siri 快捷指令（App Intents）
- [x] **v1.1 升级 1** Apple Foundation Models 端侧 Provider（三层路由：规则→端侧→云端，免费/离线/私有）
- [x] **v1.1 升级 2** 支付宝/微信账单导入适配器（GBK 解码 + 交易号幂等 + 状态过滤，Me 页入口）
- [x] **v1.1 收尾** Me 页管理接线（分类删除归「其他」/账户设默认滑操作）+ AI 审计链查看 + StoreKit 2 订阅骨架（FeatureGate：核心记账永久免费）
- [x] **Phase 5** Decision/Action/Chief-of-Staff v0（Episode/优先级仲裁/注意力预算）+ 端侧适配器预研 + App Intents
- [x] **v1.2** 小票 OCR（Vision + 可选百度云交叉验证）/ 债务决策 / 分类预算 / Spotlight / 报表增强 / 无障碍合规
- [x] **v1.3 评审收口** ModelRouter 接线 / Agentic 上下文预算 / 云端金额证据门槛 / 隐私材料与代码对齐 / P2 细节全清（见 [评审报告](docs/reviews/REVIEW-2026-10-13.md)）
- [ ] **Phase 4c** TestFlight（需 Apple 开发者账号——这是 TestFlight/真机/iCloud/小组件/StoreKit 的总闸门）
  - 小组件扩展目标已就绪（`App/YuzhangWidget`，随 App 嵌入、发布断言会检查类型与 bundle id）；
    但 App Groups 需在开发者后台为 App ID 启用 `group.app.yuzhang.shared`，
    启用前小组件显示「打开 App 同步数据」，设置页「隐私事实 → 小组件」会写明原因。
- [ ] **发布前收尾** 见 [docs/reviews/REVIEW-2026-10-13.md](docs/reviews/REVIEW-2026-10-13.md) §5

```bash
swift build && swift test   # 839 个 XCTest 用例全绿（1033 个测试函数；3 项墙钟基准默认跳过，YZ_PERF=1 开启）
cd App && xcodegen generate  # 生成 iOS 工程（需要 brew install xcodegen）
```

> 进度与缺口的**唯一权威口径**是 [docs/reviews/REVIEW-2026-10-13.md](docs/reviews/REVIEW-2026-10-13.md)：
> 它逐条回到代码验证（本项目的主要失败模式是"文档写 ✅、代码其实没接线"）。
