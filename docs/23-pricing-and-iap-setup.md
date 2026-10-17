# 23 · 定价决策与 App Store Connect 配置（2026-10-13）

> 本文是**定价的唯一事实来源**，与代码里的商品 ID 一一对应。
> 产品形态与成本结构的论证见 [docs/21](21-pricing-analysis.md)；
> 本文给结论、给依据、给照填清单。

## 〇、结论（先给答案）

| 市场 | 月付 | 年付（**主推**） | 买断 |
| --- | --- | --- | --- |
| **中国大陆** | ¥12 | **¥68** | ¥168 |
| **美国 / 全球** | $9.99 | **$39.99** | $89.99 |

- **主推年付**，不做默认月付（年付首年留存 20–40%，月付仅 6–14%）。
- **买断必须提供**：本地工具的用户对"按年付费的本地软件"本能抗拒，
  而国内用户对买断的偏好有直接证据（见 §二）。
- **不要上 ¥38/年**：它低于一木记账 ¥53、极简记账 ¥28 的档位，会把语账锚成"最便宜的那一档"。
- 佣金：中国区 **12%**（SBP + 自动续期次年起），其他区 **15%**（SBP）——见 §一。

## 一、两条会改变结论的外部事实（已核到 Apple 一手来源）

### 1. 中国区佣金在 2026-03-15 下调
> "As of March 15, 2026 … The commission rate for standard Apple In-App Purchase and paid app
> transactions will be **25%** [was 30%]. The commission rate for qualifying Apple In-App Purchase
> transactions under the App Store Small Business Program … and for auto-renewals … after the first
> year, will be **12%** [was 15%]."
> —— [Apple Developer News, 2026-03-12](https://developer.apple.com/news/?id=dadukodv)

**对定价的意义**：中国区年付的净收入比我原先假设（15%）更高，
"低价冲量"的理由更弱了——**没有理由为省佣金而压价**。

### 2. 小开发者可免费使用 Private Cloud Compute（PCC）
> "developers in the App Store Small Business Program with fewer than 2 million first-time
> App Store downloads will be able to use Apple Foundation Models running on Private Cloud Compute
> (PCC) **with no cloud API cost**."
> —— [Apple, Accessing Private Cloud Compute](https://developer.apple.com/private-cloud-compute/)

**这条推翻了"自带 Key"的必然性**：如果语账符合资格，"云端 AI 要用户自己申请 Key"
就不再是产品的固有形态，而是**可去掉的摩擦**。这直接拆掉了订阅最容易被质疑的一点
（"AI 花的还是我自己的钱"）。实现路径见 §五。

**但必须同时记住两条例外**（同页原文，调研摘录时被略过了）：
- **每日用量上限**：`*Certain Apple Intelligence features that rely on server-side models are
  subject to daily usage limits … Expanded access to such features will be available for a fee
  in the future.` → 所以 PCC **不能是唯一路径**，必须有回落（端侧 → 用户自带 Key）。
- **地理可用性**：`Where Apple Intelligence is available` —— 中国大陆目前不在 Apple Intelligence
  可用范围内（Apple 智能的境内备案是另外一回事），**所以中国区仍然需要"自带 Key"兜底**。
  PCC 是**海外区的免费云能力 + 中国区的可选加分项**，不是全球统一方案。

## 二、依据：2026 年实测价格

### 中国区（App Store 内购页直读）

| App | 月 | 年 | 买断 |
| --- | --- | --- | --- |
| [钱迹](https://apps.apple.com/cn/app/id1473785373) | ¥6 | ¥36 | ¥128 |
| [一木记账](https://apps.apple.com/cn/app/id1572969723) | ¥9.90 | ¥53 | ¥116 |
| [鲨鱼记账本](https://apps.apple.com/cn/app/id1079718756) | ¥15/¥18 | ¥98/¥119 | 无 |
| [极简记账](https://apps.apple.com/cn/app/id6504852125) | — | ¥28 | ¥38 |
| [百事AA记账](https://apps.apple.com/cn/app/id1536568727) | ¥8 | ¥69–108 | ¥199 |
| [咔皮记账](https://apps.apple.com/cn/app/id6738811698) | ¥29.90 | — | ¥299 |

钱迹在[少数派商店](https://sspai.com/item/148)交叉核对一致（¥6/月、¥36/年、¥128/永久）。

**用户的付费意愿（[V2EX 原话](https://global.v2ex.co/t/1179184)）**：
"永久会员也很便宜，很早就开了"；"钱迹…开了 69 的永久会员"；
钱迹 App Store 评论："使用半年后购入终身会员，**我可太爱买断制了**"。
同时也有"同用了 6 年钱迹，一直没开会员"——**免费档足够用是真实存在的**，
所以免费档的边界（§四）比价格更影响转化。

> 我方定位：**¥68/年** 位于"无广告务实派"（¥28–53）与"广告/助贷派"（¥98–119）之间，
> 比一木高 1.28×、比钱迹高约 2×。定价高于钱迹的理由不是"我们更贵"，
> 而是**我们做的事不一样**：钱迹没有语音记账，语账有；钱迹只有 1 个 Tab，
> 语账有 Agentic 问答 + 证据链 + 目标/决策/预测。

### 海外（官方定价页直读）

| Product | 月 | 年 | 免费/买断 |
| --- | --- | --- | --- |
| [YNAB](https://www.ynab.com/pricing) | $14.99 | $109 | 34 天试用，无买断 |
| [Monarch](https://www.monarch.com/pricing) | $14.99 | $99.99 | 无免费档 |
| [Quicken Simplifi](https://www.quicken.com/products/pricing-comparison-products) | $3.99（年付折算） | — | 30 天退款 |
| [Emma](https://help.emma-app.com/en/article/how-much-does-emma-plusproultimate-cost-1ywhulq/) | £4.99–14.99 | £41.99–124.99 | 有免费档 |
| [Plum](https://help.withplum.com/en/articles/8711801-what-is-a-plum-subscription) | £3.99–14.99 | — | Basic 免费 |
| [Obsidian](https://obsidian.md/license) | Sync $4–5 | 商用 $50/人/年 | **App 永久免费** |

2026 北美中位价：**$9.99/月、$39.99/年**；年付中位价同比 **$31.60 → $34.80（在涨）**；
心理锚点 $5/周、$10/月、$30/年（[RevenueCat](https://revenuecat.github.io/codelabs/monetization-success-formula/price-for-value/index.html)）。

### 结构性证据（决定"主推哪个档"）

- 首年留存：周付 1–2%、**月付 6–14%**、**年付 20–40%**；活跃续订率 18.7% / 39.2% / **83.4%**。
  生产力类 **77% 走年付**（[RevenueCat plan mix](https://revenuecat.github.io/codelabs/monetization-success-formula/plan-mix/index.html)）。
- 年付不是"锁客"：**35% 的年付退订发生在第 1 个月**（[RevenueCat 2026](https://www.revenuecat.com/blog/growth/subscription-app-trends-benchmarks-2026)）。
- 买断的常见定价是年付的 **2–12×**（多在 5–12×），**18–24%** 的 App 提供；
  代价：不能试用、手动"取消再买"、难升级、**会吃掉最好的客户**
  （[RevenueCat lifetime](https://www.revenuecat.com/blog/growth/lifetime-subscriptions)）。
- Apple 规则：订阅必须提供**持续价值**，周期 ≥7 天（[3.1.2(a)](https://developer.apple.com/app-store/review/guidelines/)）。

**由此推出两条纪律**：主推年付（留存与续订都最好）；买断价必须显著高于年付
（我取 2.5× 与 2.25×，落在 2–12× 区间下沿——因为买断**永久吃掉**一个用户，不宜定低）。

## 三、为什么海外不取 $4.99（与调研结论的分歧，写清理由）

调研建议海外 **$4.99/月 + $29.99/年**，理由是"没有银行聚合/服务器，
所以不该对标 $14.99 的 YNAB/Monarch"。

我**部分不采纳**，定 **$9.99/月 + $39.99/年**：

1. **"没有服务器"是我们的卖点，不是我们的缺陷。** 没有银行聚合意味着
   **不需要交出银行密码、不需要 Plaid**——对隐私敏感用户这是升级而非降级。
   用一个"我们更简陋"的框架给产品打折，是把架构优势当成成本劣势。
2. **$9.99 正是北美中位价**（RevenueCat 2026），不是"对标最贵的"。
   $4.99 反而落在中位价的一半，会被读成"廉价工具"，与"证据链/可审计"的定位冲突。
3. **PCC 一旦落地，订阅就有了真持续价值**（§一.2）：那时按调研自己的说法，
   应当**向上**重测（高价位档转化约 2×、单付费用户 LTV $34.82 vs $10.69）。
   起点定在 $9.99 比定在 $4.99 更少一次调价摩擦。
4. 保留上调空间：$39.99 → $59.99 仍在 Apple 的"涨幅 <50% 不触发用户同意"区间内。

**保留调研的另一半**：年付是主推档；买断提供；月付**先上、但要在首个 A/B 里被检验**
（月付留存只有年付的一半，卖月付可能是在买退订而不是买 LTV）。

## 四、免费档的边界（比价格更影响转化）

**永久免费（不可动摇，已由测试守着）**：语音/文字/小票记账、账本、账户、分类、
预算、目标、重复记账、本地分析、导出 CSV、完整备份与恢复。

**Pro**：AI 问答与解释（PCC 或自带 Key）、高级分析（异常日检测 + 30/90 天预测）、
小票智能判读。

⚠️ **一处需要你拍板的诚实性问题**：`advancedAnalysis`（异常检测 + 趋势预测）是
**纯端侧确定性计算**，开发者侧成本为 0。把它锁在付费墙内，是"零成本却收费"的唯一一项。
两种做法都可以，但要明确选哪一种：
- **A（当前）**：留在 Pro。理由：它是**深度功能**，不是"看自己的数据"（支出归因保持免费）；
  Pro 需要足够多的价值项来支撑 ¥68/年。
- **B**：下放到免费。理由：把 Pro 收敛成"只有真正需要持续成本/持续投入的东西"，
  定价故事更锋利（"免费版就能用一辈子，Pro 买的是 AI 与预测"）。
**我的建议是 A**，但这条需要你确认——它影响的是"我们是否对得起'记账永久免费'这句话"，
不只是收入。

## 五、PCC 接入（本轮已确认可行，待实现）

**SDK 事实**（从 iPhoneOS 27.0 SDK 的 `FoundationModels.swiftinterface` 读到）：

```swift
@available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
final public class PrivateCloudComputeLanguageModel : Sendable {
    final public var availability: Availability { get }
    final public var quotaUsage: QuotaUsage { get }     // ← 用量可见，可据此降级
    final public var isAvailable: Bool { get }
    convenience public init()
}
extension PrivateCloudComputeLanguageModel : LanguageModel { }   // 与端侧同一套 session API
```

**建议的三层路由**（在现有 `ModelRouter` 的 `cloud` 档内部再分层）：

```
本地规则 → 端侧 FM → ① PCC（免费、无需 Key、海外可用）
                  → ② 用户自带 Key（PCC 不可用/超限/中国大陆）
                  → ③ 确定性兜底（INV-18）
```

**前提动作（需要你/外部）**：
1. 加入 **App Store Small Business Program**（年收入 <$1M，语账显然符合）；
2. 申请 **Private Cloud Compute entitlement**
   （[Apple 申请表](https://developer.apple.com/contact/request/private-cloud-compute/)）；
3. 实现 `PCCModelsProvider: LLMGateway`，用 `availability` + `quotaUsage` 决定是否走 PCC，
   超限时**如实告知并回落**（不要静默变差）。

**这意味着产品形态的一次升级**：海外用户**不需要申请任何 Key** 就能用上 AI；
中国区仍然自带 Key（PCC 在大陆不可用）。定价文档与付费墙文案都要相应更新
（`ProFeature.cloudAI` 的 `detail` 现在写的是"Key 是你自己的"——PCC 落地后这句话要按地区分叉）。

## 六、App Store Connect 照填清单

### 1. Bundle ID
`com.yuzhang.app`（与 `App/project.yml` 的 `PRODUCT_BUNDLE_IDENTIFIER` 一致）。

### 2. 三个内购商品（ID 必须与代码完全一致）

| 商品 ID | 类型 | 展示名 | 中国区 | 海外 |
| --- | --- | --- | --- | --- |
| `com.yuzhang.pro.yearly` | **自动续期订阅** | 语账 Pro 年付 | ¥68 | $39.99 |
| `com.yuzhang.pro.monthly` | **自动续期订阅** | 语账 Pro 月付 | ¥12 | $9.99 |
| `com.yuzhang.pro.lifetime` | **非消耗型** | 语账 Pro 买断 | ¥168 | $89.99 |

- 年付与月付**必须放进同一个订阅组**（否则用户能同时订两个、被重复收费，
  也拿不到系统的升级/降级按比例行为）。
- 买断是**非消耗型**，`expirationDate = nil` → 界面显示「已购买」。
- 价格用 App Store Connect 的**价格档位**选；App 内一律用 StoreKit 返回的本地化字符串，
  不自己拼（代码已如此）。
- 中国区与海外区**分开设价**（App Store Connect 支持按店面定价）。

### 3. 沙盒测试
App Store Connect → Users and Access → **Sandbox Testers** 建一个测试账号，
在设备「设置 → App Store → 沙盒账户」登录后即可测真实购买链路。

## 七、验证路径（账号已就绪，2026-10-13 实测）

| 步骤 | 状态 |
| --- | --- |
| 签名身份 | ✅ `Apple Development: kerry.chu@icloud.com`，团队 `XC9LAN9MW9` |
| 账号类型 | ✅ **付费** Apple Developer Program（证书 `O=Kerry Chu, OU=XC9LAN9MW9`） |
| 真机安装 | ✅ 已装到 iPhone 15 Pro 并启动（`./scripts/run-device.sh`，已加安装重试） |
| Release 归档 | ✅ `** ARCHIVE SUCCEEDED **` |
| TestFlight 上传 | ⛔ 待一步外部动作（报 `exportArchive Failed to Use Accounts`） |
| 沙盒购买 | ⛔ 待商品创建 + 沙盒测试者 |

### 打通上传的两条路（任选其一）
**A. Xcode 登录 Apple ID** ✅ **已完成**（2026-10-13：`DVTDeveloperAccountManagerAppleIDLists` 已有账号）。
**B. ASC API Key**：App Store Connect → Users and Access → Integrations → App Store Connect API
生成 Key（角色 App Manager），下载 `.p8` 到 `~/.appstoreconnect/private_keys/`，然后：
```bash
YZ_TEAM_ID=XC9LAN9MW9 ASC_KEY_ID=XXX ASC_ISSUER_ID=xxx-xxx \
ASC_KEY_PATH=~/.appstoreconnect/private_keys/AuthKey_XXX.p8 ./scripts/release-testflight.sh
```

> 归档在本机 `build/Yuzhang-*.xcarchive`，凭据就位后可直接
> `xcodebuild -exportArchive -archivePath … -exportOptionsPlist build/ExportOptions.plist`，**无需重建**。

### ⛔ 当前唯一阻塞：App Store Connect 里还没有这个 App 的档案

登录后重试导出，错误从"账号不可用"前进到了下一步：

```
error: exportArchive Error Downloading App Information
  App record with bundle identifier "com.yuzhang.app" not found on App Store Connect.
  Create an app record on App Store Connect, or distribute the app from Xcode, and then try again.
```

**这不是代码或签名问题**——是所有 App 第一次上架都必须先手工建档案，且**只能手工**
（Apple 没有提供创建 app record 的公开 API）。

**照做步骤（约 3 分钟）**
1. 打开 <https://appstoreconnect.apple.com> → **My Apps** → 左上 **+** → **New App**
2. 平台：**iOS**
3. Name：**语账**（若被占用，App Store Connect 里显示名可以不同，Bundle ID 才是关键）
4. Primary Language：**简体中文**
5. Bundle ID：**`com.yuzhang.app`** ← 必须选到这个（下拉里没有就是开发者后台的
   Identifiers 还没建，先建 `com.yuzhang.app` 再回来）
6. SKU：随便一个唯一字符串，例如 **`yuzhang-001`**
7. User Access：Full Access
8. 创建后回到本仓库重跑：
   ```bash
   YZ_TEAM_ID=XC9LAN9MW9 ./scripts/release-testflight.sh
   ```
   这一次 `exportArchive` 就会把包**直接上传**到 TestFlight。

> 提示：重建档案不需要先填完 App 隐私/截图——那些可以在上传之后、提交审核之前补。
> TestFlight 内测只要包上传成功 + 填一个「测试信息」即可。

### ⚠️ 紧随其后的第二个门：本机没有「Apple Distribution」证书

建完档案再跑脚本，很可能撞上签名错误。**这是预期的**，不是你配错了：

| 实测（2026-10-13） | 值 |
| --- | --- |
| 本机 codesigning 身份 | 只有 **1 张**：`Apple Development: kerry.chu@icloud.com` |
| `Apple Distribution` 证书数量 | **0** |
| 归档内 `embedded.mobileprovision` | `iOS Team Provisioning Profile`（**开发**描述文件） |
| 该描述文件有效期 | **2026-10-17**（开发描述文件 7 天一轮，4 天后过期） |
| `get-task-allow` | `true`（开发签名特征，**分发包应当为 false**） |

**原因**：归档用的是开发签名（`SigningIdentity = Apple Development`）。
这本身**不一定是问题**——`xcodebuild -exportArchive` 在导出 App Store 包时
会用分发证书**重新签名**。前提是那张证书存在（或能被自动创建）。

**已做的处理**：`scripts/release-testflight.sh` 的 `exportArchive` 现在带
`-allowProvisioningUpdates`，让 Xcode 自动创建分发证书与 App Store 描述文件。
若仍失败，脚本会按三种报错给出对应修法（缺档案 / 缺分发证书 / 账号未登录）。

**手工兜底**（1 分钟，最稳）：Xcode → Settings → Accounts → 选中团队 →
**Manage Certificates** → 左下 **+** → **Apple Distribution**。

## 八、上线后第一个实验与"什么会推翻这套定价"

**第一个 A/B（固定价格，只变组合）**：年付-only vs 年付+买断 vs 年付+月付。
依据：月付首年留存只有年付一半，BYO-key 用户又偏好永久授权。
**别先测价格**——先测"卖哪个档"，因为它决定的是 LTV 结构而不是单价。

**判据（写下来，免得上线后拍脑袋）**：
- (a) 中国区 ¥68/年 的下载→付费低于 **2.1%（免费增值中位）** → 价格过高，降到 ¥48/年、买断 ¥98；
- (b) 90 天内买断占 Pro 收入 **>40–50%** → 买断在吃掉订阅，提价或从主付费墙撤下；
- (c) **PCC 落地后**（§五）→ 自带 Key 的反对意见消失，**向上重测** ¥98/年 与 $59.99/年。

## 九、诚实标注（哪些是数据、哪些是推断）

- **数据**：中国区竞品价格（App Store 内购页直读 + 少数派交叉核对）、海外价格（官方定价页）、
  RevenueCat 的留存/续订/买断统计、Apple 的佣金公告与 PCC 资格条款。
- **推断（未被数据直接支持）**：语账在 ¥68/年 的转化率；
  "$9.99 比 $4.99 更合适"是基于定位与中位价的推理，**没有语账自己的数据**；
  买断占比的阈值（40–50%）是行业通用经验值。
- **未能取得**：中国区财务类畅销榜排名；Copilot Money / Origin / Cleo / Moneyhub / Fintonic
  官方价格（站点 JS 渲染或被地区重定向）。
