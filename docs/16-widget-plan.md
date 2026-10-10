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

---

## 补记（2026-10-10）：共享快照层已完成并接上；小组件本体仍等付费账号

### 本轮做完的（可测、不依赖付费账号）
1. **发现并修掉一个真实缺口**：`WidgetSnapshot` 的**写入从未被调用**（App 内零引用）——
   也就是说即便小组件早就存在，也只会永远显示"无数据"。
   现在 `refresh()` 与 `退后台` 各写一次。
2. 快照逻辑从 App 壳迁到 **`Sources/YuzhangProduct/WidgetSnapshot.swift`**（可测层），
   并补了两件小组件最要紧的事：
   - **过期判定**：`read()` 返回 `.missing / .fresh / .stale(age:)`，
     保鲜期 6 小时；过期要标注"数据较旧"，**绝不把旧数字当现值显示**。
     另外"来自未来"的快照（用户改过系统时间）也视为 stale，否则会永远显示为最新。
   - **向前兼容**：加 `schemaVersion`，缺字段按 1 处理；缺可选字段（如 `budgetAlert`）返回 nil
     而不是解码失败；结构真的对不上时返回 `.missing`（显示引导态，而不是渲染半截数字）。
3. 8 项测试覆盖：往返、缺失、过期、边界、未来时间、旧格式解码、损坏数据、写失败返回 false。

### 还没做、且**必须等付费账号**的（不要提前写）
- **小组件扩展 target**：需要在 Xcode 里新增 `.app-extension`，它会引入自己的 bundle id 与
  描述文件。当前免费 Personal Team 下的真机安装路径是**可用的**，加扩展有把它弄坏的风险，
  而扩展拿不到 App Group 就**没有任何数据可显示**（快照在 group 容器里）。
  所以本轮**刻意不建扩展**：写了也验不了，还可能连带破坏已能用的安装流程。
- **App Groups 能力 + `group.app.yuzhang.shared`**：免费账号不支持（`App/project.yml` 里
  entitlements 已注释并写明原因）。

### 有付费账号后的步骤（照做即可）
1. 在开发者后台创建 App Group `group.app.yuzhang.shared`，给主 App 与小组件都勾上；
2. 建 widget extension（`WidgetKit` + `SwiftUI`），bundle id 形如 `com.yuzhang.app.widget`；
3. 小组件里：`import YuzhangProduct`，用 `WidgetSnapshotStore.read()` 的三种状态渲染——
   `.missing` → 「打开语账开始记账」；`.stale` → 数据下方标注「数据较旧，打开同步」；
   `.fresh` → 正常展示；`budgetAlert` 有值时优先显示（最有行动价值）；
4. 取消 `project.yml` 里 entitlements 的注释，重建描述文件；
5. 真机验证：记账 → 退后台 → 看小组件是否更新；再确认过期标注在 6 小时后出现。
