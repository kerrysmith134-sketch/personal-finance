# 语账 · 上架 App Store 就绪度评审（2026-10-16）

评审问题：**要"达到上架 App Store 的标准"，这个仓库还差什么？**

本报告与前一份的分工：[REVIEW-2026-10-13](REVIEW-2026-10-13.md) 回答"规格与代码差多少"；
本报告只回答"**能不能提交、能不能过审、上线会不会崩**"。所有结论都指到文件/行号或命令输出，
凡未验证的一律标注「未确认」。

**证据标注约定**：`实测` = 我在这台机器上跑命令/解包得到；`读码` = 直接读源码；
`子代理` = 由并行子代理报告、我抽查过关键点；`未确认` = 无权威依据，需人工向 Apple 确认。

**配套文档**：Apple 2026 年现行硬性要求的逐条原文与来源清单见
[docs/28-appstore-2026-requirements](../28-appstore-2026-requirements.md)（含 14 项明确标注的"未确认"，
不要当结论用）。

---

## 0. 一页结论

**代码与测试的成熟度已经明显高于"能上架"这条线（1,353 个测试函数、出网面被测试钉死、
隐私承诺做到可举证）。真正卡住你的是三类与代码质量无关的事：**

| 闸门 | 现状（均有证据） | 结论 |
| --- | --- | --- |
| **G1 账号** | 归档里的描述文件是 **7 天期开发描述文件**（`实测`：2026-10-10 签发 / **2026-10-17 到期**、`get-task-allow=true`、绑定 1 台设备、无 `beta-reports-active`）；本机 `security find-identity` = **0 valid identities** | 🔴 **免费 Personal Team**，无法创建分发证书 → 今天不可能上架 |
| **G2 归档/上传** | 构建号自增被 `Info.plist` 字面量吃掉（产物 `CFBundleVersion=1`，`实测`）；`release-testflight.sh` 的 archive 调用**缺** `-allowProvisioningUpdates`（`读码`） | 🔴 修完 G1 后**第一次上传就会失败**（版本号重复） |
| **G3 审核** | 付费墙**零条款链接**、首启页联网口径写错、语音识别没开"仅端侧"却写着"音频不上传"、Release 包带 22 个调试开关（含 `debugPro` 白拿 Pro） | 🔴 至少 4 条必修 |
| **G4 区域** | 中国区：App 备案 0 进度、AI 生成内容标识缺失、无数据出境章节 | 🔴 先只发非中国区 |

**已经在做对、不用返工的部分**（`实测`）：隐私清单随包且申报项与代码一致、零第三方依赖、
零 IDFR/ATT、图标 1024×1024 无 alpha、`UILaunchScreen` 满足 iOS 27 启动屏新规、
`ITSAppUsesNonExemptEncryption=false` 与加密实际使用一致、删除全部数据有真实实现。

**先做这四件事**（今天，不花钱）：
1. `sudo xcodebuild -license accept` + `./scripts/gate.sh` 拿可信基线（本会话跑不了，见 §1.2）；
2. **决定 PCC（Apple 免费云端模型）是"挂到用户开关下"还是"改写文案"**（§3 B4：这一条决定
   App Privacy 怎么答、三处文案怎么改、隐私政策怎么写）；
3. **给语音识别设 `requiresOnDeviceRecognition = true` 并加能力降级**（§3 B7：10 行代码，
   否则"音频不上传"这句话是假的）；
4. **决定 iPad 策略 —— 建议直接改 iPhone-only**（§4 R4，省掉方向适配 + iPad 截图 + 窗口缩放三件事）。

---

## 1. 证据与局限

### 1.1 本次拿到的一手证据

| 动作 | 结果 |
| --- | --- |
| 静态审查 | App 层 12 文件 + 7 个模块全读；权限 API、出网点、加密、必需理由 API、强解包、条件编译、本地化、调试开关逐项正则检索 |
| 归档字节级解包 | 签名链、`embedded.mobileprovision`（用捆绑 Python 手工切出 CMS 载荷解码）、包内 `Info.plist`、`PrivacyInfo.xcprivacy`、图标切片 |
| 资源实测 | 图标三变体 `1024×1024 / RGB / 无 alpha`；`AppIconPreview` 为 96/192/288 px |
| SDK 交叉验证 | 在 `iPhoneOS.sdk` 的 `FoundationModels.swiftinterface` 里确认 `PrivateCloudComputeLanguageModel` / `quotaUsage` / `availability` 真实存在（iOS 27.0+） |
| 门禁语义 | 故障注入复现 `gate.sh` 的 `set -euo pipefail` 行为（结论见 §6.1） |
| 测试规模 `实测` | **1,353** 个 `func test*`、**169** 个 `XCTestCase`、**3,546** 条断言 |
| 外部政策原文 | 直接抓 Apple 文档 JSON：TN3208（启动屏）、TN3192（iPad 全屏键弃用） |

### 1.2 本次**不能**证明的（环境限制 → 必须你复验）

```
xcodebuild ... build        → exit 69  You have not agreed to the Xcode license agreements
swift --version / xcrun     → 同上
python3（系统）             → 同上（改用捆绑 Python 绕过）
security find-identity -p codesigning → 0 valid identities found
command -v xcodegen         → 未找到（Homebrew 里也没装）
```

即：**本会话无法构建、无法跑测试、无法签名**。`xcodebuild -version` 能跑（Xcode 27.1），
但一切实际构建动作被许可检查挡住；`Xcode.app/Contents/Developer/usr/bin` 里缺 `swiftc`，
工具链本体（`XcodeDefault.xctoolchain`）完整 → 看起来 Xcode 在 2026-10-16 19:02–19:04 被就地更新过。

**所以"839 用例全绿"这个结论本轮未被独立复验**。请在本机执行（只看退出码）：

```bash
sudo xcodebuild -license accept
brew install xcodegen
./scripts/gate.sh; echo "gate exit=$?"
```

⚠️ 两个副作用提醒：
- `release-testflight.sh` 里有 `rm -rf build`，**会删掉现有归档与 dSYM**（`实测` 路径
  `build/Yuzhang-202610131054.xcarchive`，19.9 MB dSYM 是符号化凭据）。要留证据先备份。
- 设备上现有开发构建的签名 **2026-10-17 到期**（明天），到期后需重跑 `run-device.sh`。

---

## 2. 上架闸门矩阵

| 闸门 | 判据 | 现状 | 谁来做 |
| --- | --- | --- | --- |
| **G1 账号与证书** | 付费 Apple Developer Program（$99/年）+ Apple Distribution 证书 | ❌ 免费 Personal Team（7 天描述文件，`实测`） | 你（外部，1–3 天） |
| **G2 归档与上传** | `archive` → `exportArchive` → ASC | ⚠️ 脚本齐全且写得细，但有两处 bug（§4 R2/R3 与 §4 R1） | 代码（今天可修） |
| **G3 审核通过** | 3.1.2 / 5.1.1 / 5.1.2(i) / 4.3(b) / 2.1 | ⚠️ 至少 3 条必修（§3） | 代码 + 材料 |
| **G4 区域分发** | 中国区：工信部 App 备案 + AI 标识（+ 可能的生成式 AI 备案） | ❌ 0 进度 | 你（外部，周期最长） |

### 2.1 关于"是否已有付费账号"的文档矛盾（已由证据解决）

- `README.md:82`：TestFlight「需 Apple 开发者账号——这是……总闸门」（= 还没有）
- `App/YuzhangApp/StoreKitSubscriptionStore.swift:6-9`：「本机账号是**付费** Apple Developer Program」
- `docs/19:59` 又写"当前为免费 Personal Team"

**`实测` 结论：README 对，注释错。** 归档内描述文件实测：

```
Name                 = iOS Team Provisioning Profile: com.yuzhang.app
TeamName             = Kerry Chu
CreationDate         = 2026-10-10 06:37:17
ExpirationDate       = 2026-10-17 06:37:17      ← 7 天有效期 = 免费账号特征
ProvisionsAllDevices = None
ProvisionedDevices   = 1 项
get-task-allow       = True                      ← 开发签名
beta-reports-active  = None                      ← 不是 App Store 描述文件
```

