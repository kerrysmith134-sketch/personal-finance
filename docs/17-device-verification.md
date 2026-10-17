# 17 · 真机验证清单（装了之后照着走）

> 目的：模拟器测不出来的东西（真机性能、麦克风/语音、通知、后台行为、真实手感）
> 在这一轮一次性验完，并留下可回传的证据。
> 装机命令：`./scripts/run-device.sh`（Release 性能用 `YZ_RELEASE=1 ./scripts/run-device.sh`）

## 前置条件

> **2026-10-13 实测更新：三项全部已就绪，不再是阻塞。**
> 本节此前记录的是"三项全缺"的状态，已过期。

| 条件 | 实测状态（2026-10-13） |
| --- | --- |
| 开发者模式 | ✅ **Enabled**（`devicectl device info details` → `Developer Mode Status: Enabled (1)`） |
| 配对 | ✅ **paired + booted**（设备：iPhone 15 Pro / UDID `00008130-000C59023E08001C`） |
| 签名身份 | ✅ 有效证书 `Apple Development: kerry.chu@icloud.com`，团队 `XC9LAN9MW9` |
| 账号类型 | ✅ **付费 Apple Developer Program**（证书 `O=Kerry Chu, OU=XC9LAN9MW9`；非 Personal Team）→ TestFlight 可用 |

装机命令：`./scripts/run-device.sh`（Release 性能用 `YZ_RELEASE=1 ./scripts/run-device.sh`）

**已知的偶发问题（脚本已自动重试）**：`devicectl device install app` 会偶发
`IXRemoteErrorDomain error 6 (Connection interrupted)`，原样重试即成功。
脚本现在会自动重试一次；若两次都失败，按提示检查：**iPhone 是否锁屏**（最常见）、
数据线接触、设备信任状态。

## A. 冷启动与性能（模拟器数字不可信）

模拟器冷启动 35-40 秒是**模拟器自身的开销**，真机才是真实体验。验证方式：

1. 装上后**先启动一次**（预热），然后从后台彻底划掉
2. 再点开并**掐表**，目标：**首屏 < 1.5s**（App 内已埋点，见下）
3. 读数：`LaunchMetrics` 会把各阶段耗时写进 UserDefaults，无需 Xcode：
   - 用 Xcode → Window → Devices and Simulators → 选设备 → 查看 App 容器，
     或直接看 App 内「我的 → 关于」是否要加展示（当前未展示，需要读容器 plist）
   - 关键阶段：`store-open` / `refresh-done` / `home-first-frame`
4. 记账手感：说一句话 → 草稿出现 → 右滑确认，目标**全流程 < 10s**（含语音识别）

## B. 语音记账（只有真机能测）

- 首次按住麦克风 → 应弹**麦克风 + 语音识别**两个权限；拒绝后应能打字兜底（不崩）
- 说「昨天咖啡 35」「午饭 25」→ 草稿金额/日期/分类正确
- 嘈杂环境/方言口音下的识别质量（决定是否需要开启云端补全）
- 锁屏或切后台后再回来，语音会话应能正常重启

## C. 通知与提醒（模拟器不完全可信）

- 我的 → 自主授权里提醒为「自动」：首次应请求通知权限
- 目标/订阅到期的提醒能否按时到达（可临时把时间设近一点验证）
- 通知点开后应回到 App（而非无响应）

## D. 后台与数据安全

- 切到后台再回来：数据仍在（WAL checkpoint 在退后台时执行）
- 强制杀掉 App 再开：账目完整、无重复（幂等键）
- 正确性抽查：记一笔 → 立即看首页「可放心使用」与账本汇总是否同步变化

## E. 票据识别（真机拍照）

- 拍一张真实小票 → 识别出金额与商户 → 一键确认
- 试试光线差/褶皱的小票，记录失败率与失败时的提示是否可操作

## F. AI 能力（接云端模型时）

- 我的 → 云端 AI 打开并填 Key（或保持关闭：应完全可用，只是没有 AI 措辞/编排）
- 问「这个月过得紧不紧」（开放问题）→ 应看到「AI 查询了 …」工具轨迹 + 直接回答
- 问「房贷 100 万 30 年 4.1% 每月还多少」→ 离线也应给出月供与计算口径
- 观察：一次问答的**等待时间**（真机网络更好，应明显快于模拟器）

## G. 需要回传给开发者的证据

1. 冷启动三阶段耗时（A.3 的读数）
2. 语音识别失败/错错的例子（原文 + 错误结果），用于补语料
3. 票据识别失败的照片（可选，能帮很大忙）
4. 任何崩溃：设置 → 隐私与安全性 → 分析与改进 → 分析数据 → 找 `yuzhang` 开头的日志
5. 手感反馈：哪一屏还是太长、哪个交互别扭、哪个数字看不懂

## H. 已知在真机上会不同的地方

> **2026-10-13 更新**：账号是**付费** Apple Developer Program，下面三条里
> "免费账号的限制"已不成立——**小组件、iCloud 同步、TestFlight 现在都可以做**。

- **小组件 / App Groups**：entitlement 已从 `App/project.yml` 注释掉（历史原因：当初判断是免费账号）。
  付费账号下可以启用：取消注释 + 后台创建 `group.app.yuzhang.shared` + 建 Widget Extension。
  快照层（`WidgetSnapshotStore`）已就绪且被测试覆盖。见 [docs/16](16-widget-plan.md)。
- **iCloud 同步**：同理可以做了；当前过渡方案仍是「我的 → 数据与换机 → JSON 备份/恢复」。
- **TestFlight**：可用。一键脚本 `YZ_TEAM_ID=XC9LAN9MW9 ./scripts/release-testflight.sh`
  （见 [docs/11](11-testflight.md)）。前置：App Store Connect 里需存在 bundle id `com.yuzhang.app`。
