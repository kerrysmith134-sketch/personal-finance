# 29 · 开发环境自检与已知环境坑（2026-10-19）

> 这份文档只解决一件事：**"我这台机器现在能不能构建/测试/归档？不能的话卡在哪、怎么修。"**
> 它记的是**环境事实**，不是项目纪律；项目纪律见 [docs/27](27-development-invariants.md)。

## 0. 一条命令自检

```bash
./scripts/gate.sh; echo "exit=$?"
```

看**退出码**（不要数日志里的 error 行）。`0` = 构建 + 全量测试 + App 构建三步都过。
非零时按下表定位——三个坑都真实发生过，且都伪装成"项目坏了"。

## 1. 坑：`swift test` 报 `signal 5 / library load disallowed by system policy`

**症状**

```
error: Process '.../swiftpm-testing-helper ...' exited with unexpected signal code 5
swiftpm_testing_helper/Entrypoint.swift:34: Fatal error: Failed to open test bundle ...
(code signature in <...> '...' not valid for use in process: library load disallowed by system policy)
```

**根因**：`.build` 里残留着**上一代 Xcode 链接出来的测试产物**（本机 2026-10-16 19:02 把 Xcode
更新到 27.1，`.build/out` 还是 26.x 链接的）。重新签名的 bundle 也救不回来——不是签名坏了，
是**产物与当前工具链不匹配**。表现是 5 个测试 bundle 全部加载失败，看起来像"整个测试体系坏了"。

**修复**

```bash
rm -rf .build/out .build/cache .build/scratch .build/repositories
swift build --build-tests     # 用当前工具链重建
swift test
```

**教训**：`swift build` 成功**不代表**测试能跑——增量构建会复用旧产物。换 Xcode 版本后，
清一次 `.build/out` 是标准动作。

## 2. 坑：`xcodebuild` 报 `exit 70 / A required plugin failed to load`

**症状**

```
DVTPlugInLoading: Failed to load code for plug-in com.apple.dt.IDESimulatorFoundation
  Library not loaded: /Library/Developer/PrivateFrameworks/CoreSimulator.framework/...
xcodebuild failed to load a required plug-in. ... try running 'xcodebuild -runFirstLaunch'
```

**根因**：Xcode 的**首启组件没装完**（Xcode 27.1 就地更新中途被打断 / 组件被清）。
`xcodebuild` 无论目标是不是模拟器，都会加载 `IDESimulatorFoundation`，所以**真机归档也会被它挡住**。

**修复**

```bash
sudo xcodebuild -runFirstLaunch     # 装回组件（首次可能还要跑两遍）
xcodebuild -version                 # 确认可用
```

> 实测（2026-10-19）：在**允许写入 Xcode 组件目录**的环境里，这条命令以普通用户身份也能跑通
> （输出 `Install Succeeded`）——它失败通常不是权限声明的问题，而是**写不进 `/Library/Developer`**。
> 若确实没有写权限，就在 Terminal 里用 `sudo` 跑；仍失败则从 App Store 重装 Xcode
> （或删掉 `/Applications/Xcode.app` 后重装）。

**在修好之前怎么验证 App 层代码**（本轮用的替代方案，**不替代**正式构建）：

```bash
# ① 用 iOS 模拟器 SDK 交叉编译整包（不需要 CoreSimulator）
SIMSDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
swift build --triple arm64-apple-ios18.0-simulator --sdk "$SIMSDK"

# ② 对 App/YuzhangApp 做类型检查（App target 不在 SPM 里，这一步能抓出编译错误）
swiftc -typecheck -swift-version 6 -sdk "$SIMSDK" \
  -target arm64-apple-ios18.0-simulator \
  -I .build/out/Products/Debug-iphonesimulator \
  App/YuzhangApp/*.swift
```

⚠️ 这两步**不能**替代 `xcodebuild` 构建：资产目录（AppIcon/AccentColor）、Info.plist 合并、
链接与签名都不在检查范围内。上架前必须让真 `xcodebuild` 绿。

## 3. 坑：找不到 `xcodegen`

**症状**：`command -v xcodegen` 为空；`scripts/release-testflight.sh` / `run-device.sh` 预检直接 fail；
而 `App/yuzhang.xcodeproj` 被 `.gitignore` 忽略 → 干净克隆**没有工程文件**，必须先生成。

**两条路**

1. `brew install xcodegen`（首选）。
2. 本机 brew 权限受限时（本沙箱即如此：`/opt/homebrew` 不可写），把官方 release 放到工程内：

```bash
mkdir -p .tools && curl -fSL -o /tmp/xcodegen.zip \
  https://github.com/yonaskolb/XcodeGen/releases/latest/download/xcodegen.zip
unzip -q /tmp/xcodegen.zip -d /tmp/ && cp -R /tmp/xcodegen .tools/xcodegen
.tools/xcodegen/bin/xcodegen --version
```

两个发布脚本都会按 **`$XCODEGEN` → PATH → `.tools/xcodegen/bin/xcodegen`** 的顺序自动解析，
不需要改 PATH。`.tools/` 已在 `.gitignore` 里（不进版本库）。

## 4. 沙箱/CI 里的 SwiftPM 缓存