`Office` 归档签名链是 `Apple Development: kerry.chu@icloud.com`。
**免费账号既不能创建 Apple Distribution 证书，也不能建 App Store 描述文件 —— 这是物理闸门，
只能买账号；买完之后 `release-testflight.sh` 才有意义。**

---

## 3. 🔴 上架阻塞（修完才能提交）

### B1. 付费墙没有条款链接、没有续期披露 → Guideline 3.1.2 必拒（概率最高）

**证据**（`读码`）
- `App/YuzhangApp/Screens.swift:1739-1829` 付费墙全文：功能清单、商品按钮、
  `Button("恢复购买")`（`:1810`）、一句"可随时在系统设置里取消"（`:1813`）。
  **在该文件内检索 `隐私政策 / 用户协议 / LegalText` → 0 命中**。
- 条款文本存在（`Sources/YuzhangProduct/LegalText.swift`），入口在"我的 → 关于"
  （`MeScreen.swift:664-670`），**但不在购买流程里**。
- 检索 Apple 标准 EULA 链接 → 未命中。

**为什么必拒**：3.1.2 要求订阅购买页出现：**标题、时长、价格、Terms of Use (EULA) 链接、
Privacy Policy 链接、恢复购买**。这是订阅类 App 最高频的拒审理由，典型原文：
*"A functional link to the Terms of Use (EULA)… was not found in the app."*

**修复（约 1 小时）**：付费墙尾部加两个 `Link`（或复用离线组件 `LegalDocumentScreen`，
`Screens.swift:1636` 起）+ 一句自动续期披露；ASC 元数据里同步填 EULA 与隐私政策 URL。

### B2. 隐私政策 URL / 支持 URL / 版权 全空

**证据**（`子代理`+`读码`）：`docs/22:15-18` 三处均标 ⚠️ 外部；`docs/20:20` 只有"复制到静态页面"
的指示；全仓库无任何公网 URL 草稿（`LegalText` 是纯文本）。⚠️ 仓库 remote 是 **gitee**（`.git/config`），
不要按 docs/20 的 GitHub Pages 路径走。

**修复**：建静态页 → 放 `LegalText.privacyPolicy` 全文（先修 §3 B3 的矛盾）→ 另建 `/terms` →
ASC 填隐私政策 URL / 支持 URL / 版权（与备案主体一致）。

### B3. 用户点"同意"的那一页，联网口径是错的 → 5.1.1 / 2.3

**证据**（`读码`，四处口径互不一致）

| 位置 | 写的 | 实际 |
| --- | --- | --- |
| `LegalText.swift:38`（政策正文） | "只有**四种**情况"，但正文只编号 1)/2)/3) | 4 种能力（PCC / 自填 Key / 百度 OCR / 汇率）挤在 3 条编号里 |
| `OnboardingView.swift:88`（**首启同意页**） | "只有**两种**情况会联网：云端 AI；汇率" | 漏掉**百度 OCR 图片上传**与 **PCC** |
| `Entitlements.swift:132`（付费墙"免费就有"） | "数据只存本机，**不联网、不上传**" | 同页 Pro 清单就含云端 AI |
| `YuzhangApp.swift:710-715`（我的 → 联网状态） | 只看 `cloudAIEnabled`，未开云 AI 即回"当前不联网" | **百度 OCR 开着时仍显示"不联网"** |

**缺口根源**：一致性门禁 `SourceHygieneTests:108` 只校验 `LegalText.privacyPolicy` **正文**，
**不覆盖首启页/付费墙/联网状态三处用户可见文案** —— 所以它们漂移了没人管。

**修复**：三处文案统一为"账目只存本机、默认离线；联网功能可选且逐项开关"；
`networkUsageSummary` 真正枚举出网点；**并把门禁扩到这三处**（否则下次还会漂移）。

### B4. PCC 通道不受用户开关约束 → "默认关闭"这个承诺在代码里没实现

**证据**（`读码`，这是本次最需要你决策的一条）

```swift
// YuzhangApp.swift:1167-1179
private func buildAgentGateway() -> (any LLMGateway)? {
    if let pcc = buildPCCGateway() { return pcc }   // ← 不检查 cloudAIEnabled
    return buildCloudGateway()                       // ← 这里才有 guard cloudAIEnabled（:1204）
}
private func buildPCCGateway() -> (any LLMGateway)? {
    let probe = PCCModelsProvider()
    guard probe.availability.isAvailable, let store else { return nil }   // ← 仍不看用户开关
    ...
}
```

调用点（`读码`）：`:1062` / `:1379` `TransactionAgent(gateway: buildAgentGateway(), …)`（**记账主链路**）、
`:1906` `ReceiptInterpreter(gateway: buildAgentGateway())`（**小票文本**）、`:1977`、
`:3289` Ask 路径的条件是 `cloudAIEnabled || PCC 可用`（**只看 PCC 可用性**）。

**准确表述（重要，别夸大）**：PCC 需要 `com.apple.developer.private-cloud-compute` entitlement，
而工程**没有 entitlements 文件**（`project.yml:33-34` 注释掉了）→ **今天的产物里 PCC 实际不可用，
数据不会真的外发**。但代码里已经写好了"只要系统说 PCC 可用就用"的默认路径，
**一旦你按计划补上 entitlement，就会在用户从未开启任何 AI 开关时把用户原话/小票文本送出设备**，
而 App 内文案仍显示"默认关闭 / 当前不联网"。这是一颗对着自己合规叙事的定时炸弹。

**两个可选修法**
- 方案 1（推荐，改动最小）：`buildPCCGateway()` 加 `guard cloudAIEnabled`；四处文案统一为
  "五处出网、全部默认关闭"；重跑 `SourceHygieneTests`。
- 方案 2：承认 PCC 按需可用，改写首启页/付费墙/隐私政策/`docs/19:15`，并在首启明示。
  这样 App Privacy 仍可主张"不收集"（Apple 不保留、我方无访问权），但必须写清楚。

同时修 `YuzhangApp.swift:1905` 那条已经与现实不符的注释（"只有用户开启了云端 AI 才会走这一步"）。

### B5. 中国区：App 备案 + AI 生成内容标识，零进度

**证据**（`子代理`+`读码`）：`docs/07:7-19` 九项全未勾选（商标检索、名称可用性、域名、软著、ICP、
算法备案、PIPIA）；`LegalText.swift:85-86` 的联系方式是空指代（"通过 App Store 页面提供的联系方式"），
**中国区（PIPL 处理者身份）与欧盟（GDPR 控制者身份）都不合格**。

**外部硬要求（`子代理`检索 2026 现行）**：工信部 App 备案全面强制（分发平台不得为未备案 App 提供分发）；
《人工智能生成合成内容标识办法》2025-09-01 施行 → 第七条要求分发平台在审核时核验 AI 标识材料，
显式标识（第四条）+ 隐式标识/元数据（第五条）均强制。

**建议**：中国区首发**只上"端侧、输入→输入′、效率工具型"**路径（REVIEW-2026-10-13 §4.4 的判断是对的），
云能力后置；今天并行启动备案与商标（唯一不可压缩的长周期项）。

### B6. 本机无法归档：0 个签名身份 + 缺 xcodegen

`实测` `security find-identity -v -p codesigning` → `0 valid identities found`；
`command -v xcodegen` → 未找到（而 `release-testflight.sh:22` 会直接 `fail`）。
`run-device.sh` 同样依赖 xcodegen。**动作**：买账号 + `brew install xcodegen`，并把后者写进 README 的
"提交前必跑"。

### B7. 语音识别没开"仅端侧"，而三处文案都写着"音频不会上传"

**证据**（`读码`+`实测`，我亲自核对过，**冲突已解决**）

```swift
// Sources/YuzhangProduct/SpeechInput.swift:210-212
let bufferRequest = SFSpeechAudioBufferRecognitionRequest()
bufferRequest.shouldReportPartialResults = true      // ← 只有这个
// 全仓库检索 requiresOnDeviceRecognition / supportsOnDeviceRecognition → 0 命中
```

