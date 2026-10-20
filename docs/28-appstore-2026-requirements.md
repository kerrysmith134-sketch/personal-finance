# App Store 2026 年提交与审核硬性要求调研

**调研时间（所有结论的"最后确认时间"）：2026-10-16**
**调研方法**：全部结论均来自本次 `web_search` + `web_fetch` 实时检索，未依赖记忆。
**来源标记**：【官方】= Apple / 工信部 / 网信办等一手页面；【官方JSON】= Apple 开发者文档底层的 `developer.apple.com/tutorials/data/...json`（与网页同源，网页为 JS 渲染，故取其数据源）；【镜像】= 第三方同步的审核指南全文/规则库；【媒体】= 权威媒体报道；【未确认】= 本次未找到权威依据。

**被评估项目（下文简称"本项目"）**：纯本地中文个人记账 iOS App，SwiftUI，iOS 18+ 部署目标，Xcode 27.1 / iOS 27 SDK；可选云端 AI（用户自带 API Key 直连 OpenAI 兼容服务、百度 OCR、Apple Foundation Models / Private Cloud Compute）；StoreKit 2 订阅但核心功能免费；无账号系统、无服务器；`TARGETED_DEVICE_FAMILY` 含 iPad 但只声明竖屏；仓库无任何本地化资源，界面全中文硬编码。

---

## 0. 先说三条"会直接卡住本项目"的硬要求

