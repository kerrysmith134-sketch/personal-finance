# 41 · 外部阻塞项执行手册（需要账号/资质/决定的部分）

> 来源：docs/40 A 组。这些项**代码已就绪，只差外部动作**；本文按"点哪里、填什么、验什么"写清，
> 避免每次都要重新考古。

## 1. Apple Developer Program（解锁 TestFlight / App Store / 沙盒购买 / 推送 / CloudKit）

1. 注册付费开发者账号（$99/年，个人/公司；公司需 D-U-N-S）。
2. Xcode → Settings → Accounts 登录；`DEVELOPMENT_TEAM` 已在 `App/project.yml` 写死为 `XC9LAN9MW9`
   （换成你的 Team ID 即可）。
3. 在 ASC 创建 App 记录：Bundle ID `com.yuzhang.app`、名称「语账」、主语言简体中文、SKU 自定。
4. 真机安装：`./scripts/run-device.sh`（免费 Personal Team 也能装，但 7 天过期，且**不能**用推送/CloudKit/TestFlight）。
5. TestFlight 上传：`./scripts/release-testflight.sh`（README 有参数说明；历史上报
   `exportArchive Failed to Use Accounts` = 没登录账号）。

## 2. IAP 商品与定价（代码已有 StoreKit 2 骨架 + FeatureGate）

1. ASC → Features → In-App Purchases：按 `App/YuzhangApp/Products.storekit` 里的 3 个 productID 创建
   （订阅组 + 买断），价格待你拍板（docs/21 建议 ¥38/年 + ¥88 买断；现文档 ¥68/年）。
2. 订阅组配置：同一组内升级/降级规则；审核备注写清"核心功能免费，Pro 解锁云端深度洞察与自动化"。
3. 沙盒测试：ASC → Users → Sandbox Testers 建一个测试账号；真机/模拟器登录后跑购买/恢复/宽限期。
4. 本仓库已有 `App/YuzhangTests/StoreKitPurchaseE2ETests.swift`（YZ_E2E=1 时用 StoreKit 配置跑 5 条），
   本地验证过 5/5；ASC 配置完成后用沙盒账号再验一次真实链路。

## 3. App Store 提审材料（代码侧已备）

- 隐私清单：`App/YuzhangApp/PrivacyInfo.xcprivacy` ✅；隐私标签在 ASC 勾"Data Not Collected"
  （依据 docs/22）。
- 启动屏：`UILaunchScreen: {}` ✅（iOS 27 SDK 必须，ITMS-90870 会拒）。
- 设备族：`TARGETED_DEVICE_FAMILY=1`（v1.0 只 iPhone，避免 iPad 强制缩放）✅。
- 主语言：`zh-Hans` 已声明 ✅。
- 截图：模拟器可用 `UIWalkthroughTests` 生成（`/tmp/yz-ui-screenshots`），上传前按 6.9"/6.5" 规格补。
- 审核备注模板见 docs/29 §7。

## 4. 备案与合规（需主体资质，非代码可完成）

- ICP/App 备案：境内分发需要，含后台服务信息（当前无后台，relay 未部署）。
- 算法备案评估：当前形态为本地规则 + 用户自填 Key，风险较低但需专业意见（docs/19）。
- 商标：建议注册第 9/42 类。

## 5. 中继服务（Route A relay，可选）

- 代码与部署说明在 docs/30-route-a-relay.md；需要一台机器（境外实测访问质量，或境内 + 备案）。
- 不部署时的默认路径：三层网关（规则 → 端侧 FM → 用户自配 Key 云端），功能完整、只是没有托管中继。

## 6. 真机验证（docs/24，人工）

- 语音 8 句、3 张真实小票、冷启动掐表、断网降级、Siri、通知、小组件、手感。
- 崩溃报告：iPhone 设置 → 隐私与安全性 → 分析与改进 → 分析数据 → `yuzhang-*.ips`。
- 拿到 .ips 后按 docs/35 分诊（EXC_BREAKPOINT=算术 trap、EXC_BAD_ACCESS=并发/内存、jetsam=OOM）。

## 7. 真实用户数据（决定 V7 升档阈值与首记时长）

- 上线 TestFlight 后采集：Time to First Record、Capture Success Rate、Action Completion、Goal Achievement。
- V7 升档（`AutonomyEscalationAdvisor` 的建议阈值）需用真实接受率标定后再放宽。

## 8. UI 自动化的确定性依赖（供 CI/本地使用）

UI 测试用 Debug 开关避免"点引导"的时序问题（Release 构建里这些开关物理不存在）：
- `-yuzhang.debugSkipOnboarding YES`：直接视为已完成引导；
- `-yuzhang.debugSkipLegalNotice YES`：跳过隐私告知弹层；
- `-yuzhang.debugResetLocalState YES`：清掉跨用例残留（教育已读等）。
`ui-nightly.yml` 已按同一方式运行；本地命令见 App/project.yml 的 `yuzhangUITests` scheme 注释。