而三处文案都做了更强的承诺：

| 位置 | 原文 |
| --- | --- |
| `App/YuzhangApp/Info.plist` `NSSpeechRecognitionUsageDescription` | "用于把你说的一句话转成文字记账，**音频不会上传**" |
| `Sources/YuzhangProduct/LegalText.swift:62-63`（隐私政策第四节） | "语音在设备端转成文字，**音频不上传**，也不长期保存" |
| `docs/22:66`（审核备注） | "音频在设备端转文字、不上传" |

**为什么是阻塞级**：`SFSpeechAudioBufferRecognitionRequest` 未设 `requiresOnDeviceRecognition = true` 时，
系统**可以**把音频送 Apple 服务器识别 → 这三处声明与"不收集数据"的口径都可能失真，
触及 5.1.1（披露须准确）与 2.3（元数据须准确）。同时它构成**第 5 条出网路径**
（系统中介，与 PCC 同类），而 `testNetworkSurfaceIsPinnedToTheDeclaredCalls` 只钉住了 4 条。

**修复（约 10 行）**
1. `bufferRequest.requiresOnDeviceRecognition = true`；
2. 用 `recognizer.supportsOnDeviceRecognition` 做能力判断，不支持时**明确降级**为文字输入并告知用户
   （而不是静默用自己的服务器识别，也不是直接坏掉）；
3. 把这条加进出网清单与一致性门禁（否则第 6 条出网还会漏）。

> 这条与 B3/B4 是同一个病根：**文案承诺的能力，代码里没有实现或没有兜住**。
> 三处都属于"改几行代码 + 补一条门禁"的级别，但都属于审核会直接问到的题。

---

## 4. 🟠 高风险（大概率被退回/被拒，或上线即痛）

### R1. Release 包里带 22 个调试开关，其中 `debugPro` 直接解锁 Pro

**证据**（`读码`+`实测`）
- `YuzhangApp.swift:637-643`：`effectiveEntitlement` 里
  `if UserDefaults.standard.bool(forKey: "yuzhang.debugPro") { return .pro(expiresAt: nil, …) }`
  → **免订阅解锁全部 Pro**，被 `allows(_:)`（`:602-604`）与订阅状态文案（`:701-707`）消费。
- `:1091-1129` `runDebugHooks()`：注入假账目（样例商户"川味小馆"等）、自动确认入账、打开付费墙。
- `:1339-1345` `debugBaiduCredentialsPath`：从**任意路径**读 JSON 当百度密钥。
- `:1849-1862` `debugDumpReceiptText`：把**小票 OCR 原文与金额**写到**任意路径**。
- `实测` 全仓库 `#if DEBUG` 命中 **0 处**（唯一条件编译是 `canImport(FoundationModels)`/`os(iOS)`）
  → 上述全部进 Release 包；`debug*` 键共 **22 个**。
- `docs/24:168` 只写了"上架前确认它是 false 或不存在"，**没有任何自动检查**。

**风险**：2.3.1（隐藏/未文档化功能）+ 收入漏洞 + 审核员读代码时的负面证据。
**修复（1 小时）**：`debugPro` / `runDebugHooks` / `debugBaiduCredentials` / `debugDumpReceiptText`
包进 `#if DEBUG`；或加一条静态门禁"Release 不得读 `yuzhang.debug*`"。

### R2. 构建号自增是死代码 → 第二次上传必失败

**证据链**（`实测`，闭合）
- `App/project.yml` 设 `MARKETING_VERSION 1.0.0` / `CURRENT_PROJECT_VERSION 1`，生成的 pbxproj 同值。
- `App/YuzhangApp/Info.plist:15-18` **硬编码** `CFBundleShortVersionString=1.0`、`CFBundleVersion=1`。
- 归档产物实测：`1.0` / `1` → **字面量赢，构建设置被忽略**。
- 而 `release-testflight.sh:52,67` 依赖 `CURRENT_PROJECT_VERSION="$BUILD_NUM"` 自增。
  （归档目录名 `Yuzhang-202610131054` = 脚本第 48 行的时间戳、`build/ExportOptions.plist` 的 teamID
  = 脚本第 86 行写入值 → **这个归档就是该脚本产出的**，产物构建号仍是 1。）

**后果**：每次都是 build 1 → ASC 报 `ITMS-4238`（版本必须递增）→ **第一次能传、第二次传不上**。
**修复**：Info.plist 改成 `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)`，并统一 1.0 与 1.0.0。

### R3. `release-testflight.sh` 的 archive 调用缺 `-allowProvisioningUpdates`，且会删掉历史归档

**证据**（`读码`）：脚本第 95-98 行注释声称"同理，归档时也带着它（见上方 archive 调用）"，
但第 60 行的 `xcodebuild archive` **没有** `-allowProvisioningUpdates`（只有 exportArchive 与 run-device 有）。
今天能归档只是因为缓存了那张 **2026-10-17 到期**的 7 天描述文件；过期或换机器即失败。
另：`rm -rf build` 会连历史 archive 与 dSYM 一起删。

**修复**：archive 调用补 flag；把 `rm -rf build` 改成"按构建号新建目录，保留最近 N 个归档"。

### R4. iPad：声明支持 iPad，但只有竖屏、零 iPad 布局，且 iOS 27 已取消逃生通道

**证据**
- `App/project.yml:65` `TARGETED_DEVICE_FAMILY: "1,2"`（pbxproj 同值；归档实测 `UIDeviceFamily=[1,2]`）。
- `App/YuzhangApp/Info.plist:35-38` 只有 `UIInterfaceOrientationPortrait`，**无** `~ipad` 键，
  **无** `UIRequiresFullScreen`。
- `实测` 全仓库 `NavigationSplitView | horizontalSizeClass | userInterfaceIdiom` → **0 命中**；
  根视图是 4-Tab `TabView`（`YuzhangApp.swift:3461-3475`）。

**Apple 官方原文（`实测` TN3192）**：「Starting in iOS 27 and iPadOS 27, `UIRequiresFullScreen` no longer
opts your app out of resizing on either platform. Instead, the system resizes your app's scene discretely.」
迁移清单三条：①有启动屏 ②**支持全部界面方向** ③Info.plist/构建设置里**不含** `UIRequiresFullScreen`。
`prefersInterfaceOrientationLocked` 只是"偏好"，系统明确不保证遵守。

**结论与建议**：上传**不一定**被 ITMS-90474 拒（该错误码的 2026 现行状态 `未确认`，
`子代理`检索未获官方依据），但**系统会强制缩放你的场景、ASC 会提示"soon be required 支持全部方向"**，
竖屏-only 的 iPhone 布局在 iPad 上必然拉伸/错位。
→ **v1.0 改 iPhone-only（`TARGETED_DEVICE_FAMILY: "1"`）**：成本最低，同时免掉
方向适配、窗口缩放适配、iPad 截图三件负担。要做 iPad 就补齐四方向 + 自适应布局。

### R5. 付费墙承诺的 3 项 Pro 功能，只有 1 项真正有门控

**证据**（`实测` 全仓库检索）
- `FeatureGate.requiresSubscription` 恒 true（`Entitlements.swift:115-140`），付费墙列 3 项：
  云端 AI、高级分析、小票智能判读。
- 实际校验点只有 **3 处**：`Screens.swift:126` 与 `YuzhangApp.swift:4624` 校验 `.advancedAnalysis`；
  `MeScreen.swift:960` 只**显示**一张 `ProLockedCard(feature: .cloudAI)`。
- **`MeScreen.swift:972-975` 的"开启云端 AI" Toggle 没有被 `.disabled`** → 免费用户仍可打开并使用；
  **`receiptAI` 在 App 内 0 个校验点**（`grep receiptAI App/` 只有定义与 1 条单测）。
- Ask 路径的 agentic 分支（`:3289`）条件里**没有**任何权益判断。