| # | 硬要求 | 依据 | 状态 |
|---|---|---|---|
| A | 2026-04-28 起，上传 App Store Connect 必须用 **Xcode 26+ / iOS 26 SDK+** | [Upcoming Requirements](https://developer.apple.com/news/upcoming-requirements/) | 本项目 Xcode 27.1 已满足 |
| B | **iOS 27 SDK 构建的 App 必须包含启动屏**（`UILaunchStoryboardName` / `UILaunchStoryboards` / `UILaunchScreen` / `UILaunchScreens` 四选一），否则上传直接被拒：`ITMS-90870: Missing launch screen` | [TN3208](https://developer.apple.com/documentation/technotes/tn3208-preparing-your-apps-launch-screen-to-meet-app-store-requirements) | **需立即核对 Info.plist** |
| C | iOS 27 / iPadOS 27 起 **`UIRequiresFullScreen` 不再能阻止窗口缩放**，竖屏锁死在 iPad 上将导致布局错乱 | [TN3192](https://developer.apple.com/documentation/technotes/tn3192-migrating-your-app-from-the-deprecated-uirequiresfullscreen-key) | **本项目 iPad + 仅竖屏 = 高风险，见第 2 节** |

---

## 1. SDK / 工具链最低要求

**结论**
- **必须**：自 2026-04-28 起，上传到 App Store Connect 的 iOS/iPadOS App 必须用 **Xcode 26 或更高版本**、并链接 **iOS 26 / iPadOS 26 SDK 或更高**（tvOS/visionOS/watchOS 同理为 26）。这是已生效的强制门槛，不是建议。
- **合规**：现有 **iOS 18 部署目标是合规的**。Apple 现行最低部署目标门槛是 **iOS 13**（2026-09-09 起生效），iOS 18 远高于此，可以正常提交、上架、更新。
- **不强制**：Apple 未限制"部署目标过高"；但如果把部署目标抬到 iOS 26/27，会主动放弃大量存量用户（覆盖率受限的是"部署目标"，不是"能否上架"）。
- **时间点规律**：春季强制升级是惯例（2026 年是 4 月 28 日）。下一次（预计 2027 年春，要求 Xcode 27 / iOS 27 SDK）截至 2026-10-16 **Apple 尚未公告**——`Upcoming Requirements` 页面当前只列到 iOS 26 SDK 这一条 SDK 要求。

**依据**
- 【官方】[Upcoming SDK minimum requirements, 2026-02-03](https://developer.apple.com/news/?id=ueeok6yw)：
  > "Starting April 28, 2026, apps and games uploaded to App Store Connect need to meet the following minimum requirements: iOS and iPadOS apps must be built with the iOS 26 & iPadOS 26 SDK or later"
- 【官方】[Upcoming Requirements](https://developer.apple.com/news/upcoming-requirements/)：
  > "**SDK minimum requirements** — Since April 28, 2026 — Apps uploaded to App Store Connect must be built with Xcode 26 or later using an SDK for iOS 26, iPadOS 26, tvOS 26, visionOS 26, or watchOS 26."
  > "**iOS and iPadOS minimum system requirements** — Since September 9, 2026 — iOS and iPadOS apps uploaded to App Store Connect must target iOS 13 or later."
- 【官方】[2025-09-09 新闻](https://developer.apple.com/news/?id=6lxhtioi)：同一要求的首次预告（当时写的是 "Starting April 2026"）。

**对本项目的具体影响**
- 用 Xcode 27.1 + iOS 27 SDK 构建：**完全满足**最低工具链要求，且是唯一能满足的门槛之上。
- iOS 18 部署目标：**可以继续用**，不会因此被拒。可保留以覆盖更多设备。
- **但**"用 iOS 27 SDK 构建"会同时触发 TN3208（启动屏强制）和 TN3192（`UIRequiresFullScreen` 失效）两条新要求——这是本项目的真实风险点，见第 2 节与第 0 节 B/C。

---

## 2. iPad 相关：四方向强制 vs 窗口缩放

**结论**
- **必须**：从 **iPadOS 26** 起 `UIRequiresFullScreen` 已**弃用**；从 **iOS 27 / iPadOS 27** 起，用 iOS 27 SDK 构建的 App 即使把 `UIRequiresFullScreen` 设为 `YES`，**系统也不再用它来豁免缩放**（改为"离散缩放" discrete resize）。也就是说：**旧的"声明仅竖屏 + UIRequiresFullScreen=YES"这条老路在 iOS 27 上已经失效。**
- **必须**：Apple 官方给出的"支持可缩放场景"三件套是 —— ①有启动屏；②**支持全部界面方向**；③Info.plist / 构建设置中**不含** `UIRequiresFullScreen`。Apple 明确把"支持全部方向"列为迁移目标。
- **建议（本项目的正确做法）**：有两条路，**优先第一条**：
  1. **改成 iPhone-only**：从 `TARGETED_DEVICE_FAMILY` 去掉 iPad（`1`），iPad 用户以兼容模式运行 iPhone 版。这样"四个方向 / 窗口缩放"的要求不适用于你的 iPad 界面，也省掉 iPad 截图与 iPad 布局适配。对本项目（纯本地竖屏记账、UI 全中文硬编码、无 iPad 专属布局）这是**成本最低、风险最小**的选择。
  2. **保留 iPad**：则必须真正做到"支持全部四个方向 + 自适应可缩放布局"（Auto Layout / SwiftUI 自适应、`horizontalSizeClass`、`UISceneSizeRestrictions` 设最小尺寸、必要时用 `prefersInterfaceOrientationLocked` 做**临时**方向锁）。注意 `prefersInterfaceOrientationLocked` 只是"偏好"，系统**不保证**遵守，不能当作"永久竖屏锁"。
- **不会**：`UIRequiresFullScreenIgnoredStartingWithVersion` 不是"合法豁免"，它只是给"仍需支持 iOS 18 及更早系统的老 App"的一个过渡开关。本项目最低支持 iOS 18，若真的依赖全屏兼容模式，官方示例是加该键并设值 `26`（即 iOS 26 起开始忽略）。**但本项目不能靠它规避缩放**，因为 iOS 27 上该键本来就被忽略。
- **关于 ITMS-90474 / 90475**：这两个历史上的上传校验错误码（"iPad Multitasking support requires these orientations"）对应的是"iPad 多任务支持要求四个方向，除非 `UIRequiresFullScreen=YES`"这一旧机制。本次检索**未找到** Apple 官方页面宣布该上传校验已被废止或取代 → **标注为"未找到权威依据，需人工向 Apple 确认"**。但可以确定的替代信号：App Store Connect 会出现 **"Support for all orientations will soon be required"** 警告（多个开发者论坛帖子的标题即为该原文），且 TN3192 已把"支持全部方向"写进官方迁移清单。**结论是：不要依赖 ITMS-90474/90475 的旧豁免，按"必须全方向"准备。**

**依据**
- 【官方JSON】[TN3192: Migrating your app from the deprecated UIRequiresFullScreen key](https://developer.apple.com/documentation/technotes/tn3192-migrating-your-app-from-the-deprecated-uirequiresfullscreen-key)，原文摘录：
  > "Prior to iPadOS 26, apps could request a compatibility mode that opted them out of multitasking and dynamic scene resizing through the `UIRequiresFullScreen` key."
  > "Starting in iPadOS 26, `UIRequiresFullScreen` and its associated compatibility mode are **deprecated and will be ignored in a future release**."
  > "Starting in iOS 27 and iPadOS 27, `UIRequiresFullScreen` **no longer opts your app out of resizing on either platform**. Instead, the system resizes your app's scene discretely. This behavior applies when you build your app with the iOS 27 SDK or later and set `UIRequiresFullScreen` to `YES`, unless `UIRequiresFullScreenIgnoredStartingWithVersion` specifies version 27 or earlier."
  > "To support resizable scenes on iOS and iPadOS, ensure that your app: * Provides a launch screen… * **Supports all interface orientations.** * **Doesn't include the `UIRequiresFullScreen` key** in its Info.plist or its build settings."
  > "Even with discrete resizing, the system still determines your scene's supported interface orientations by comparing the orientations your app declares … against the orientations the device itself supports."
  > "Some apps may benefit from temporarily locking the orientation… To request orientation lock, override `prefersInterfaceOrientationLocked` in your view controller subclass." + "The system does not guarantee that the `prefersInterfaceOrientationLocked` preference will be honored."
  > （过渡开关示例）"if your app is available on iOS 18 and relies on `UIRequiresFullScreen` to function correctly, add `UIRequiresFullScreenIgnoredStartingWithVersion` to your `Info.plist` with a value of `26`."
- 【官方】[UIRequiresFullScreen](https://developer.apple.com/documentation/bundleresources/information-property-list/uirequiresfullscreen) 文档页（当前状态为弃用键，页面标题可访问）。
- 【官方】[HIG Layout → Adaptability](https://developer.apple.com/design/human-interface-guidelines/layout#Adaptability)（TN3192 中"Supports all interface orientations"所链接的目标文档）。
- 【非官方/开发者论坛，仅作现象证据】[How to support landscape-only on iPad app after 'Support for all orientations will soon be required' warning](https://developer.apple.com/forums/thread/810952)、[Screen orientation on iPad – Xcode 26.6](https://developer.apple.com/forums/thread/846108)。
- 【未确认】ITMS-90474 / ITMS-90475 在 2026 年的现行状态：**未找到权威依据，需人工向 Apple 确认**。

**对本项目的具体影响**
- 当前配置（`TARGETED_DEVICE_FAMILY` 含 iPad + 只声明竖屏）在 iOS 27 SDK 下属于**结构性高风险**：用户把窗口缩放到横屏/分屏时，场景会被系统强制改尺寸，而你的界面假设了固定竖屏尺寸 → 布局错乱、元素溢出。
- **最省事的修复**：`TARGETED_DEVICE_FAMILY = 1`（iPhone-only）。这样同时消除：iPad 全方向要求、iPad 窗口缩放适配、iPad 截图上传要求。
- 若坚持 iPad：必须补齐 `UISupportedInterfaceOrientations~ipad` 四个方向 + 自适应布局，并**删除** `UIRequiresFullScreen` 与 `INFOPLIST_KEY_UIRequiresFullScreen` 构建设置（含 Xcode 27 模板可能默认注入的那一项）。
- 另需核对启动屏（第 0 节 B），因为"有启动屏"是"支持可缩放场景"的前提之一。

---

## 3. 隐私清单（PrivacyInfo.xcprivacy）

**结论**
- **必须（有条件强制）**：App 自身只要使用了**任何一类"必需理由 API"（Required Reason API）**，就必须在 App 的 `PrivacyInfo.xcprivacy` 里申报对应类别与理由码；否则 App Store Connect 会**拒绝上传**。
- **必须（第三方 SDK）**：若使用 Apple "SDKs that require a privacy manifest and signature" 清单内的 SDK，该 SDK **必须自带隐私清单**，且以二进制依赖形式引入时**必须签名**；不满足不能提交。
- **不强制**：清单文件**不是**"所有 App 一律必须"。若 App 完全不碰必需理由 API、不集成清单内 SDK、不做跟踪，则理论上可以没有清单——但**实践中几乎不可能**，因为 `UserDefaults` 就是必需理由 API（`NSPrivacyAccessedAPICategoryUserDefaults`），SwiftUI 应用普遍使用 → **本项目实际上必须提供清单**。
- **必填内容**：根级四个键 —— `NSPrivacyTracking`、`NSPrivacyTrackingDomains`、`NSPrivacyCollectedDataTypes`、`NSPrivacyAccessedAPITypes`；文件名必须严格是 `PrivacyInfo.xcprivacy`。
- **申报错误/遗漏的后果**：上传阶段被 App Store Connect 拒收（邮件/错误码，如 `ITMS-91053: Missing API declaration`）。注意：这是**上传校验**层面就把住，不是"过了审核再被抓"。**具体错误码的完整清单本次未找到 Apple 官方页面 → 标注"未找到权威依据"**（论坛帖可佐证 ITMS-91053 文本存在）。

**依据**
- 【官方JSON】[Privacy manifest files](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files)：
  > "Apps and third-party SDKs — distributed as XCFrameworks, Swift packages, or Xcode projects — can contain a privacy manifest file, named `PrivacyInfo.xcprivacy`… **By default, the file is named `PrivacyInfo.xcprivacy`; this is the required file name for bundled privacy manifests.**"
  > "You need to include a privacy manifest file in your third-party SDK if it's listed in 'SDKs that require a privacy manifest and signature'… Otherwise, include a privacy manifest file in your third-party SDK if it uses a required reasons API, collects data about the person using apps that include the third-party SDK, enables the app to collect data about people using the app, or contacts tracking domains."
- 【官方JSON】[Describing use of required reason API](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api)：
  > "**Starting May 1, 2024, apps that don't describe their use of required reason API in their privacy manifest file aren't accepted by App Store Connect.**"
  > "If you use the API in your app's code, then you need to report the API in your app's privacy manifest file. If you use the API in your third-party SDK's code, then you need to report the API in your third-party SDK's privacy manifest file. Your third-party SDK can't rely on the privacy manifest files for apps that link the third-party SDK…"
  > "You may use these APIs and the data derived from their use for the declared reasons only… and you may not use the APIs or derived data for tracking."
- 【官方JSON】[NSPrivacyAccessedAPIType](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype) —— **现行 5 大类别与全部理由码（本次逐一核对）**：
  1. `NSPrivacyAccessedAPICategoryFileTimestamp`（文件时间戳）— 理由码：`DDA9.1`（向用户展示文件时间戳，不得传出设备）、`C617.1`（访问 App 容器/App Group/CloudKit 容器内文件元数据）、`3B52.1`（访问用户明确授权的文件/目录）、`0A2A.1`（仅第三方 SDK 包装函数用）
  2. `NSPrivacyAccessedAPICategorySystemBootTime`（系统启动时间）— `35F9.1`、`8FFB.1`、`3D61.1`
  3. `NSPrivacyAccessedAPICategoryDiskSpace`（磁盘空间）— `85F4.1`、`E174.1`、`7D9E.1`、`B728.1`
  4. `NSPrivacyAccessedAPICategoryActiveKeyboards`（活跃键盘列表）— `3EC4.1`、`54BD.1`
  5. `NSPrivacyAccessedAPICategoryUserDefaults`（UserDefaults）— `CA92.1`、`1C8F.1`、`C56D.1`、`AC6B.1`
  > 其中 `CA92.1` 原文："Declare this reason to access user defaults to read and write information that is only accessible to the app itself."
- 【官方】[Third-party SDK requirements](https://developer.apple.com/support/third-party-SDK-requirements/)（2026-10-16 抓取）：
  > "The following are commonly used SDKs in apps on the App Store. You must include the privacy manifest for any SDK listed below when you submit new apps in App Store Connect that include those SDKs… **Signatures are also required in these cases where the listed SDKs are used as binary dependencies.** Any version of a listed SDK, as well as any SDKs that repackage those on the list, are included in the requirement."
  本次抓取的清单共 **90+ 个**，包含 Alamofire、Firebase 系列、Flutter、GoogleSignIn、Kingfisher、Lottie、SDWebImage、RealmSwift、RxSwift、SnapKit、SQLite/sqlite 相关、UnityFramework、OneSignal 等；**清单中未出现百度 OCR / Baidu 任何 SDK**。
- 【未确认】上传校验错误码的官方完整清单（ITMS-91053 / 91054 / 91055 / 91056 / 91065 等）：**未找到权威依据，需人工向 Apple 确认**；[论坛帖](https://developer.apple.com/forums/thread/749697) 可佐证 `ITMS-91053: Missing API declaration` 的实际文本。

**对本项目的具体影响**
- **必须新增** `PrivacyInfo.xcprivacy`：至少声明 `NSPrivacyAccessedAPICategoryUserDefaults` / `CA92.1`（SwiftUI + UserDefaults 几乎必然用到）；若用到文件时间戳（记账常要读导出文件/备份文件的时间）再补 `C617.1`。
- `NSPrivacyTracking` 应为 `false`（本项目无跨公司跟踪、无广告、无数据经纪），`NSPrivacyTrackingDomains` 留空。
- `NSPrivacyCollectedDataTypes`：与第 4 节的隐私标签判断保持一致（见下）。
- **百度 OCR**：它**不在** Apple 强制清单内，所以**不强制**签名与清单；但作为第三方 SDK，"谁集成谁负责"——若它能收集数据，仍需在 App 的隐私清单与隐私标签中申报（参见第 4 节）。
- **Apple Foundation Models / Private Cloud Compute**：Apple 自有框架，不需要为它们单独准备第三方 SDK 清单；但"Private Cloud Compute 会把数据发出设备"这一点会影响隐私标签与 5.1.2(i) 的告知义务（第 4 节）。
- **Xcode 27 模板注意**：若 Xcode 默认注入了 `INFOPLIST_KEY_UIRequiresFullScreen`，务必在 Xcode 27 下删除（同时解决第 2 节问题）。

---

## 4. App Privacy 隐私标签 + AI 数据披露（含 Guideline 5.1.2(i)）

**结论**
- **必须（标签申报义务）**：App Privacy 标签是**提交新 App 和更新时的强制项**。判断标准是 Apple 对 **"Collect（收集）"** 的定义。
- **关键判定（本项目核心问题）**：Apple 对"收集"的定义是"**把数据传出设备，并使你或你的第三方合作伙伴能够在超出实时完成该请求所必需的时间之外访问它**"。
  - 用户**自带 API Key 直连**模型厂商、开发者服务器不参与、开发者**无法访问**这些数据 —— 按 Apple "Collect" 定义与"支付信息"的类比先例，**可以主张不属于开发者"收集"**，因此在隐私标签上可勾"不收集"。
  - **但**这不等于可以什么都不做：**5.1.2(i) 明确要求"如果要把个人数据分享给第三方（明确包括第三方 AI），必须清楚披露分享去向，并在分享前取得用户明确许可"**。这条**与是否存在开发者服务器无关**，是本项目**必须做**的动作。
  - **百度 OCR 若以 SDK 形式集成**，它属于 Apple 定义的 "third-party partners（你加入 App 的代码的第三方厂商）" → 需要在隐私清单 + 隐私标签中申报，并按 5.1.2(i) 披露与获授权。
- **必须**：在 App 内向用户说明"数据会发送到哪个第三方 AI 服务、发送什么内容"，并提供**明确同意**（不是默认勾选、不是仅写在隐私政策里的泛泛一句）。
- **未确认**：Apple 对"用户自带 Key 直连第三方模型、开发者完全不接触数据"这种具体形态是否仍要求计入隐私标签"共享"，**未找到权威依据（Apple 无专门条文）→ 需人工向 Apple 确认**；稳妥做法是"标签按保守口径填，同时在 App 内做显式告知 + 同意"。

**依据**
- 【官方】[App Review Guidelines 更新日志, 2025-11-13](https://developer.apple.com/news/?id=ey6d8onl)（Apple 官方原文）：
  > "**5.1.2(i): Clarifies that you must clearly disclose where personal data will be shared with third parties, including with third-party AI, and obtain explicit permission before doing so.**"
- 【媒体】[The Verge, 2025-11-13](https://www.theverge.com/news/820634/apple-says-developers-must-get-permission-from-users-to-share-their-data-with-third-party-ai)（复述同上官方 changelog）；【媒体】[TechCrunch, 2025-11-13](https://techcrunch.com/2025/11/13/apples-new-app-review-guidelines-clamp-down-on-apps-sharing-personal-data-with-third-party-ai/)；【媒体·中文】[IT之家, 2025-11-14](https://www.ithome.com/0/897/326.htm)："新规首次明确要求，各类应用若要把用户个人数据提供给第三方 AI，必须事先**公开说明并获得用户授权**"。
- 【官方】[App privacy details on the App Store](https://developer.apple.com/app-store/app-privacy-details/) —— **本次抓到的三段关键定义**：
  > "'**Collect**' refers to transmitting data off the device in a way that allows you and/or your third-party partners to access it **for a period longer than what is necessary to service the transmitted request in real time**."
  > "'**Third-party partners**' refers to analytics tools, advertising networks, third-party SDKs, or other external vendors **whose code you've added to your app**."
  > （支付信息类比先例）"If your app uses a payment service, the payment information is entered outside your app, and **you as the developer never have access to the payment information, it is not collected and does not need to be disclosed**."
  > "This information is **required to submit new apps and app updates** to the App Store."
  > "You need to identify all of the data you or your third-party partners collect, unless the data meets all of the criteria for optional disclosure listed below."
- 【官方】[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) §5.1.2 —— 现行 5.1.2(i) 正文（本次自 Apple 中文版抓取，含"第三方 AI"表述）：
  > （中文官方版）"**必须清楚说明个人数据将与哪些第三方共享（包括第三方 AI），并在共享前获得明确许可**"；同条还要求"不得在未经许可的情况下使用、传输或分享个人数据"。
  （注：Apple 中文版仍为 2025-11 更新后表述；英文版正文因页面过长在本次抓取中被截断，故以官方 changelog 原文为准。）
- 【镜像】审核指南全文同步库（用于补全 5.1.1/5.1.2/3.1/4.x 的分项文本）：[truongduy2611/app-store-preflight-skills guidelines](https://cdn.jsdelivr.net/gh/truongduy2611/app-store-preflight-skills@main/references/guidelines/README.md)、[safaiyeh/app-store-review-skill rules/5-legal.md](https://cdn.jsdelivr.net/gh/safaiyeh/app-store-review-skill@HEAD/rules/5-legal.md)（该库自述"Guidelines current through Apple's June 8, 2026 update (verified still current as of August 29, 2026)"）。

**对本项目的具体影响**
- **必做**：在"AI 功能"入口处加**明确的第三方 AI 数据披露 + 显式同意**（例如首次启用 OpenAI 兼容服务/百度 OCR 时弹窗，列出：服务提供方、会发送的数据字段（金额/备注/日期/图片）、不会发送的内容、以及隐私政策链接），并提供**撤回同意**的入口。
- **必做**：隐私政策中写明"数据可能被发送至用户自行配置的第三方 AI 服务（如 OpenAI 等），其处理受该第三方隐私政策约束，开发者不接触、不留存"。
- **隐私标签建议**：默认按"不收集"填写（依据 Collect 定义 + 支付信息先例），**但把上述披露与同意做足**；若集成了百度 OCR SDK，则按 SDK 实际行为申报相应数据类型（如"User Content → Photos or Videos""User ID"等，视 SDK 行为而定）。
- **Apple Foundation Models 本地推理**：不传出设备 → 不构成"收集"。**Private Cloud Compute**：数据会离开设备交给 Apple 处理 → 需在隐私政策与 5.1.2(i) 披露中提及（并说明 Apple 的 PCC 隐私承诺）。**本条中"PCC 是否需计入 App Privacy 标签"未找到权威依据，建议向 Apple 确认。**

---

## 5. 订阅与 IAP（Guideline 3.1.1 / 3.1.2 / 3.1.3 + StoreKit 2）

**结论**
- **必须**：解锁 App 内数字功能/内容/订阅，**必须用 In-App Purchase（StoreKit）**；不得用 License Key、二维码、加密货币或外部支付绕过。
- **必须（3.1.2 订阅页披露）**：自动续期订阅在**请求用户订阅之前**必须清晰描述 "用户以该价格能获得什么"；并在 **App 内**披露：**订阅标题、订阅时长（周期）、价格（及单位价格如适用）、隐私政策链接、使用条款（EULA）链接**，同时提供**恢复购买**入口。**App Store 元数据**中还需：**App Store Connect 里的隐私政策 URL**，以及**使用条款（EULA）链接**（用 Apple 标准 EULA 则在描述里放链接，用自定义 EULA 则在 ASC 的 EULA 字段填写）。
- **必须**：订阅最短 7 天，且必须能在用户所有设备上使用；不得让用户重复订阅同一产品的多个变体；不得强制用户评分/下载其他 App 才能使用功能（3.2.1(x)）。
- **StoreKit 2**：要求 iOS 15+，**与本项目 iOS 18 部署目标完全兼容**。审核关注点：用了 StoreKit 2 的 `Transaction` / `AppTransaction` 做交易校验即可，无需自建服务器（本项目无服务器，用 StoreKit 2 本地校验是正确路线）。
- **常见被拒文案（3.1.2）**：元数据缺少 Terms of Use (EULA) 链接。**典型拒审原文见下**。
- **注意（本项目特殊点）**：用户为"自带 Key 的第三方 AI 服务"（OpenAI/百度）向**第三方**付费，**不是** App 内购买问题，而是"用户在 App 外购买、在 App 内消费第三方服务"的边界问题。Apple 的 3.1.1 针对的是"解锁 App 内数字内容/功能"。**该具体情形是否触发 3.1.1/3.1.3，本次未找到权威依据 → 需人工向 Apple 确认**；降低风险的做法是：不在 App 内引导或提供跳转到第三方付费页面的按钮/链接，只提供"填写你已有的 API Key"的输入框。
- **必须（地区差异）**：美国店面的"外部购买链接不需要 entitlement"这一 2025 变化来自第三方规则库摘要，**未在本次由 Apple 官方页面直接确认 → 标注需确认**；欧盟/巴西另有各自条款（EU 自 2026-10-01 生效新条款），本项目中文本地 App 暂不涉及。

**依据**
- 【官方】[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) §3.1.2（订阅）§3.1.1（IAP）§3.1.3（其他购买方式）—— 正文。
- 【镜像】[待提交规则库 subscription_metadata.md](https://cdn.jsdelivr.net/gh/truongduy2611/app-store-preflight-skills@main/references/rules/metadata/subscription_metadata.md) —— **"Required in the App"**：Title of auto-renewing subscription / Length of subscription / Price of subscription（and price per unit if appropriate）/ Functional link to **Privacy Policy** / Functional link to **Terms of Use (EULA)**；**"Required in App Store Metadata"**：Privacy Policy URL（ASC 字段）+ Terms of Use (EULA)（描述中的可点击链接，或在 ASC 的 EULA 字段填自定义 EULA；用 Apple 标准 EULA 则在描述里放链接）。
  该页引用的**真实拒审原文**（可作为预期文案）：
  > "**Guideline 3.1.2 - Business - Payments - Subscriptions** — The submission did not include all the required information for apps offering auto-renewable subscriptions. The following information needs to be included in the App Store metadata: A functional link to the Terms of Use (EULA). If you are using the standard Apple Terms of Use (EULA), include a link to the Terms of Use in the App Description. If you are using a custom EULA, add it in App Store Connect."
- 【镜像】[4-design.md](https://cdn.jsdelivr.net/gh/safaiyeh/app-store-review-skill@HEAD/rules/4-design.md) / [3-business.md](https://cdn.jsdelivr.net/gh/safaiyeh/app-store-review-skill@HEAD/rules/3-business.md)：3.1.1 必须用 IAP 的场景清单（功能、订阅、游戏币、关卡、高级内容、解锁完整版）与禁止的替代机制（License Key、AR marker、二维码、加密货币钱包）；3.1.2(b) 不得让用户无意中订阅同一产品的多个变体；3.2.1(x) 不得强制评分/评价/下载其他 App。
- 【官方】Apple 标准 EULA：<https://www.apple.com/legal/internet-services/itunes/dev/stdeula/>
- 【官方】StoreKit 文档入口：[developer.apple.com/documentation/storekit](https://developer.apple.com/documentation/storekit)（`Transaction` / `AppTransaction` 用于交易校验）。
- 【未确认】本项目"用户自带 Key、向第三方 AI 付费"是否构成 3.1.1/3.1.3 违规；以及"美国店面外部购买链接无需 entitlement"的官方条文：**未找到权威依据，需人工向 Apple 确认**。

**对本项目的具体影响**
- **必须在订阅页呈现**（缺一即可能被拒）：订阅标题、时长、价格（+单位价格）、**隐私政策链接**、**使用条款/EULA 链接**、**恢复购买**按钮、自动续期说明与取消方式说明。
- **必须在 ASC 填**：隐私政策 URL；并在 App 描述中放 Terms of Use 链接（或填自定义 EULA）。**注意：本项目"仓库无本地化资源、界面中文硬编码"——但 ASO 元数据（描述/关键词）是可以单独按语言本地化填写的，EULA 链接要在中文本地化的描述里也放一份。**
- **订阅与免费共存**：核心功能免费不违规（3.1.2 只要求"持续提供价值"）。
- **AI 付费引导**：不要放"去 OpenAI 充值 / 购买 API 额度"的按钮或跳转链接（避免触碰 3.1.1/3.1.3）；只做"填写你自己的 API Key"。
- **审核可测性**：订阅项要在审核备注中说明，AI 功能要提供可用的测试 Key 或说明（见第 8 节第 11 条）。

---

## 6. 中国区上架（2026 年最新状态）

**结论**
- **必须（工信部 App 备案）**：在中国大陆提供互联网信息服务的 App，须向电信主管部门办理 **App 备案**（与网站 ICP 备案同源）。**未备案的 App，应用分发平台不得为其提供分发服务**。过渡期为 2023-09 至 2024-03，2024-04 起进入监督检查与依法处置阶段 → **2026 年已全面强制**。备案号需**在显著位置标注**（分发平台也需标注）。
- **必须（Apple 侧）**：中国大陆上架的 App 必须持有**有效的 ICP 备案号**（Apple 已在 App Store Connect 支持文档中明确）。
- **必须（《人工智能生成合成内容标识办法》）**：2025-09-01 起施行。**关键第七条**：App 分发平台（即 App Store）在**上架/上线审核时**，应要求 App 服务提供者**说明是否提供人工智能生成合成服务**；若提供，分发平台应**核验其生成合成内容标识相关材料**。→ 本项目若提供 AI 生成功能（AI 分类建议/摘要等），中国区上架时会被要求说明与提供标识材料。**显式标识**（文字/图形/声音提示）与**隐式标识**（文件元数据中写入生成合成属性、服务提供者名称/编码、内容编号）均为强制要求。
- **有条件必须（生成式 AI 备案 / 算法备案）**：若 App **自身向境内公众提供生成式 AI 服务**（用自己的模型或"套壳"未备案模型对外提供服务），须按《生成式人工智能服务管理暂行办法》做**生成式 AI 服务备案**，并按办法第十二条在备案/安全评估时提交标识材料。**本项目"用户自带 Key 直连境外 OpenAI 兼容服务"这一具体情形是否需要备案 → 本次未找到权威依据，需人工向网信办/律师确认**；但可确定的风险点：① 境外 AI 服务（如 OpenAI）在中国大陆并不提供服务，App 内提供"配置境外 API 端点"入口存在合规争议；② 若集成**百度 OCR** 等境内服务，责任在服务提供方，但开发者需核验其已备案。
- **不强制（软著 / 商标）**：中国区上架**不强制**要求软件著作权登记证书，也**不强制**要求商标。**本条"不强制"为负面结论，本次未找到官方页面明确写"不要求"→ 标注"未找到权威依据（Apple 未公开将软著列为中国区必填）"，建议按项目需要自愿办理。**
- **需注意（金融/理财资质）**：《App 审核指南》5.1.1(ix) 要求"银行、金融服务、医疗、赌博等**高度受监管领域**的 App 应由**法人实体**而非个人开发者提交"；3.2.1(viii) 要求"交易、投资、资金管理类 App 必须来自金融机构并具备相应牌照"。**纯记账工具（记录收支、不含投资/理财/贷款/支付通道）通常不被归入上述类别**，但"理财/资产管理"功能会触碰红线。**中国区是否把记账类纳入"金融信息服务"备案，本次未找到权威依据 → 需人工确认。**
- **必须（支付）**：中国大陆区购买数字内容/订阅必须走 Apple IAP，不能用微信/支付宝等外部支付（3.1.1）。

**依据**
- 【官方·工信部】[六问+一图，读懂《关于开展移动互联网应用程序备案工作的通知》（湖南省通信管理局转发）](https://hunca.miit.gov.cn/zwgk/zcwj/zcjd/art/2023/art_888eed9c8e29444b8adf4787e2b26151.html)：
  > "APP 与网站同属于提供互联网信息服务，应按照国家法律法规要求，向电信主管部门参照网站备案的方式履行备案手续，登记实名、网络资源和业务等信息。"
  > "省级通信管理局在收到 APP 主办者提交的备案材料后，材料齐全并准确的，在**二十个工作日**内予以备案，发放备案编号…"
  > "此外，APP 主办者应在**显著位置标注其备案编号**，分发平台应在显著位置标注其分发的 APP 备案编号。"
  > "2024 年 4 月至 2024 年 6 月底，电信主管部门将组织对 APP 备案情况开展监督检查，对仍未履行备案手续的 APP 依法进行处置。"
  > "**网络接入服务提供者、应用分发平台、智能终端生产企业不得为未履行备案手续的 APP 提供网络接入、分发、预置等服务。**"
  依据法源为《中华人民共和国反电信网络诈骗法》第二十三条与《互联网信息服务管理办法》（国务院令第 292 号）。
- 【媒体·中文】[IT之家：苹果更新 App Store 支持文档：上架 App 必须具备 ICP 备案号](https://www.ithome.com/0/722/535.htm)（Apple 支持文档已写明中国大陆上架须有有效 ICP 备案号；并列明游戏需版号、图书报刊需《网络出版服务许可证》、新闻需《互联网新闻信息服务许可证》）。
- 【官方·网信办等四部门】[《人工智能生成合成内容标识办法》全文（政府网站转载）](https://www.scanju.gov.cn/xinwen/show/ee882005f8a52cda81b539ed2f1a472c.html)，国家互联网信息办公室、工业和信息化部、公安部、国家广播电视总局，**2025-03-07 发布，2025-09-01 施行**：
  > 第三条："人工智能生成合成内容标识包括**显式标识**和**隐式标识**。"
  > 第四条：文本须"在文本的起始、末尾或者中间适当位置添加文字提示或者通用符号提示等标识，或者在交互场景界面、文字周边添加显著的提示标识"；图片须"在图片的适当位置添加显著的提示标识"；并规定"服务提供者提供生成合成内容下载、复制、导出等功能时，应当确保文件中含有满足要求的显式标识"。
  > 第五条："服务提供者应当按照《互联网信息服务深度合成管理规定》第十六条的规定，在生成合成内容的文件元数据中添加**隐式标识**，隐式标识包含生成合成内容属性信息、**服务提供者名称或者编码、内容编号**等制作要素信息。"
  > **第七条："互联网应用程序分发平台在应用程序上架或者上线审核时，应当要求互联网应用程序服务提供者说明是否提供人工智能生成合成服务。互联网应用程序服务提供者提供人工智能生成合成服务的，互联网应用程序分发平台应当核验其生成合成内容标识相关材料。"**
  > 第八条：须"在用户服务协议中明确说明生成合成内容标识的方法、样式等规范内容"。
  > 第九条：提供不含显式标识内容的，须通过用户协议明确义务与责任，并"依法留存提供对象信息等相关日志不少于六个月"。
  > 第十条："任何组织和个人不得恶意删除、篡改、伪造、隐匿本办法规定的生成合成内容标识"。
  > 第十四条："本办法自 2025 年 9 月 1 日起施行。"
- 【官方】上引《标识办法》第一条所列上位法：《中华人民共和国网络安全法》《互联网信息服务算法推荐管理规定》《互联网信息服务深度合成管理规定》《生成式人工智能服务管理暂行办法》（后者 2023-08-15 施行）。
- 【二手·律所】[境外母公司采购境外生成式 AI、境内子公司开放 API 调用之合规分析——兼论"套壳"境外未备案大模型的监管红线](https://mlaw.wkinfo.com.cn/professional-articles/detail/NjAwMDI5NjczMjM%3D)（用于理解"套壳"风险，非官方）。
- 【镜像/官方】《App 审核指南》5.1.1(ix) 高度受监管领域、3.2.1(viii) 金融服务、3.1.1 IAP —— 见 [guidelines 索引](https://cdn.jsdelivr.net/gh/truongduy2611/app-store-preflight-skills@main/references/guidelines/README.md) 与 [5-legal.md](https://cdn.jsdelivr.net/gh/safaiyeh/app-store-review-skill@HEAD/rules/5-legal.md)。
- 【官方】[App Store Connect 出口合规说明](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance/)。
- 【未确认】以下三项：①"用户自带 Key 直连境外模型"是否需生成式 AI 备案；②记账类是否需中国区金融类资质/备案；③软著/商标是否被要求 —— **均未找到权威依据，需人工向 Apple / 工信部 / 网信办确认**。

**对本项目的具体影响（中国区上架 checklist）**
1. **必办**：工信部 App 备案（通过 App Store Connect 或接入服务商提交），拿到备案号 → 填入 ASC 相关字段；并在 App 内**显著位置展示备案号**（如"关于/设置"页）。
2. **必办**：若上线 AI 生成功能（AI 分类建议、AI 摘要、OCR 后自动生成文本等），准备**显式标识**（界面提示"内容由 AI 生成"）+ **隐式标识**（导出文件中写入生成属性/服务编码/内容编号），并在提审时按要求**说明是否提供 AI 生成合成服务**并提交标识材料。
3. **建议**：AI 功能在中国区**默认关闭或明确标注"需自行配置第三方服务"**，并核对所用第三方（百度）已依法备案；慎重处理"配置境外 API 端点"的入口文案。
4. **不强制但建议**：软著登记（有时被误传为必需；本次未找到强制依据）、商标注册（App 名称保护）。
5. **避免**：任何"理财/投资/收益预测"功能文案，以免被归入金融受监管类。

---

## 7. 年龄分级（2025–2026 新体系）

**结论**
- **必须**：Apple 已启用新分级体系 **4+ / 9+ / 13+ / 16+ / 18+**，并**移除了原有的 12+ 和 17+**。
- **必须**：所有 App/游戏的分级已于 **2026-01-31** 起**自动按新体系重新计算并生效**；开发者**必须在 2026-01-31 前**回答新版分级问卷，**逾期会被中断 App Store Connect 的更新提交**（即无法提交新版本直到补答）。**现状（2026-10-16）：该要求已全面生效，逾期未答 = 直接被卡提交。**
- **必须**：新版问卷新增了多项**强制问题**，覆盖：**App 内控制（In-App Controls）、App 能力（Capabilities）、医疗/健康内容、暴力主题**等；答案会被用于重算分级。
- **后续新增**：自 **2026-09** 起，提交时还需回答**社交媒体能力**相关问题；对含社交信息流的 App 会加 "Social Media" 描述符与 "Time Allowances" 类别（来源为第三方规则库引用 Apple 新闻链接，**建议以该 Apple 新闻页复核**）。
- **对本项目的实际分级**：一个**无 UGC、无广告、无网页浏览、无赌博/暴力/成人内容**的本地记账 App，预计为 **4+**。**AI 自由文本对话可能被计入"用户生成内容/未受控内容"风险**，若 AI 输出不受限（可能生成不当内容）应如实作答，必要时加内容过滤；否则分级与实际不符会被 2.3.6（诚实作答年龄分级）追究。

**依据**
- 【官方】[Age Rating Updates（Upcoming Requirements）](https://developer.apple.com/news/upcoming-requirements/?id=07242025a)：
  > "Since January 31, 2026 — Ratings for all apps and games on the App Store have been automatically updated to align with our new age rating system and will be reflected on Apple devices running a minimum of iOS 26, iPadOS 26, macOS Tahoe 26, tvOS 26, visionOS 26, and watchOS 26."
  > "**Provide responses to the updated age rating questions for each of your apps by January 31, 2026, to avoid an interruption when submitting your app updates in App Store Connect.**"
- 【媒体】[MacRumors, 2025-07-25: Apple Overhauls App Store Age Ratings](https://www.macrumors.com/2025/07/25/apple-overhauls-app-store-age-ratings/)（文中链接到 Apple 官方公告 [developer.apple.com/news/?id=ks775ehf](https://developer.apple.com/news/?id=ks775ehf)）：
  > "The company has added three new age rating tiers — **13+, 16+, and 18+** — to the existing **4+ and 9+** classifications. At the same time, the **12+ and 17+ categories are being removed**."
  > "Developers are now required to complete an updated version of that questionnaire, which includes several new mandatory questions covering **in-app controls, app capabilities, medical or wellness content, and violent themes**."
  > "After that date, developers who have not responded will be unable to submit new app updates in App Store Connect until they do so."
- 【官方】[Age ratings values and definitions（ASC Help）](https://developer.apple.com/help/app-store-connect/reference/age-ratings-values-and-definitions/) —— **该页面存在且为 Apple 官方定义页；本次抓取因页面导航过长被截断，未能逐条取得 4+/9+/13+/16+/18+ 的完整定义原文 → 该部分明细"未取得权威原文，建议人工打开页面核对"。**
- 【官方】[Set an app age rating（ASC Help）](https://developer.apple.com/help/app-store-connect/manage-app-information/set-an-app-age-rating/)。
- 【官方，待复核】社交媒体问题：<https://developer.apple.com/news/?id=tlur8uvi>（第三方规则库引用，本次未直接抓取）。
- 【镜像】[safaiyeh/app-store-review-skill SKILL.md](https://cdn.jsdelivr.net/gh/safaiyeh/app-store-review-skill@HEAD/SKILL.md)：列出 "Age rating questionnaire's social media capability questions answered (mandatory for submissions starting **September 2026**; apps with a social feed get a 'Social Media' descriptor and Time Allowances category)"，并注明其规则同步至 "Apple's **June 8, 2026** App Review Guidelines update"。

**对本项目的具体影响**
- **必办**：在 ASC 的 App Information 完成**新版年龄分级问卷**（含 in-app controls / capabilities / 医疗内容 / 暴力主题）；若已有 App 记录且从未作答，**补答前无法提交更新**。
- **预计结果**：4+。AI 功能若为**受限用途**（只做记账分类/摘要，不做开放式自由对话），在问卷中如实说明；若提供开放式 AI 对话，需考虑内容过滤与在问卷中如实申报，否则可能被判"分级不实"。
- 参考官方定义页逐条核对，避免因新增的"医疗/健康内容"问题（记账 App 可能涉及"健康支出"分类）误答导致分级偏高。

---

## 8. 当前高频被拒项（与"本地记账 + 自带 Key AI"最相关的 12 条）

> 以下每条给出**结论 → 依据 → 对本项目影响**。凡正文引用来自第三方规则镜像（非 Apple 页面直接抓取）的，已明确标注【镜像】。

### 8.1 Guideline 4.2 最低功能性（Minimum Functionality）
- **结论**：**必须**——App 必须超出"重新包装的网页"的水平，提供原生、有持久价值的功能。本项目是原生 SwiftUI 记账，**不构成风险**；但若某个页面只是 WebView 包壳会被拒。
- **依据**：【镜像·4-design.md】"Apps should include features, content, and UI elevating it beyond a repackaged website." / "App must be useful, unique, or 'app-like' — otherwise it doesn't belong on the App Store"。【官方】[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) §4.2。
- **影响**：无需改动；**不要**把"百度 OCR"或 AI 页面做成纯网页包壳。

### 8.2 Guideline 4.3(b) 类别饱和（记账属高饱和类别）
- **结论**：**建议重视**——4.3(b) 明确禁止提交"与商店中已广泛存在的 App 无法区分"的 App；新提交到饱和类别需要**明显不同或明显更优的体验**。Apple 于 **2026-06-08** 对 4.3(a)/4.3(b) **补充了依据说明与新示例**。记账属于典型饱和类别，**这是本项目最现实的被拒风险之一**。
- **依据**：【官方】[Updated Apple Developer Program License Agreement and App Review Guidelines now available, 2026-06-08](https://developer.apple.com/news/?id=a233fmpw)："> 4.3(a): clarifies the basis for the guideline and adds an example. > 4.3(b): clarifies the basis for the guideline and adds examples."【镜像·4-design.md】4.3(b)"Do not submit apps that are indistinguishable from what is already widely available… Saturated examples include dating, flashlight, sound effects, wallpaper, simple timers, and fortune telling apps. New submissions in saturated categories need a meaningfully different or improved experience."
- **影响**：**必须在 App 描述与截图里突出差异化**（例如：完全本地/隐私优先、自带 Key 的 AI 自动分类、多账本/多币种/导入导出能力、无广告无账号）；并在审核备注里写明与同类产品的差异点。

### 8.3 Guideline 4.1(c) 商标 / App 名称（2025-11 新增条文）
- **结论**：**必须**——2025-11-13 新增 4.1(c)：**未经对方开发者批准，不得在 App 的图标或名称中使用其他开发者的图标、品牌或产品名称**。名称长度上限 30 字符，不得在元数据中堆砌商标或写价格。
- **依据**：【官方】[Updated App Review Guidelines now available, 2025-11-13](https://developer.apple.com/news/?id=ey6d8onl)："> 4.1(c): This new guideline specifies that you cannot use another developer's icon, brand, or product name in your app's icon or name, without approval from the developer."【镜像·guidelines 索引】2.3.7 App Name/Keywords — "Max 30 chars; no trademark stuffing, no pricing in metadata"。
- **影响**：App 名称/副标题避免出现他人商标；**"Free/免费"等价格词不要出现在名称、副标题、关键词、截图（含截图内的 App 界面文字）里**。

### 8.4 "App 必须能在无网络下完成基本功能"——现行官方条文核查
- **结论**：**未找到权威依据**——本次检索**未发现** Apple 现行审核指南中有"App 必须在首次启动/无网络下可用"的独立强制条文。真正存在且相关的是：(a) 4.2 最低功能性；(b) 2.1 App 完整性；(c) 4.2.3(i) App 应能在不安装另一个 App 的情况下工作；(d) 审核员必须能**完整访问并测试**你的 App。**对本项目（纯本地记账）而言，核心记账功能本来就不依赖网络 → 天然合规**，无需为这条做改动。
- **依据**：【官方】[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) §2.1、§4.2、§4.2.3。【镜像·4-design.md】4.2.3(i) "App should work without requiring installation of another app."。【官方】指南"Before You Submit"原文（本次自 Apple 页面抓到）："**Enable backend services so that they're live and accessible during review**" 与 "Provide App Review with full access to your app."
- **影响**：**判为不适用**；但要在**审核备注**里说明：核心记账功能完全离线可用，AI 为可选增强功能，不配置 Key 也不影响记账。

### 8.5 Guideline 5.1.1(v) 账号删除
- **结论**：**不适用/不强制**——只有当 App **支持账号创建**时，才必须让用户在 **App 内**发起账号删除。**本项目无账号系统 → 该条不适用**，无需任何"删除账号"入口。（注意：不要因为"看起来更完整"而加一个假的账号系统，那会把这条义务引到自己身上。）
- **依据**：【镜像·5-legal.md】5.1.1(v)："Let users use app without login if no significant account-based features" / "If app supports account creation, users MUST be able to initiate account deletion within the app"；【官方·Apple 支持页】[Offering account deletion in your app](https://developer.apple.com/support/offering-account-deletion-in-your-app/)（该页被 5-legal.md 引用并说明：允许直接跳转到网页完成删除，但不接受"仅有说明文字/客服流程"）。
- **影响**：**不适用**。保持"无账号"是简化审核的最佳选择。

### 8.6 Guideline 5.1.1(i) 隐私政策必须"App 内可访问"
- **结论**：**必须**——隐私政策链接必须**同时**出现在：①App Store Connect 元数据；②**App 内易于访问的位置**。两者缺一都可能被拒。
- **依据**：【镜像·5-legal.md】5.1.1(i)："**MUST include privacy policy link in: App Store Connect metadata / Within app (easily accessible)**"；隐私政策须说明收集什么数据、如何收集、全部用途、**哪些第三方可访问用户数据（分析工具、广告网络、第三方 SDK）**、数据保留/删除政策、以及如何撤回同意与请求删除。【官方】[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) §5.1.1。
- **影响**：**必做**——在"设置/关于"页放可点击的隐私政策链接；隐私政策中必须写明"数据可能发送至用户自行配置的第三方 AI 服务（含 OpenAI 兼容服务、百度 OCR）及其隐私政策链接"，以及"开发者不留存、无服务器"。

### 8.7 Guideline 4.8 登录服务（Sign in with Apple 要求）
- **结论**：**不适用/不强制**——4.8 只在 App 使用**第三方/社交登录**来建立**主账号**时，才要求额外提供一个等效的、仅收集姓名+邮箱、允许隐藏邮箱、不收集行为用于广告的登录方式（Sign in with Apple 是最简做法）。**本项目无任何登录 → 完全不适用**，**不强制**接入 Sign in with Apple。
- **依据**：【镜像·4-design.md】4.8 全文要点与例外清单（"Exclusively using company's own account system"等）；【官方】[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) §4.8。
- **影响**：**不适用**。不要为了"保险"而加登录，反而会引入 5.1.1(v) 与 4.8 的义务。

### 8.8 Guideline 3.1.1 引导用户去外部支付
- **结论**：**必须**——App 内解锁数字功能/内容/订阅必须用 IAP；**不得**在 App 内（元数据同理）出现按钮、外链或其他"行动号召"引导用户到 IAP 之外的购买渠道（美国店面例外，欧盟/巴西另有条款）。**对本项目的特殊风险**：若在 App 内出现"去 OpenAI/百度 购买 API 额度"的按钮或链接，属于高危写法。**该情形是否构成 3.1.1 违规，本次未找到权威依据 → 建议保守处理。**
- **依据**：【镜像·3-business.md】3.1.1（必须用 IAP 的场景、禁止的替代机制）与 3.1.1(a)（外部购买链接需 entitlement，除美国店面外"apps AND their metadata may NOT include buttons, external links, or other calls to action that direct customers to purchasing mechanisms other than IAP"）；【官方】[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) §3.1.1 / §3.1.1(a) / §3.1.3。
- **影响**：**必做**——只提供"填写你自己的 API Key"输入框；**不做**任何跳转第三方付费页的按钮/链接；不要在描述里写"需自行购买第三方 API"这类带链接的引导（可在隐私政策/说明里以中性文字陈述事实）。

### 8.9 AI 生成内容的举报 / 过滤 / 年龄限制机制
- **结论**：**必须（若 AI 输出对用户可见且可能不当）**——① **1.2 用户生成内容**：含 UGC（含 AI 生成的对话/文本，Apple 在 4.7 中把 **chatbots** 明确列为适用对象）的 App 必须具备：**过滤令人反感内容的方法、举报机制并能及时响应、可取消违规用户资格、公开联系方式**；② **4.7.1**：非二进制内嵌软件（含 chatbot）须遵循 5.1 隐私、含内容过滤与举报机制、能及时响应、含屏蔽用户能力、遵循 3.1 支付；③ **1.2.1(a)（2025-11-13 新增）**：creator 类 App 须让用户识别超出年龄分级的内容，并用"基于已验证或已声明年龄"的限制机制限制未成年访问。
- **依据**：【官方】[Updated App Review Guidelines now available, 2025-11-13](https://developer.apple.com/news/?id=ey6d8onl)："> 1.2.1(a): This new guideline specifies that creator apps must provide a way for users to identify content that exceeds the app's age rating, and use an age restriction mechanism based on verified or declared age…" / "> 4.7: Clarifies that HTML5 and JavaScript mini apps and mini games are in scope of the guideline." / "> 4.7.5: Clarifies that apps offering software not embedded in the binary must provide a way for users to identify content that exceeds the app's age rating…"。【官方】[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) §1.2 中文版原文（本次抓到）："包含用户生成内容或社交网络服务的 App 必须满足以下条件：采用相应的方法来过滤令人反感的内容…制定一个机制，以举报攻击性内容并在出现问题时及时作出回应…若用户发布攻击性内容，可以取消其使用服务的资格…公布联系信息，以便用户与你联系。"；§1.2 还新增一段明确"删除违规内容是开发者的责任"，违规可导致下架。
- **影响**：**必做（AI 功能上线时）**：① 在 AI 输出界面提供**举报/反馈入口**；② 对模型输出做**内容过滤/系统提示约束**（至少防止生成明显不当内容）；③ 公开**联系方式**（1.5 也要求）；④ 若 AI 可产生开放式对话，需考虑接入年龄限制机制。**若把 AI 限定为"封闭式任务"（只做记账分类、固定格式摘要、不接受自由输入的开方式对话），可显著降低 1.2/4.7 的适用面**——这是对本项目最省成本的架构建议。

### 8.10 截图与预览规范（2.3.3 / 2.3.4）
- **结论**：**必须**——截图必须**展示 App 实际使用状态**，不能只是启动页/登录页；预览视频只能用**屏幕录制**、不得加设备边框或纯广告内容；截图数量与尺寸必须符合 ASC 规格；**若目标包含 iPad，则必须提供 iPad 尺寸截图**。**注意：2025+ 的截图规格有简化，具体像素要求本次未能从页面取得完整表格 → 请在 ASC 页面按最新表格核对。**
- **依据**：【镜像·guidelines 索引】2.3.3 Screenshots — "Must show app in use, not just splash/login screens"；2.3.4 Previews — "Video previews: screen captures only, no device frames"。【官方】[Screenshot specifications（ASC Help）](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/)。**该页面本次抓取因导航过长被截断，未能取得完整规格表 → "未找到完整权威原文"，需人工打开页面核对。**
- **影响**：**必做**——① 截图放真实记账界面（不是启动屏/纯 logo）；② 若保留 iPad，需额外准备 iPad 截图（这也是"改 iPhone-only"的又一好处）；③ 截图内**不要出现"免费/Free"字样或价格**（见 8.3）。

### 8.11 2.1 App 完整性 / 审核可测性（自带 Key 的 AI 怎么过审）
- **结论**：**必须**——提交的必须是**最终版本**，无占位内容；必须**向 App Review 提供完整访问权限**；**必须在审核备注中详细解释非显而易见的功能与 App 内购买**；若 App 含基于账户的功能，需提供有效演示账户或全功能演示模式。**对本项目的关键点**：如果 AI 功能需要用户自备 API Key 才能测试，审核员**无法测试**该功能 → 会在备注中被要求说明，极端情况下按 2.1 不完整被拒。**Apple 是否要求必须提供可用测试 Key，本次未找到明文条文 → 建议主动提供。**
- **依据**：【官方】[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) "Before You Submit"（本次抓到原文）："**Provide App Review with full access to your app.** If your app includes account-based features, provide either an active demo account or fully-featured demo mode, plus any other hardware or resources that might be needed to review your app (e.g. login credentials or a sample QR code)"；"**Include detailed explanations of non-obvious features and in-app purchases in the App Review notes**, including supporting documentation where appropriate"；"Ensure that all app information and metadata is complete and accurate"；§2.1 App Completeness。
- **影响**：**必做**——审核备注中写清：AI 功能是可选的、需要用户自备 Key；提供一个**可用的测试 Key/测试端点**或一个"演示模式"（内置假数据模拟 AI 输出）；说明**不配置 Key 时 App 的完整免费功能仍然可用**。这同时是对 4.2 与 8.4 的最佳回应。

### 8.12 权限预提示页文案（5.1.1(iv)）与评分提示（5.6.1）
- **结论**：**必须**——① 系统权限弹窗**之前**的自定义说明页，**只能有一个中性按钮**（如"继续"/"下一步"），**不得**使用"允许/启用/开启/授权"这类字样，也**不得**提供"取消/关闭"让其绕过系统弹窗；被拒后应说明影响并引导到"设置"，而不是再次索要；② 评分提示**必须使用系统 API**（`AppStore.requestReview` / `SKStoreReviewController`），自定义"给个 5 星好评"弹窗被禁。
- **依据**：【镜像·5-legal.md】5.1.1(iv)（含真实被拒文案原文："A custom message appears before the permission request, and to proceed users press a 'Enable Location' button. Use words like 'Continue' or 'Next' on the button instead."，并链接 Apple HIG [Pre-alert screens](https://developer.apple.com/design/human-interface-guidelines/privacy#Pre-alert-screens-windows-or-views)）；【镜像·5-legal.md】5.6.1 "MUST use the provided API to prompt for reviews — custom review prompts are disallowed"。【官方】[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) §5.1.1(iv)、§5.6.1。**上述"被拒文案原文"来自第三方镜像，标记为非官方预期文案。**
- **影响**：本项目若申请相机（拍票据 OCR）、通知等权限：**预提示页按钮必须写成"继续"**；不要在启动时一次性索要全部权限（应上下文触发）；评分一律走系统 API。

### 8.13 出口合规 / 加密（提交时的实务问题）
- **结论**：**必须**——App 使用 HTTPS（本项目要访问用户配置的第三方 API）属于使用加密，提交时需要在 App Store Connect 回答**出口合规（Export Compliance）**问题；通常"仅使用豁免加密（如标准 HTTPS/TLS）"可作为豁免处理，但必须如实回答。
- **依据**：【官方】[Overview of export compliance（ASC Help）](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance/)、[Determine and upload app encryption documentation](https://developer.apple.com/help/app-store-connect/manage-app-information/determine-and-upload-app-encryption-documentation)。
- **影响**：**必做**——在 ASC 完成出口合规问答；可在 Info.plist 设置 `ITSAppUsesNonExemptEncryption`（具体取值与法国等地区声明要求请以官方页面为准，**本次未逐条核对 → 建议照 ASC 提示操作**）。

---

## 9. 辅助功能与本地化

### 9.1 VoiceOver / Dynamic Type 是否强制
- **结论**：**不强制（未找到强制条文）**——本次检索**未找到** Apple 审核指南中"必须支持 VoiceOver/Dynamic Type，否则拒审"的强制条款，也**未找到**因此被拒的权威案例。Apple 的做法是**提供可自愿声明的 "Accessibility Nutrition Labels"（辅助功能营养标签）**，以及 HIG 层面的建议。**标注：未找到权威依据说明 VoiceOver 是硬性审核条件；如需绝对确定，需人工向 Apple 确认。**
- **依据**：【官方】[Prepare your app for Accessibility Nutrition Labels — Tech Talks](https://developer.apple.com/videos/play/tech-talks/111433/)（Apple 官方 Tech Talk，说明为 App Store 页面声明辅助功能支持，属**声明式标签**而非强制门槛）。【官方】[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) 全文中并未出现"必须实现 VoiceOver/Dynamic Type"的强制句（本次抓取范围内）。
- **对本项目的影响**：**建议（非必须）**——至少保证 Dynamic Type 不破版、主要操作有 accessibilityLabel，并考虑在 ASC 勾选辅助功能营养标签（对曝光与口碑有正向作用）。这不是上架阻塞项。

### 9.2 App 的"主语言"如何决定 / 没有 zh-Hans.lproj 会不会被标成英文
- **结论**：**建议立即修**——`CFBundleDevelopmentRegion` 的 **Apple 官方默认值是 `en-US`**（原文："Attributes: default value `en-US`"），其作用是"当系统找不到用户首选语言的资源时使用该语言"。因此**一个没有任何本地化目录、也没显式设置该键的 App，其 bundle 的默认开发语言就是 en-US（英文）** —— 这正是"中文硬编码 App 在 App Store 上主语言显示为英文"的根因。
- **正确修法（官方支持的两条路，建议都做）**：
  1. 在 `Info.plist` 显式设置 **`CFBundleDevelopmentRegion = zh-Hans`**（或 `zh_CN`）。
  2. 因为界面是**手工硬编码中文**（没有 .lproj 资源），应使用官方为这种情形准备的键 **`CFBundleLocalizations`**（官方定义：*"The localizations handled manually by your app."*），声明 `["zh-Hans"]`。这样即使没有 `zh-Hans.lproj`，也能正确向系统/商店声明支持简体中文。
  3. 同时删除/避免 `Base.lproj` 造成的英文默认（若 Xcode 模板生成了 `Base.lproj` 且 Development Region 为 English，则会继续把英文当默认）。
- **App Store Connect 侧**：创建 App 记录时必选 **Primary Language（主语言）**，并在 App Information 中管理本地化（[Localize app information](https://developer.apple.com/help/app-store-connect/manage-app-information/localize-app-information)）。**"产品页 Languages 列表精确由什么推导"未找到 Apple 官方明文说明 → 标注"未找到权威依据"**，但可确定的是：ASC 主语言字段 + bundle 的 `CFBundleDevelopmentRegion` / `CFBundleLocalizations` 是你能控制的两个抓手，**两者都应设为简体中文**。
- **是否强制为中文区做本地化**：**不强制**——审核指南中没有"上架中国区必须提供简体中文本地化"的要求（**未找到权威依据；这是负面结论**）。但主语言为英文会直接影响中国区曝光与用户观感，实务上**强烈建议**修正为 zh-Hans。

**依据**
- 【官方JSON】[CFBundleDevelopmentRegion](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundledevelopmentregion)：
  > Attributes: "**default value `en-US`**"
  > "The system uses this key as the language if it can't locate a resource for the user's preferred language."
- 【官方JSON】[CFBundleLocalizations](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundlelocalizations)（本次由 CFBundleDevelopmentRegion 页面的 seeAlso 区块取得其官方摘要）：
  > "**The localizations handled manually by your app.**"
- 【官方】[Localize app information（ASC Help）](https://developer.apple.com/help/app-store-connect/manage-app-information/localize-app-information)。

**对本项目的具体影响**
- **必做（成本极低、收益明确）**：`CFBundleDevelopmentRegion` 设为 `zh-Hans`；`CFBundleLocalizations` 声明 `zh-Hans`；ASC 的 Primary Language 设为"简体中文"。
- 这样即使仓库没有 `zh-Hans.lproj`、界面仍硬编码中文，App Store 也会把它当作简体中文 App，而不是英文 App。
- 若以后要正经做本地化，再引入 String Catalog（`.xcstrings`）并把 Development Region 保持为 `zh-Hans` 以免回退英文。

---

## 10. 来源清单（每条均已"最后确认时间：2026-10-16"核对）

**Apple 官方（一手）**
1. [Upcoming SDK minimum requirements, 2026-02-03](https://developer.apple.com/news/?id=ueeok6yw) — 2026-04-28 起必须 iOS 26 SDK
2. [Upcoming Requirements（总表）](https://developer.apple.com/news/upcoming-requirements/) — SDK 最低要求（2026-04-28）、iOS/iPadOS 最低部署目标 iOS 13（2026-09-09）、年龄分级（2026-01-31）
3. [App Store submissions now open for the latest OS releases, 2025-09-09](https://developer.apple.com/news/?id=6lxhtioi)
4. [App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)（英文；页面过长，本次抓取在 §1.1.6 处被截断）
5. [App 审核指南（中文官方版）](https://developer.apple.com/cn/app-store/review/guidelines/)（§1.2、§1.3、§1.4、§2.1 等中文原文取自此处）
6. [Updated Apple Developer Program License Agreement and App Review Guidelines now available, 2026-06-08](https://developer.apple.com/news/?id=a233fmpw) — 4.3(a)/4.3(b)/1.2/4.5.3 变更
7. [Updated App Review Guidelines now available, 2025-11-13](https://developer.apple.com/news/?id=ey6d8onl) — **5.1.2(i) 第三方 AI**、1.2.1(a)、4.1(c)、4.7/4.7.2/4.7.5、5.1.1(ix)
8. [TN3192: Migrating your app from the deprecated UIRequiresFullScreen key](https://developer.apple.com/documentation/technotes/tn3192-migrating-your-app-from-the-deprecated-uirequiresfullscreen-key)
9. [TN3208: Preparing your app's launch screen to meet App Store requirements](https://developer.apple.com/documentation/technotes/tn3208-preparing-your-apps-launch-screen-to-meet-app-store-requirements) — **ITMS-90870**
10. [Privacy manifest files](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files)
11. [Describing use of required reason API](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api) — **2024-05-01 起未申报不予接受**
12. [NSPrivacyAccessedAPIType（5 大类别 + 全部理由码）](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype)
13. [Third-party SDK requirements（强制清单 + 签名）](https://developer.apple.com/support/third-party-SDK-requirements/)
14. [App privacy details on the App Store（"Collect" 定义）](https://developer.apple.com/app-store/app-privacy-details/)
15. [Age Rating Updates（Upcoming Requirements）](https://developer.apple.com/news/upcoming-requirements/?id=07242025a)
16. [Age ratings values and definitions（ASC Help）](https://developer.apple.com/help/app-store-connect/reference/age-ratings-values-and-definitions/)
17. [Set an app age rating（ASC Help）](https://developer.apple.com/help/app-store-connect/manage-app-information/set-an-app-age-rating/)
18. [Screenshot specifications（ASC Help）](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications/)
19. [Localize app information（ASC Help）](https://developer.apple.com/help/app-store-connect/manage-app-information/localize-app-information)
20. [Overview of export compliance / Determine and upload app encryption documentation](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance/)
21. [CFBundleDevelopmentRegion](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundledevelopmentregion)（默认 `en-US`）/ [CFBundleLocalizations](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundlelocalizations)
22. [UIRequiresFullScreen](https://developer.apple.com/documentation/bundleresources/information-property-list/uirequiresfullscreen) / [HIG Layout → Adaptability](https://developer.apple.com/design/human-interface-guidelines/layout#Adaptability)
23. [Offering account deletion in your app](https://developer.apple.com/support/offering-account-deletion-in-your-app/)
24. [Apple 标准 EULA](https://www.apple.com/legal/internet-services/itunes/dev/stdeula/)
25. [Prepare your app for Accessibility Nutrition Labels（Tech Talks）](https://developer.apple.com/videos/play/tech-talks/111433/)
26. 年龄分级改版官方公告（经 MacRumors 引用，**建议人工打开复核**）：<https://developer.apple.com/news/?id=ks775ehf>；社交媒体分级问题（**待复核**）：<https://developer.apple.com/news/?id=tlur8uvi>

**中国政府 / 监管（一手）**
27. [工信部《关于开展移动互联网应用程序备案工作的通知》政策解读（湖南省通信管理局）](https://hunca.miit.gov.cn/zwgk/zcwj/zcjd/art/2023/art_888eed9c8e29444b8adf4787e2b26151.html)
28. [《人工智能生成合成内容标识办法》全文（网信办、工信部、公安部、广电总局；2025-09-01 施行）](https://www.scanju.gov.cn/xinwen/show/ee882005f8a52cda81b539ed2f1a472c.html)

**第三方镜像 / 媒体（用于补全文本，非 Apple 一手，已逐处标注）**
29. [App Store Review Guidelines 索引（第三方结构化副本，含 5.1.1(v)、4.8、3.1.2 等分项）](https://cdn.jsdelivr.net/gh/truongduy2611/app-store-preflight-skills@main/references/guidelines/README.md)
30. [subscription_metadata.md（3.1.2 披露清单 + 真实拒审原文）](https://cdn.jsdelivr.net/gh/truongduy2611/app-store-preflight-skills@main/references/rules/metadata/subscription_metadata.md)
31. [safaiyeh/app-store-review-skill SKILL.md（规则同步至 2026-06-08 指南更新）](https://cdn.jsdelivr.net/gh/safaiyeh/app-store-review-skill@HEAD/SKILL.md)
32. [rules/3-business.md](https://cdn.jsdelivr.net/gh/safaiyeh/app-store-review-skill@HEAD/rules/3-business.md) / [rules/4-design.md](https://cdn.jsdelivr.net/gh/safaiyeh/app-store-review-skill@HEAD/rules/4-design.md) / [rules/5-legal.md](https://cdn.jsdelivr.net/gh/safaiyeh/app-store-review-skill@HEAD/rules/5-legal.md)
33. [The Verge, 2025-11-13（引用 Apple 官方 changelog）](https://www.theverge.com/news/820634/apple-says-developers-must-get-permission-from-users-to-share-their-data-with-third-party-ai)
34. [TechCrunch, 2025-11-13](https://techcrunch.com/2025/11/13/apples-new-app-review-guidelines-clamp-down-on-apps-sharing-personal-data-with-third-party-ai/) / [IT之家, 2025-11-14（中文）](https://www.ithome.com/0/897/326.htm)
35. [MacRumors, 2025-07-25: Apple Overhauls App Store Age Ratings](https://www.macrumors.com/2025/07/25/apple-overhauls-app-store-age-ratings/)
36. [IT之家: 苹果更新 App Store 支持文档：上架 App 必须具备 ICP 备案号](https://www.ithome.com/0/722/535.htm)
37. [开发者论坛（现象证据，非官方）：Support for all orientations will soon be required](https://developer.apple.com/forums/thread/810952)、[Screen orientation on iPad](https://developer.apple.com/forums/thread/846108)、[ITMS-91053 讨论](https://developer.apple.com/forums/thread/749697)
38. [律所文章：境外生成式 AI 与"套壳"未备案大模型的监管红线（二手）](https://mlaw.wkinfo.com.cn/professional-articles/detail/NjAwMDI5NjczMjM%3D)

---

## 11. 明确"未找到权威依据 / 需人工确认"的清单（不编造）

1. **ITMS-90474 / ITMS-90475 在 2026 年的现行状态**（是否已被废除或替换）——未找到 Apple 官方页面。可确定的替代事实：TN3192 要求支持全部方向 + ASC 会警告 "Support for all orientations will soon be required"。
2. **上传校验的隐私清单错误码完整清单**（ITMS-91053/91054/91055/91056/91065 等）——未找到 Apple 官方汇总页。
3. **"用户自带 API Key 直连第三方 AI"是否计入 App Privacy 标签的"收集/共享"**——Apple 无专门条文；本报告按 "Collect" 定义与支付信息先例给出保守建议。
4. **Apple Foundation Models / Private Cloud Compute 是否需计入隐私标签**——未找到权威依据。
5. **用户为第三方 AI 服务（OpenAI/百度）向第三方付费，是否构成 3.1.1/3.1.3 违规**——未找到权威依据。
6. **"美国店面外部购买链接无需 entitlement"的官方条文**——仅见第三方摘要，未由 Apple 页面直接确认。
7. **中国区：用户自带 Key 直连境外模型是否需生成式 AI 服务备案**——未找到权威依据。
8. **中国区：记账类是否需金融类资质/备案**——未找到权威依据。
9. **中国区：软著/商标是否被强制要求**——未找到官方"强制"依据（倾向"不强制"）。
10. **年龄分级 4+/9+/13+/16+/18+ 的逐条定义原文**（页面被截断）——需人工打开 ASC 定义页核对；本报告的分级结论基于 Apple 官方"1 月 31 日自动切换"通知 + 权威媒体报道。
11. **截图规格的完整像素/数量表格**（页面被截断）——需人工打开 ASC 页面按最新表格核对。
12. **App Store 产品页 "Languages" 列表的精确推导规则**——未找到 Apple 官方明文；可控制的两个抓手是 ASC Primary Language 与 `CFBundleDevelopmentRegion` / `CFBundleLocalizations`。
13. **"App 必须能在无网络下完成基本功能"**——未找到现行审核指南的独立强制条文（判定为不适用）。
14. **"因缺少 VoiceOver/Dynamic Type 而被拒"**——未找到权威依据。

---

## 11.5 已核实仓库现状（2026-10-16 实读仓库，非推测）

调研后我实际检查了仓库的关键配置，结论比纯规则调研更具体。**已核实文件**：`App/YuzhangApp/Info.plist`、`App/YuzhangApp/PrivacyInfo.xcprivacy`、`App/yuzhang.xcodeproj/project.pbxproj`、`build/Yuzhang-202610131054.xcarchive/Products/Applications/yuzhang.app/Info.plist`（归档产物=真实生效值）。

| 项 | 仓库现状 | 判定 |
|---|---|---|
| 启动屏（第 0 节 B） | `Info.plist` 有 `UILaunchScreen = {}` | ✅ **已满足** TN3208 / ITMS-90870 |
| 隐私清单（第 3 节） | `PrivacyInfo.xcprivacy` 已存在：`NSPrivacyTracking=false`、`NSPrivacyTrackingDomains=[]`、`NSPrivacyCollectedDataTypes=[]`、`NSPrivacyAccessedAPITypes=[UserDefaults/CA92.1]` | ✅ **已满足** 必需理由 API 申报（若实际未用其他四类 API） |
| 出口合规（第 8.13 条） | `ITSAppUsesNonExemptEncryption = false` | ✅ **已设置** |
| **iPad 方向（第 2 节）** | 归档生效值：`UIDeviceFamily = [1, 2]`（iPhone+iPad）但 `UISupportedInterfaceOrientations = [Portrait]`，**无** `UISupportedInterfaceOrientations~ipad`，全仓库**无** `UIRequiresFullScreen` | 🔴 **确认存在风险**——正是 TN3192 描述的"iPad 目标 + 仅竖屏"组合；历史上会触发 ITMS-90474/90475（"iPad Multitasking support requires these orientations…"），iOS 27 下会导致缩放后布局崩坏 |
| **主语言（第 9.2 节）** | 归档生效值 **`CFBundleDevelopmentRegion = "en"`**（`Info.plist` 里写的是 `$(DEVELOPMENT_LANGUAGE)`，而 pbxproj **未设置** `DEVELOPMENT_LANGUAGE` → 取 Xcode 默认值 en）；**无任何 `.lproj` 目录**；**未声明** `CFBundleLocalizations` | 🔴 **确认存在缺陷**——你的猜测成立：App Store 会把开发语言/主语言识别为**英文** |
| **语音识别的隐私声明（新增发现）** | `Sources/YuzhangProduct/SpeechInput.swift` 创建 `SFSpeechAudioBufferRecognitionRequest()`，**未设置 `requiresOnDeviceRecognition = true`**；而 usage string 写"音频不会上传"/"录音仅在设备端识别"，隐私清单又声明不收集任何数据 | 🟠 **高风险待修**——`requiresOnDeviceRecognition` 未开启时，SFSpeechRecognizer 默认可能把音频送到 **Apple 服务器**识别。这与 usage string、隐私清单、隐私政策三处声明**可能不一致**，触及 5.1.1（告知须准确）、2.3（元数据须准确）与隐私标签准确性；且它构成**第 5 条出网路径**，而 `testNetworkSurfaceIsPinnedToTheDeclaredCalls` 只钉住了 4 条 |
| 5.1.2(i) 第三方 AI 显式同意 | 仓库中未检出独立的"AI 数据外发同意"门禁（`LegalText.swift` 有政策正文，`ConnectionTester.swift` 为连通性测试） | 🟡 **需核实/建议补齐**——5.1.2(i) 要求的是"**事先获得明确许可**"，仅在隐私政策里披露通常不够 |

**由此得到的三条确定性修复（优先级高于前文 P0）：**
1. **主语言**：在 `App/yuzhang.xcodeproj` 的两个 target 的 build settings 加 `DEVELOPMENT_LANGUAGE = zh-Hans`（或把 `CFBundleDevelopmentRegion` 直接硬编码为 `zh-Hans`），并给 `Info.plist` 增加 `CFBundleLocalizations = ["zh-Hans"]`；同时 ASC 的 Primary Language 选简体中文。改完重新归档，用 `plutil -p` 验证 `CFBundleDevelopmentRegion` 变为 `zh-Hans`。
2. **iPad**：把两个 target 的 `TARGETED_DEVICE_FAMILY` 从 `"1,2"` 改为 `"1"`（iPhone-only）——一次性消除 ITMS-90474/90475 风险、iOS 27 缩放崩坏风险、iPad 截图要求。若坚持保留 iPad，则必须加 `UISupportedInterfaceOrientations~ipad` 四方向并做自适应布局。
3. **语音识别**：给 `SFSpeechAudioBufferRecognitionRequest` 设 `requiresOnDeviceRecognition = true`（并用 `supportsOnDeviceRecognition` 做能力判断与降级）；若确实无法全程端上识别，则**必须改掉"音频不会上传"的表述**，同步修正 usage string、隐私清单、隐私政策与 `testNetworkSurfaceIsPinnedToTheDeclaredCalls` 的出网清单。

---

## 12. 给本项目的最短行动清单（按优先级）

| 优先级 | 动作 | 依据 |
|---|---|---|
| P0 | 核对 `Info.plist` 含 `UILaunchScreen`（或 storyboard 键），避免 `ITMS-90870` | TN3208 |
| P0 | 决定 iPad 策略：**建议 `TARGETED_DEVICE_FAMILY = 1`（iPhone-only）**；若保留 iPad 则补齐四方向 + 自适应 + 删除 `UIRequiresFullScreen` / `INFOPLIST_KEY_UIRequiresFullScreen` | TN3192 / HIG |
| P0 | 新增 `PrivacyInfo.xcprivacy`：`NSPrivacyTracking=false` + `NSPrivacyAccessedAPICategoryUserDefaults/CA92.1`（按实际补 `FileTimestamp/C617.1` 等） | Apple Privacy manifest 文档 |
| P0 | `CFBundleDevelopmentRegion = zh-Hans` + `CFBundleLocalizations = [zh-Hans]` + ASC Primary Language 设为简体中文 | CFBundleDevelopmentRegion/Localizations 文档 |
| P0 | AI 功能加"第三方 AI 数据披露 + 显式同意 + 可撤回"，隐私政策写明 OpenAI/百度及开发者不留存 | 5.1.2(i)（2025-11-13） |
| P1 | ASO：隐私政策 URL + Terms of Use (EULA) 链接写进（各语言）描述；订阅页展示标题/时长/价格/两条链接/恢复购买 | 3.1.2 |
| P1 | 完成新版年龄分级问卷（含 in-app controls / capabilities / 医疗 / 暴力） | Age Rating Updates |
| P1 | 中国区：App 备案号（并在 App 内显著展示）；AI 生成内容做显式+隐式标识；提审时说明 AI 服务情况 | 工信部备案通知；《标识办法》第四条/第五条/第七条 |
| P1 | 审核备注：说明 AI 为可选、提供测试 Key 或演示模式、核心记账完全离线可用 | 指南 "Before You Submit" / 2.1 |
| P2 | 4.3(b) 差异化叙事写进描述与截图；截图用真实界面、无价格词 | 4.3(b) / 2.3.3 / 2.3.7 |
| P2 | 权限预提示页按钮改中性词；评分走系统 API | 5.1.1(iv) / 5.6.1 |
| P2 | ASC 出口合规问答 | Export compliance |
| P3 | 辅助功能营养标签（自愿）；Dynamic Type 不破版 | Tech Talks 111433 |
