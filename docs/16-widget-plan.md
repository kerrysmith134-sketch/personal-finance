# 16 · 主屏/锁屏小组件：已就绪的部分与阻塞点

> 目标：不打开 App 就能看到「可放心使用」——零操作获得价值，是最贴合
> "复杂留给我们、简单留给用户"的一层。本文记录**已完成**与**被什么阻塞**，避免下次重复排查。

## 已完成（代码已合并，可编译）

1. **共享快照的数据通路**（`App/YuzhangApp/WidgetSnapshot.swift`）
   - App 在每次刷新后把展示值写成一份 JSON：可放心使用、本月支出、月内进度、
     健康度、预算预警一句话、更新时间
   - **只共享快照，不共享账本本体**：小组件读时限极短（开 SQLite + 重放会超时），
     且账本不出 App 沙盒（隐私最小暴露面）
   - 读侧 `WidgetSnapshotStore.read()` 已就绪，供小组件 Timeline Provider 直接调用
2. **App Group entitlement**（`App/YuzhangApp/YuzhangApp.entitlements` + project.yml 接线）
   - Group ID：`group.app.yuzhang.shared`
3. 失败可诊断：App Group 不可用时留日志（`App Group 容器不可用…`），
   而不是静默无数据

## 阻塞点（实测确认，不是猜测）

`xcrun simctl get_app_container <dev> com.yuzhang.app groups` 为空；
构建产物 `codesign -d --entitlements -` 显示 entitlement 为**空字典**。

根因：**本机没有任何代码签名身份**（`security find-identity -v -p codesigning` = 0 valid），
模拟器构建在无签名身份时会把 entitlements 丢掉 → `containerURL(forSecurityApplicationGroupIdentifier:)`
返回 nil → 快照写入被跳过。

因此**没有添加 Widget Extension target**：加进去也只能显示引导态（"打开语账"），
且小组件效果必须手动添加到主屏才能看到，我无法在此环境验证——不做不可验证的交付。

## 解封步骤（三步，账号到位即可完成）

1. **加入 Apple Developer Program**（付费），在 Xcode 登录该账号
2. 在开发者后台 **Identifiers → App Groups** 创建 `group.app.yuzhang.shared`，
   并把它加到主 App 与小组件两个 App ID 上（改 provisioning profile）
3. 添加 Widget Extension target（`App/YuzhangWidget/`）：
   - `SafeToSpendWidget`：`.systemSmall` 显示可放心使用 + 预算预警；
     `.accessoryRectangular` 供锁屏（iOS 16+）
   - Timeline Provider 直接调用现成的 `WidgetSnapshotStore.read()`；
     无快照时显示"打开语账"引导态
   - `AppIntentTimelineProvider` + 刷新策略：`.after(30 分钟)`，
     并在 App 写快照后调用 `WidgetCenter.shared.reloadAllTimelines()`

## 为什么先做 Siri 而不是小组件

Siri「还能花多少」（已上线）与小组件提供同类价值（零操作获取），
但 Siri 路径**可自动化测试**（App Intent 的 perform 返回可断言），
小组件不行。所以在账号阻塞期先交付可验证的那条路，把小组件留给能验证的时候。