**风险**：付费墙的描述与"你买到的东西"不一致（3.1.2 意义上属于误导性描述；同时是实打实的收入漏洞）。
**修复**：把 `allows(.cloudAI)` / `allows(.receiptAI)` 接到真实调用点；锁定态下禁用相关 Toggle；
并补一条门禁"每个 `ProFeature` 必须有真实校验点"。

### R6. 订阅生命周期不全：无 `Transaction.updates`，宽限期恒 false

**证据**（`读码`）：`StoreKitSubscriptionStore.swift` 全局检索 `Transaction.updates` → **0 命中**；
只有 `currentEntitlements`（`:63`）与 `AppStore.sync()`（`:96`）；`isInGracePeriod` 在 `:69/:90`
**恒为 `false`**。刷新时机只有 bootstrap（`YuzhangApp.swift:1068`）、进付费墙（`Screens.swift:1823`）、
点恢复购买（`:1810`）；`scenePhase` 变化只落盘（`YuzhangApp.swift:3498-3503`）。
**后果**：别的设备购买、家庭共享、退款撤销、续期失败进宽限期，都要重启才发现 → 付了钱没解锁 = 一星 + 退款。
**修复**：常驻 `for await update in Transaction.updates` + `scenePhase == .active` 刷新；
用 `expirationDate`/`revocationDate` 推导宽限期。

### R7. 商品未配置时，付费墙显示开发者口吻的文案 → 2.1

**证据**（`读码`）：`Screens.swift:1789-1791` 「暂时没有可订阅的商品（**可能是还没配置或未登录 App Store**）」。
审核员看到会觉得 App 没做完；而 Pro 里的 AI 正是产品卖点，点不到就会写进审核报告。
**修复**：订阅商品与 App 同批提交并保持可购；文案改成用户视角；审核备注说明"核心记账永久免费，AI 为可选订阅"。
（另：空态下"恢复购买"按钮仍可点，`Screens.swift:1810`，建议一并禁用。）

### R8. 小票原图全量解码进内存 → 大图 OOM

**证据**（`读码`）：`YuzhangApp.swift:3643-3649` `PhotosPicker` → `loadTransferable(type: Data.self)`
→ `submitReceipt(imageData:)`，原图直接解码；`Screens.swift:1187-1198` 详情页再 `UIImage(contentsOfFile:)`。
**修复**：入口用 `CGImageSourceCreateThumbnailAtIndex`（`kCGImageSourceThumbnailMaxPixelSize: 2048`）
下采样后再给 Vision/百度；详情页共用缩略图。

### R9. Spotlight 把金额写进系统索引，用户毫不知情

**证据**（`读码`）：`App/YuzhangApp/SpotlightIndex.swift:38-55`，`attributes.title = [merchant, amount]`，
`contentDescription` 含类型/分类/日期/备注，`keywords` 含金额与备注，上限 3,000 条。
**风险**：敏感财务数据进系统搜索结果（锁屏搜索、Siri/聚焦）；App 内无告知、无开关。
**修复**：加"在系统搜索里显示账目"开关（默认开、可关，关闭调已存在的 `SpotlightIndex.clear()`），
并在隐私政策与"隐私事实"页写一行。

### R10. 照片权限：需真机确认（**大概率是误报**）

`YuzhangApp.swift:3627` 用的是 `PhotosPicker(…, photoLibrary: .shared())`，`Info.plist` 无
`NSPhotoLibraryUsageDescription`（`实测`）。按 Apple 文档 `PHPickerViewController` 在独立进程取图、
**不需要**相册授权，所以我倾向判定**不需要这个 key**；但 `photoLibrary: .shared()` 这个变体存在争议
（两位子代理都标了风险）。**动作（30 秒）**：Release 包真机点一次"小票 → 选图"，
既不崩也不弹权限即确认无需 key。

---

## 5. 🟡 质量与体验（影响评分、留存与转化）

| # | 问题 | 证据 | 建议 |
| --- | --- | --- | --- |
| Y1 | **真机冷启动首帧 12,289 ms**（目标 <1,500 ms） | `docs/24:176-192`（Debug、首装首启；`store-open` 1,709 ms） | 用 `YZ_RELEASE=1 ./scripts/run-device.sh` 复测 Release；把"Release 真机首帧"做成发布门禁。12 秒首启足以让人直接卸载 |
| Y2 | 无障碍覆盖低 | 固定字号 19 处（11–16pt）；`reduceMotion` 0 命中；`accessibilityLabel` 11 处 | 换语义字体、接 `accessibilityReduceMotion`、录音/发送补 label。**不强制**，但 Apple 提供 Accessibility Nutrition Labels，成本低、口碑好 |
| Y3 | 全中文硬编码，主语言会被判成英文 | 无 `.lproj`/`.xcstrings`；包内实测 `CFBundleDevelopmentRegion=en` | 设 `CFBundleDevelopmentRegion=zh-Hans` + `CFBundleLocalizations=["zh-Hans"]`（`子代理`：官方为手工本地化准备了该键）+ ASC Primary Language 选简体中文 |
| Y4 | 明文 Key 兜底路径仍在 | `YuzhangApp.swift:1360-1365`；界面有橙色告知（`MeScreen.swift:1051-1057`）；而政策 `LegalText.swift:34` 承诺"密钥只存 Keychain、不随备份" | 政策补一句例外，或改为"写不进钥匙串就不保存 + 明确报错" |
| Y5 | 数值输入溢出会 trap | `YuzhangApp.swift:3387-3391` `Int(yuan * 100)`，`yuan` 来自 `MeScreen.swift:139-141` 的 `Int64(bufferInput)`（19 位数字可触发） | 统一 `multipliedReportingOverflow` + 上限校验与提示 |
| Y6 | 无崩溃/性能可观测性 | 无任何 SDK（这是**优点**，但线上崩溃你完全看不见）；`YuzhangLog.info` 内部是 `print` 且默认关闭 —— Release 里既进不了统一日志也不落盘 | 用 **MetricKit**（系统框架，不破坏"不收集数据"口径）+ "我的 → 导出诊断" |
| Y7 | App 层 9,576 行**零测试** | `project.yml` 无 test target，scheme 的 `<Testables>` 为空 | 至少 3 条 UI 冒烟（首启→记一笔→账本）+ 1 条 StoreKit 测试 |
| Y8 | 无 `.storekit` 配置文件 | `find . -name '*.storekit'` → 0 | 加一个，否则购买/恢复/退款只能等 TestFlight 才验 |
| Y9 | 定价/商品文档互相矛盾 | `docs/21:55` ¥38/年 + ¥88 买断；`docs/23:184-186` ¥68/年 + ¥12/月 + ¥168 买断（并明写"不要上 ¥38"）；`docs/20/22` 只列 2 个商品而代码有 3 个 | 收敛为唯一一张表，与代码常量同源 |
| Y10 | 图标脚本不可重跑 | `scripts/genicon.swift:165-167` 输出 `icon-light-1024.png`，但 `Contents.json` 引用 `icon-light.png` | 统一文件名，否则重新生成图标会静默不生效 |
| Y11 | 用户可见的开发者口吻 | `Screens.swift:1790`；关于页直接显示"首帧 12289 ms"（`YuzhangApp.swift:49-52`） | 改成用户视角 |
| Y12 | 用户自填 baseURL 无 scheme 校验 | `Sources/YuzhangAI/OpenAICompatibleProvider.swift` 无 https 校验；ATS 会静默拦 http | 校验并要求 https，给人话错误 |
| Y13 | 账本/小票目录未声明数据保护与备份策略 | `实测` `isExcludedFromBackup`/`FileProtection` → 0 命中 | 显式声明"随备份"是有意选择（政策已披露） |
| Y14 | AI 生成内容无显式/隐式标识 | 全仓库检索 `AI 生成/显式标识/水印` → 只命中调研段落；UI 仅一处"措辞由云端 AI 组织"（`YuzhangApp.swift:4137`） | 中国区首发前给 AI 输出加显式标识；政策补"数据出境"章节 |
| Y15 | 仓库无 LICENSE | `实测` 根目录无 | 若要开源/半开源，补一个 |
| Y16 | 关键词只用 34/100 字符且含"理财" | `子代理`实测 docs/22:14 | 换成"账单、导入、报销、AA、月度预算、导出、隐私"；"理财"与项目自身的定位纪律冲突（`docs/07:26`） |