在受限沙箱（只允许写工作区）里跑 `swift build`，会看到：

```
error opening '.../C/clang/ModuleCache/...' for output: Operation not permitted
warning: ~/Library/Caches/org.swift.swiftpm is not accessible or not writable
```

SwiftPM 要写两个**用户级**目录（Darwin 缓存区与 `~/Library/Caches`）。沙箱里要么放开这两个路径，
要么把 `TMPDIR` 指到可写目录（只能解决前者，`~/Library/Caches` 仍需可写）：

```bash
mkdir -p /tmp/yz-tmp
TMPDIR=/tmp/yz-tmp swift build \
  -Xcc -fmodules-cache-path=/tmp/yz-tmp/clang-cache \
  -Xswiftc -module-cache-path=/tmp/yz-tmp/swift-cache
```

（manifest 编译仍会读 `~/Library/Caches/org.swift.swiftpm`；该目录不可写时只是告警，不影响编包。）

## 5. 本轮实测基线（2026-10-19，Xcode 27.1 / Swift 6.4 / macOS 27.0.1）

| 检查 | 命令 | 结果 |
| --- | --- | --- |
| 内核构建 | `swift build` | ✅ 11s，仅 Vision 模块既有 `@preconcurrency` 提示 |
| 全量测试 | `swift test` | ✅ **1196 条执行 / 0 失败**（574 + 335 + 287，另 3 项墙钟基准按设计跳过） |
| App 层类型检查 | `swiftc -typecheck … App/YuzhangApp/*.swift` | ✅ 0 error（iOS 27.1 SDK，Swift 6） |
| App 构建（模拟器） | `xcodebuild … -sdk iphonesimulator` | ✅ **BUILD SUCCEEDED**（先 `xcodebuild -runFirstLaunch` 补齐了缺失组件） |
| 门禁全流程 | `./scripts/gate.sh` | ✅ 退出码 0（构建 → 1196 条测试 → App 构建） |
| 工程生成 | `.tools/xcodegen/bin/xcodegen generate` | ✅ `TARGETED_DEVICE_FAMILY = 1`、版本键生效 |

## 6. 上架前必须过的三道环境检查

```bash
sudo xcodebuild -license accept                      # 许可
sudo xcodebuild -runFirstLaunch                      # Xcode 组件（模拟器/设备支持）
security find-identity -v -p codesigning             # 必须出现 Apple Distribution: ...
```

前两条是"机器能不能干活"，最后一条是"**能不能上架**"——免费 Personal Team 只有
Apple Development（7 天有效），没有 Apple Distribution 就无法归档上架，
详见 [docs/reviews/REVIEW-2026-10-16-appstore-readiness.md](reviews/REVIEW-2026-10-16-appstore-readiness.md) §2。

## 7. 坑：StoreKit 购买链路在"没有模拟器运行时"的机器上验不了

**现象**：把 `Products.storekit` 交给 `SKTestSession(contentsOf:)` 能加载成功，
但 `Product.products(for:)` 返回**空数组**——看起来像"商品配置写错了"。

**根因**：StoreKit 的测试会话需要**被测 App 作为宿主**（Xcode 里把单元测试 target 的
`TEST_HOST` 指向 App）。SwiftPM 的独立测试 bundle 不是 App 上下文，所以解析不到商品。
这一步与 `.storekit` 文件内容无关（文件本身是有效的，`plutil`/JSON 校验都通过）。

**两条可行路径**

```bash
# 路径 A：装 iOS 模拟器运行时
xcodebuild -downloadPlatform iOS          # 数 GB
```

# 路径 B：真机 + 沙盒账号（需要付费账号 + App Store Connect 里已建好三个商品）
```

**在拿到运行时之前，能验到哪一步**（本轮已做）：

| 层次 | 怎么验 | 状态 |
| --- | --- | --- |
| `.storekit` 文件合法性与商品 ID 一致 | 静态门禁 `testStoreKitConfigurationMatchesProductIDs` | ✅ |
| 权益判定语义（撤销/过期/宽限期/买断/未知商品） | 纯逻辑 `EntitlementResolver` + 6 条单元测试 | ✅ |
| 真实 `Product.products` / `purchase()` / `restore()` | 需要 App 宿主（模拟器或真机） | ⛔ 未验 |

**结论**：`.storekit` 与 scheme 已配好，缺的只是"一台能跑 App 的机器"。
在这之前，购买链路的**逻辑**已经被测试钉住，但**接口**没有——上架前必须人工点一遍。

**实测（2026-10-21）**：在本机的受限沙箱里跑 `xcodebuild -downloadPlatform iOS`，进程
**3 分钟 0 CPU、0 条 TCP 连接**（`ps` + `lsof` 确认），磁盘也不增长——它卡在连不上 Apple 的
运行时分发服务，不是"网速慢"。所以本轮改为**让端到端测试在 CI 里跑**：

- `.github/workflows/ci.yml` 的 `ios-tests` job：`xcodegen generate` → 取第一台可用 iPhone 的
  UDID（不写死机型）→ `xcodebuild test`；
- 本地 `gate.sh` 用 `build-for-testing` 至少保证**测试代码能编译**（只 `build` 的话
  测试 target 坏了也不会有任何提示）。