---

## 6. 工程与发布链

### 6.1 `gate.sh`：判定为**可靠**，但有两处可以更好

`scripts/gate.sh:7` 是 `set -euo pipefail`，所以 `swift build 2>&1 | tail -3` **会**把构建失败传出来
（`pipefail` 取管道里最后一个非零状态）。我做了故障注入复现（在 /tmp 副本上）：
build 失败 → exit 1；test 失败 → exit 1；xcodebuild 失败 → exit 65，**全部正确 fail-fast**。
本机真实运行 → `exit 69`（Xcode 许可错误），**这是环境问题，脚本行为正确**。

两个真实的小洞（`子代理`实证）：
1. **假红**：`swift test … | grep -E "…" | tail -3`，当输出格式变化导致 grep 无匹配时返回 1 → 全绿也报失败；
2. **假绿**：`Executed 0 tests, with 0 failures` 会一路打印"== 门禁通过 =="。

建议：把 `swift test` 输出先落日志，再断言"`Executed N tests` 且 N ≥ 1300 且 `with 0 failures`"；
xcodebuild 那步改成"先判退出码，失败再 tail 日志"（现在 `tail -3` 会把真正的 error 行截掉）。
另：**gate.sh 从不构建 Release/归档，也从不跑 `xcodegen generate`** —— 它测的可能是漂移过的旧工程。

### 6.2 CI：绿灯对发版没有证明力

**证据**（`读码`）：`.github/workflows/ci.yml` 只有 `swift build -v` / `swift test -v` /
一次 `-strict-concurrency=complete` 构建；`runs-on: macos-15`、`xcode-select … Xcode_16.* || true`。
**没有 `xcodegen generate`、没有 `xcodebuild`** → App target（9,576 行）在 CI 里从未被编译；
而 `App/yuzhang.xcodeproj` 被 `.gitignore` 的 `*.xcodeproj` 排除 → 干净克隆下连工程都没有。
`benchmark.yml` 则有一条真实的 pipefail 病：`swift test --filter … | tail -20`，
GH Actions 默认 `bash -e {0}`（**无 pipefail**）→ step 退出码取 tail 的 0，失败被吞。

**修复**：加 `ios` job（`brew install xcodegen` → `xcodegen generate` → 模拟器 +
Release device 构建 `CODE_SIGNING_ALLOWED=NO`）；去掉 `|| true`；升级 runner/Xcode；
`benchmark.yml` 加 `shell: bash -o pipefail {0}`。上架前再加一条可手动触发的"归档成功"job。

### 6.3 其他工程事实

| 项 | 现状 | 结论 |
| --- | --- | --- |
| 外部依赖 | `实测` 零外部依赖（`Package.swift` 无 `.package(url:)`；`YuzhangData` 是系统 `SQLite3` 薄封装） | ✅ 供应链风险极低（README:42 写"GRDB 实现"是过期描述） |
| 迁移 | `Sources/YuzhangData/Migrations.swift` `latestVersion = 18`，`PRAGMA user_version` 驱动、幂等 | ✅ 但 `Migrations/` 目录只有 `001_initial.sql`，002–018 只在代码字符串里 → 目录名有误导性 |
| Release 构建 | `DEBUG_INFORMATION_FORMAT=dwarf-with-dsym`、`-O`、产物已剥离 `__debug_info`、dSYM 19.9 MB、`uploadSymbols=true` | ✅ |
| 归档入仓库 | `build/` 已在 `.gitignore` | ✅（但脚本会 `rm -rf build`） |
| `.gitignore` 忽略 `Package.resolved` | 现在无依赖所以无害，一旦引入依赖即失去可复现性 | 🟠 建议不再忽略 |
| 截图素材 | `实测` 仓库内只有测试用小票图，**无任何 App Store 截图** | 🔴 上架前必做（6.9" 一套；若保留 iPad 再加 13"） |
| 版本双源 | `project.yml`(1.0.0/1) vs `Info.plist`(1.0/1) | 🟠 见 R2 |

---

## 7. 2026 年外部硬性要求（本轮检索核实）

| 项 | 现行要求 | 对本项目 |
| --- | --- | --- |
| SDK 底线 | 2026-04-28 起必须 **Xcode 26+ / iOS 26 SDK+**；最低部署目标门槛是 **iOS 13**（2026-09-09 起） | ✅ **已满足**（Xcode 27.1、iOS 18 部署目标） |
| 启动屏 | 用 iOS 27 SDK 构建时，ASC 校验 Info.plist 必须含 `UILaunchStoryboardName` / `UILaunchStoryboards` / `UILaunchScreen` / `UILaunchScreens` 之一，否则 `ITMS-90870` | ✅ **已满足**（`Info.plist` 有 `UILaunchScreen`；我直接核对了 [TN3208](https://developer.apple.com/documentation/technotes/tn3208-preparing-your-apps-launch-screen-to-meet-app-store-requirements) 原文，四个键存在其一即可，空 dict 合法） |
| iPad / 全屏键 | `UIRequiresFullScreen` 自 iPadOS 26 弃用；**iOS 27 起不再豁免缩放** | 🟠 见 R4 → 建议 iPhone-only（[TN3192](https://developer.apple.com/documentation/technotes/tn3192-migrating-your-app-from-the-deprecated-uirequiresfullscreen-key)） |
| 隐私清单 | 用到"必需理由 API"就必须申报（UserDefaults 属于），否则 ASC 拒绝上传 | ✅ 已申报 `UserDefaults/CA92.1`；我另核对了文件时间戳/启动时间/磁盘空间类 API → 均未使用 |
| 订阅披露 | 3.1.2：标题、时长、价格、**EULA 链接**、**隐私政策链接**、恢复购买 | 🔴 见 B1 |
| 第三方 AI 共享 | 5.1.2(i)：与第三方（含第三方 AI）共享个人数据前必须**清晰披露并获得明确许可** —— **与有没有服务器无关** | 🟠 现在只有"开关"+一段说明，需要点名第三方（用户自选的模型服务商 / 百度云）并做成明确的同意与可撤回 |
| 年龄分级 | 新体系 **4+/9+/13+/16+/18+**（12+/17+ 已移除）；问卷已须重答，逾期会挡住更新提交 | 🟠 需按新问卷逐项作答并留档；本项目预计 4+ |
| 类别饱和 | 4.3(b)（2026-06-08 补充示例）——记账是典型饱和类别 | 🟠 描述与截图必须突出差异化（"可审计""不卖数据""中文口语记账/账单导入"），否则有被按 spam 处理的风险 |
| 中国区 | 工信部 App 备案（强制）；《人工智能生成合成内容标识办法》2025-09-01（显式+隐式标识）；生成式 AI 备案适用性 `未确认` | 🔴 见 B5 |
| 金融合规 | 5.1.1(ix) 高度受监管领域 / 3.2.1(viii) 金融服务资质；避免理财、投资、收益预测类文案 | ✅ 政策已写明"不构成投资/税务/法律/会计/消费建议"（`LegalText.swift:70,100-102`）；⚠️ 关键词里的"理财"建议去掉 |
| 无障碍/本地化 | 无障碍**不强制**；本地化是**关键可修项**（`CFBundleDevelopmentRegion` 官方默认 `en-US`） | 🟠 见 Y3 |

**App Privacy 标签怎么答**（`子代理`+`读码`）：
- 追踪 = **否**（`PrivacyInfo.xcprivacy` `NSPrivacyTracking=false`，无 IDFA/ATT）；
- 第三方 SDK = **否**（零依赖；百度是我们自己写的 HTTP 客户端，`ReceiptTextSource.swift:90-91`
  直连 `aip.baidubce.com`，**不经开发者服务器**）；
- 必需理由 API = UserDefaults/CA92.1；
- **是否收集数据 = 不能简单照抄"Data Not Collected"**。Apple 的 "Collect" 定义关注
  "数据传出设备后，你**或你的第三方合作伙伴**能否在超出实时服务所需时间之外访问它"，
  而"默认关闭"**不是**免申报理由。建议：
  **若**坚持答"不收集"，必须同时做到 ① PCC 挂到用户开关下（B4）② 审核备注说清两条自带 Key 通道
  是用户与服务商直连、我方无访问权；**否则**保守申报
  `User Content → Other User Content` + `User Content → Photos or Videos`，
  均为 **Not Linked to You / App Functionality / 不用于追踪**。
  （账目本身只在本机 SQLite，不必申报为财务信息。）

⚠️ **在这三条（B4 PCC 开关 / B7 语音仅端侧 / B3 文案口径）修完之前，"Data Not Collected" 这个答案
是站不住的** —— 不是因为你真的在收集，而是因为**代码允许数据在没有用户动作的情况下离开设备**，
而标签与文案却声称不会。先修代码，再定标签；顺序反了就是给自己埋雷。

> 出网路径的准确计数：**4 条已申报**（PCC / 自填 Key 云端 AI / 百度 OCR / 汇率）**+ 1 条未申报**
> （语音识别系统中介，B7）= 5 条。项目自己的门禁只钉住前 4 条，这就是"门禁边界"带来的盲区。

---

## 8. 文档与代码不一致清单（项目自述的主要失败模式，本轮又抓到 10 条）

| # | 文档说 | 事实 | 证据 |
| --- | --- | --- | --- |
| D1 | 首启页"只有**两种**情况会联网" | 政策正文写"四种" | `OnboardingView.swift:88` vs `LegalText.swift:38` |
| D2 | 付费墙"免费就有：数据只存本机，不联网、不上传" | 同页 Pro 清单含云端 AI；百度可上传图片 | `Entitlements.swift:132` |
| D3 | "当前不联网（记录外币时才查一次汇率）" | 百度 OCR 开着时也出网 | `YuzhangApp.swift:710-715` |
| D4 | `docs/19:15` "PCC 随「AI 解释」开关" | `buildPCCGateway()` 不看开关 | `YuzhangApp.swift:1173-1179` |
| D5 | `YuzhangApp.swift:1905` 注释"只有用户开启了云端 AI 才会走这一步" | 同上 | `:1906` |
| D6 | `StoreKitSubscriptionStore.swift:6-9` "账号是**付费** Developer Program" | 免费 Personal Team（7 天描述文件） | `实测` embedded.mobileprovision |
| D7 | `docs/24:168` "上架前确认 debugPro 是 false" | 无任何检查，Release 也生效 | `YuzhangApp.swift:637-643` |
| D8 | 测试规模：README 839 用例 / 1033 函数，docs/22 "685+"，REVIEW 833/980 | 实测 **1353** 个测试函数、169 类、3546 断言 | `实测` |
| D9 | README:42 "`YuzhangData` 是 GRDB/SQLite 实现"、docs/00 技术栈含 CloudKit | 零外部依赖、系统 SQLite3；CloudKit 未实现（entitlements 注释掉） | `Package.swift`、`SQLiteDatabase.swift:5` |
| D10 | `PrivacyInfo.xcprivacy:33` 注释"全项目 47 处 UserDefaults" | 实测 `UserDefaults.standard` 出现 65 次 | `实测` |

另：`docs/22:41` 的句子写坏了（"三处需自填凭据：云端 AI Key / 百度 OCR Key / **无**"——只有两处需要 Key）；
`docs/22:53` 引用的"隐私政策第 3.1 节"在政策里不存在；`docs/27` 标题说"四条铁律"、正文是 5 条。

---

## 9. 路线图

### P0 · 今天就能做（不花钱、不需要账号，先修完等账号）

| 序 | 动作 | 对应 | 验收 |
| --- | --- | --- | --- |
| 1 | `sudo xcodebuild -license accept` + `brew install xcodegen` + 跑 `./scripts/gate.sh` 看退出码 | §1.2 | 拿到可信基线 |
| 2 | **决策 PCC**：挂开关（推荐）或改写口径；两种情况都要改 4 处文案 | B4 | `SourceHygieneTests` 绿 |
| 3 | 三处联网口径统一 + 把门禁扩到首启页/付费墙/联网状态 | B3 | 把首启页改成"两种"应让测试变红 |
| 3b | **语音识别设 `requiresOnDeviceRecognition = true`** + 能力降级 + 加进出网门禁 | B7 | 全仓库该属性命中 ≥1，门禁覆盖第 5 条出网 |
| 4 | 付费墙补 EULA + 隐私政策链接 + 自动续期披露 | B1 | 截图里能看到两个链接 |
| 5 | 4 类调试旁路包进 `#if DEBUG` + 加"Release 不得读 debug 开关"门禁 | R1 | Release 产物里 `debugPro` 只在 `#if DEBUG` 内 |
| 6 | Info.plist 版本号改 `$(…)`；`MARKETING_VERSION` 与展示版本对齐 | R2 | 连续两次归档 build 号递增 |
| 7 | `TARGETED_DEVICE_FAMILY` 改 `"1"`（iPhone-only） | R4 | 归档 `UIDeviceFamily=[1]` |
| 8 | Pro 门控接到真实调用点（cloudAI / receiptAI），锁定态禁用开关 | R5 | 免费账号问不出 AI 答案 |
| 9 | `release-testflight.sh`：archive 补 `-allowProvisioningUpdates`；`rm -rf build` 改保留策略 | R3 | 脚本 dry-run 通过 |
| 10 | 建静态页托管隐私政策 + 用户协议；定主体名与联系邮箱写进政策第九节 | B2/B5 | ASC 字段不再为空 |
| 11 | 出 6.9" 截图一套（首页/账本/问语账/我的） | §6.3 | ASC 截图位填满 |
| 12 | 真机确认照片权限（R10）、Release 冷启动复测（Y1） | R10/Y1 | 换掉一整类风险 |

### P1 · 上架前（1–3 天）

`Transaction.updates` + 宽限期（R6）· 小票图下采样（R8）· Spotlight 告知与开关（R9）·
`.storekit` + StoreKit 测试（Y7/Y8）· CI 加 iOS job（§6.2）· gate.sh 硬断言（§6.1）·
`CFBundleDevelopmentRegion=zh-Hans` + `CFBundleLocalizations`（Y3）· 描述/宣传文本/关键词（Y16）·
年龄分级问卷 · 版本与定价文档收敛（Y9）· 补 App 层 UI 冒烟测试（Y7）。

### P2 · 上架后 30 天

MetricKit（Y6）· 无障碍走查（Y2）· 本地化决策（Y3）· 明文 Key 兜底改硬失败（Y4）·
数值溢出（Y5）· AI 生成内容标识（Y14）· 中国区备案推进（B5）· iPad 布局（若要）·
小组件（docs/16）· iCloud 同步（"无账号"最大的留存风险：换机即失，目前只能手动 JSON 备份）。

### 需要花钱/走外部流程的（并行启动，别等）

1. **Apple Developer Program（$99/年）** —— G1，1–3 天；之后 ASC 建 app record + 3 个 IAP +
   Apple Distribution 证书（`release-testflight.sh` 已带 `-allowProvisioningUpdates`，通常能自动创建）。
2. **中国区**：主体资质 → App 备案 + 软著 + 商标检索（9/35/36/42 类）+ 备选名 2–3 个。
3. **IAP 审核截图**（每个商品首次提审都要）+ TestFlight 内测至少一轮。

---

## 10. 复验清单

```bash
# 环境
sudo xcodebuild -license accept
brew install xcodegen
security find-identity -v -p codesigning        # 必须出现 Apple Distribution: ...
./scripts/gate.sh; echo "gate exit=$?"          # 只看退出码

# 上架阻塞项
grep -n "LegalText\|隐私政策\|用户协议" App/YuzhangApp/Screens.swift    # 期望：付费墙内有命中
grep -rn '"yuzhang.debugPro"' App/YuzhangApp/                       # 期望：落在 #if DEBUG 内
plutil -p App/YuzhangApp/Info.plist | grep -A1 VersionString        # 期望：$(MARKETING_VERSION)
grep -n "Transaction.updates" App/YuzhangApp/StoreKitSubscriptionStore.swift
grep -n "TARGETED_DEVICE_FAMILY" App/project.yml                    # 期望：'1'
grep -rn "guard cloudAIEnabled" App/YuzhangApp/YuzhangApp.swift     # 期望：PCC 分支也有
grep -rn "requiresOnDeviceRecognition" Sources/                    # 期望：>=1 处（B7）

# 产物级断言（建议做成 scripts/assert-release-config.sh，归档后跑）
APP=build/*.xcarchive/Products/Applications/yuzhang.app
codesign -d --entitlements - "$APP"            # 期望：无 get-task-allow
plutil -p "$APP/Info.plist" | grep CFBundleVersion   # 期望：> 上次上传
```

---

## 附录 A：本轮确认"不需要做"的事（省时间）

- **相机/相册权限**：只用 `PhotosPicker`，不需要 `NSCameraUsageDescription`；
  `NSPhotoLibraryUsageDescription` 大概率也不需要（见 R10，真机 30 秒确认即可）。
- **启动屏**：`UILaunchScreen` 已满足 iOS 27 新规（TN3208 原文核对）。
- **SDK/部署目标**：Xcode 27.1 + iOS 18 部署目标均合规。
- **账号删除入口（5.1.1(v)）**：无账号体系 → 不适用。
- **Sign in with Apple（4.8）**：无第三方登录 → 不适用。
- **ATT / IDFA**：无追踪 → 不适用。
- **第三方 SDK 隐私清单与签名**：零外部依赖 → 不适用（百度不是 SDK）。
- **`LSApplicationQueriesSchemes`**：只用 `openSettingsURLString` → 不需要。
- **出口合规**：`ITSAppUsesNonExemptEncryption=false` 与加密实际使用一致（HTTPS + Keychain + SHA-256 哈希）。

## 附录 B：明确"未确认"的项（不要当结论用）

1. ITMS-90474/90475（iPad 方向）在 2026 年的现行状态 —— 未找到官方依据；
   但 TN3192 已明确 iOS 27 起 `UIRequiresFullScreen` 不再豁免缩放，**不要依赖旧豁免**。
2. 用户自带 Key 直连第三方 AI，是否计入隐私标签的"收集/共享" —— 无权威依据，建议保守申报。
3. Apple Foundation Models / PCC 是否计入隐私标签 —— 无权威依据。
4. 用户向第三方 AI 付费是否触发 3.1.1 —— 无权威依据；保守做法是只放"填入你自己的 API Key"
   输入框，**不放任何跳转第三方付费页的链接**。
5. 中国区：自带 Key 直连境外模型是否需生成式 AI 备案、记账类是否需金融资质、
   软著/商标是否强制 —— 均无官方明文，需正式法律意见。
6. 辅助功能（VoiceOver/Dynamic Type）是否有强制条文 —— 未找到，判定**不强制**。
7. 年龄分级各级定义的官方原文（页面截断）与截图规格完整表格（页面截断）需人工在 ASC 内确认。

---

## 11. 修复执行记录（2026-10-19）

本轮把 §3/§4 里**不依赖账号与外部资源**的条目全部落地，并给每一条补了**门禁**——
这个项目的主要失败模式是"改了代码忘了口径"，所以修复必须同时钉住行为与文案。

### 11.1 已修（含证据与验证方式）

| 条目 | 修法 | 证据（改动位置） | 验证 |
| --- | --- | --- | --- |
| **B1** 付费墙缺条款 | 购买页增加**用户协议 / 隐私政策**两个可点入口（离线文本，`LegalDocumentScreen`）+ 完整自动续期披露（扣费主体/周期/取消方式/买断不续期） | `App/YuzhangApp/Screens.swift`（付费墙尾部） | 读码 + 构建 |
| **B3** 联网口径三处不一致 | ①首启告知页改为逐项枚举；②付费墙"免费清单"改为"账目只存本机，默认离线（联网功能可选，逐项开关）"；③`networkUsageSummary` 逐项反映云端 AI（含 PCC 可用性/未配好）与云端小票识别 | `OnboardingView.swift`、`Sources/YuzhangProduct/Entitlements.swift`、`YuzhangApp.swift` | 新门禁 `testOfflineClaimsAreHonest` |
| **B4** PCC 绕过用户开关 | `buildPCCGateway()` 加 **Pro 门控 + `cloudAIEnabled`** 双闸；Ask / 自动分类两处"自己再判断一次"的条件收口到 `buildAgentGateway()` 单点 | `YuzhangApp.swift`（网关 + 2 个调用点） | 新门禁 `testPCCGatewayRequiresUserSwitchAndProGate` |
| **B7** 语音未强制端侧 | `requiresOnDeviceRecognition = true` + `supportsOnDeviceRecognition` 能力守卫 + 不支持时**明确降级**文案（原来 `.unavailable` 是静默的） | `Sources/YuzhangProduct/SpeechInput.swift`、`RecordViews.swift` | 新门禁 `testSpeechRecognitionIsPinnedToOnDevice` |
| **R1** Release 带 22 个调试开关 | 新增 `DebugFlags` 单点（`#if DEBUG`，Release 恒空/恒 false）；18 处散读全部改走它；`runDebugHooks` 内读取改走它；假样例数据 `injectDebugDrafts` 整段 `#if DEBUG` | `Sources/YuzhangShared/YuzhangShared.swift`、`YuzhangApp.swift`、`Screens.swift`、`MeScreen.swift`、`OnboardingView.swift`、`SelfEvolutionScreen.swift` | 新门禁 `testDebugFlagsAreReadNowhereElse` |
| **R2** 构建号自增死代码 | `Info.plist` 的版本/构建号改为 `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)`；`project.yml` 同步这四个键（同名同源） | `App/YuzhangApp/Info.plist`、`App/project.yml` | 发布脚本新增**归档产物断言**（包内 `CFBundleVersion` 必须等于 `$BUILD_NUM`，否则上传前直接 fail） |
| **R3** 发布脚本 | archive 补 `-allowProvisioningUpdates`；取消 `rm -rf build`（保留历史归档与 dSYM）；新增产物版本断言；xcodegen 自动解析（PATH → `.tools/`） | `scripts/release-testflight.sh` | `bash -n` + 逻辑审读 |
| **R4** iPad 声明不匹配 | `TARGETED_DEVICE_FAMILY: "1,2"` → **`"1"`（iPhone-only）**，同步更新 project.yml 与生成的工程 | `App/project.yml`、`App/yuzhang.xcodeproj` | `xcodegen generate` 后 pbxproj 实测 `TARGETED_DEVICE_FAMILY = 1` |
| **R5** Pro 门控只有 1/3 生效 | ①云端 AI 开关在无权益时 `.disabled`；②`cloudAI` 门控落到两条网关本身（过期订阅者不再能用）；③小票判读路径接 `allows(.receiptAI)` | `MeScreen.swift`、`YuzhangApp.swift` | 读码 + 构建 |
| **R6** 无 `Transaction.updates` | 新增常驻 `observeUpdates`（逐条 `finish()` 后通知刷新）+ `scenePhase == .active` 时刷新；宽限期改为由"已过期但仍在 currentEntitlements"推导（不再恒 false） | `StoreKitSubscriptionStore.swift`、`YuzhangApp.swift` | 读码（StoreKit 本地测试仍需 `.storekit` 配置，见 P1） |
| **Y3** 主语言被判成英文 | `CFBundleDevelopmentRegion` 显式设为 `zh-Hans` + `CFBundleLocalizations = [zh-Hans]` | `Info.plist`、`project.yml` | `plutil -p` 实测 `zh-Hans` |
| **Y5** 元→分换算可 trap | 新增 `MoneyText.minorUnits(fromYuan:)` / `(fromYuanDouble:)`（只防溢出、不限符号），替换 **6 处**：现金底线、分类预算（含比较表达式）、目标金额、记账金额、编辑金额、小票判读两处、场景工具 | `YuzhangShared.swift`、`YuzhangApp.swift`、`Screens.swift`、`ReceiptInterpreter.swift`、`AgentTools.swift` | 新门禁 `testYuanConversionNeverTraps`（它当场又抓出一处 `targetYuan * 100`） |
| **Y10** 图标脚本产物名不一致 | 输出文件名改为与 `Contents.json` 一致（`icon-light.png` 等） | `scripts/genicon.swift` | 读码 |

### 11.2 验证结果（2026-10-19，本机实测）

| 检查 | 命令 | 结果 |
| --- | --- | --- |
| 内核构建 | `swift build` | ✅ 11s |
| 全量测试 | `swift test` | ✅ **1196 条执行 / 0 失败**（574 + 335 + 287；3 项墙钟基准按设计跳过） |
| App 层类型检查 | `swiftc -typecheck … App/YuzhangApp/*.swift`（iOS 27.1 SDK / Swift 6） | ✅ 0 error |
| 工程再生 | `xcodegen generate` | ✅ `TARGETED_DEVICE_FAMILY = 1`、版本键生效 |
| App 构建（模拟器） | `xcodebuild … -sdk iphonesimulator` | ✅ **BUILD SUCCEEDED**（先跑 `xcodebuild -runFirstLaunch` 补齐了缺失的 `CoreSimulator` 组件，见 [docs/29](../29-environment-check.md)） |
| 门禁全流程 | `./scripts/gate.sh` | ✅ 退出码 0 |
| **产物级断言** | `plutil -p …yuzhang.app/Info.plist` | ✅ `CFBundleDevelopmentRegion=zh-Hans`、`CFBundleShortVersionString=1.0.0`、`UIDeviceFamily=[1]`；传 `CURRENT_PROJECT_VERSION=202610191900` 后包内 `CFBundleVersion=202610191900`（**构建号自增真的生效了**） |

⚠️ 仍未覆盖：**真机归档 + 签名**（需要 Apple Distribution 证书，见 §11.3）。
另外 `App/yuzhang.xcodeproj` 是生成物：改过 `project.yml` 后必须重新 `xcodegen generate`。

### 11.3 仍然阻塞（外部资源，代码侧已就绪）

1. **Apple Developer Program（$99/年）** —— 免费 Personal Team 无法创建分发证书；
   描述文件 7 天到期（本轮归档那张已于 2026-10-17 过期）。
2. **隐私政策 / 支持 URL** —— App 内文本已就绪，缺公网托管。
3. **中国区** —— App 备案 / AI 内容标识 / 商标，均需外部流程。

### 11.4 新增的 5 条门禁（防回归）

| 门禁 | 钉住什么 |
| --- | --- |
| `testDebugFlagsAreReadNowhereElse` | 调试开关只能经 `DebugFlags`（Release 恒空）；单点实现必须含 `#if DEBUG` |
| `testSpeechRecognitionIsPinnedToOnDevice` | 语音必须仅端侧 + 必须检查端侧能力 |
| `testOfflineClaimsAreHonest` | 付费墙/首启页/联网状态三处文案不许再宣称"不联网"；汇总必须覆盖云端小票识别 |
| `testPCCGatewayRequiresUserSwitchAndProGate` | PCC 网关必须同时校验 Pro 权益与用户开关 |
| `testYuanConversionNeverTraps` | 元→分只能走 `MoneyText.minorUnits`，不许直接乘 100 |

### 11.5 落地说明（2026-10-20：与远端第 46 轮合流后重做）

远端 `gitee/main` 在本报告之后又推进了 8 个提交（自进化/受益人/对账/多笔输入/**转发服务端**/
同意门/CI iOS 构建门），其中**已经独立修掉了两项**：语音强制端侧（第 45 轮）与元→分换算
（`YuanConversion`，并带一条"禁止裸 `Int64(Double)`"门禁）。

因此 §11.1 的修复**已在最新代码上重新落地**（而不是把旧分支整体合进来），差异如下：

| 条目 | 与 §11.1 的差异 |
| --- | --- |
| B7 语音 | 远端已设 `requiresOnDeviceRecognition`；本轮**补上端侧能力守卫**（`supportsOnDeviceRecognition`）+ `.unavailable` 降级文案，并把这条补进既有门禁 |
| Y5 换算 | 远端已有 `YuanConversion`（Double/文本）；本轮**新增 `minorUnits(fromYuanInt:)`**（整数路径，显式命名避免字面量歧义），修 4 处 App 层整数乘法，并把"裸转换"门禁从 `Sources` **扩到 `App`** |
| B3 联网口径 | 新增：云端三层（端侧/转发/自带 Key）+ PCC 的**逐项如实**描述，含"同意门未过则不出网" |
| R5 Pro 门控 | 适配新架构：`buildPCCGateway` / `buildCloudGateway` 都加 `allows(.cloudAI)`；小票判读接 `allows(.receiptAI)`；免费用户开关禁用 |
| B1 付费墙 | 不变（补术语链接 + 续期披露 + 用户视角空态） |
| R1 调试开关 | `DebugFlags` 放到独立文件 `Sources/YuzhangShared/DebugFlags.swift`；`AppDataDirectory` 的写入口也只在 Debug 生效 |
| R2/R4 | 不变（版本键 + iPhone-only），并重新 `xcodegen generate` 验证 |

门禁现状：`SourceHygieneTests` 由 27 条增至 **31 条**（新增 4 条 + 扩展 1 条：
调试开关 / 离线口径 / PCC 门控 / 元分换算；语音与裸转换两条扩展既有断言）。

验证（2026-10-20，Xcode 27.1 / Swift 6.4）：`swift build` ✅；
`swift test` ✅ **1413 条执行 / 0 失败**（3 项墙钟基准跳过）；
`xcodebuild` 模拟器 ✅ `BUILD SUCCEEDED`；`./scripts/gate.sh` ✅ 退出码 0。

### 11.6 P1 收尾（2026-10-20 晚）

| 条目 | 状态 | 落点 |
| --- | --- | --- |
| R8 小票整图解码 | ✅ | 新增 `ReceiptImageNormalizer`：OCR/上传共用一份**有界 JPEG**（最长边 2400），详情页改 `CGImageSource` 降采样（原来 `UIImage(contentsOfFile:)` 整图解码） |
| R9 Spotlight 敏感数据 | ✅ | 「我的 → 隐私事实」新增开关（默认开）+ 一句如实告知；关闭时**真的删除**已写入索引；`refresh` 不再写入 |
| Y8 无本地 StoreKit | ✅ | `App/YuzhangApp/Products.storekit`（三件商品与代码一致）+ scheme 的 `run.storeKitConfiguration`；`.storekit` 已从打包内容排除；新增门禁"配置 ID == 代码 ID" |
| §6.1 gate.sh | ✅ | 硬断言：用例数 ≥1300 且失败数为 0（堵 `Executed 0 tests` 假绿）；解析失败算失败（堵假红）；新增**产物断言**（主语言/设备族/版本/隐私清单随包）；错误先落日志再 grep |
| §6.2 CI | ✅ | 已有 iOS job（远端第 45 轮）；本轮修掉 `Xcode_16.*` 通配 + `|| true` 吞错，改为"选最新 Xcode + 打印 SDK + SDK<26 时告警"；`benchmark.yml` 补 `shell: bash -o pipefail` |
| Y9 定价文档矛盾 | ✅ | docs/21 的 ¥38/¥88 标注为"历史建议，以 docs/23 为准" |
| Y16 商店文案 | ✅ | docs/22 新增"描述 / 宣传文本 / 关键词 / 截图顺序"草稿（含"不写理财"的纪律） |

验证：`./scripts/gate.sh` → **1542 条用例 / 0 失败**，App 构建 `BUILD SUCCEEDED`，
产物断言（zh-Hans / iPhone / 1.0.0 / 隐私清单）全部通过，退出码 0。

仍未做（需要外部资源或真机）：`.storekit` 上的**真实购买链路**人工验一遍（模拟器可做，
本轮只验了配置与代码一致）、真机 Release 冷启动复测、UI 冒烟测试（现无 XCUITest target）。
