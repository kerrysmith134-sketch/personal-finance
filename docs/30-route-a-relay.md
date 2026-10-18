# 30 · 路线 A：云端 AI 三层与转发服务

2026-10 拍板：云端 AI 走**三层**，默认路径对用户零门槛。

## 三层

| 层 | 数据去向 | 前置条件 | 客户端 |
| --- | --- | --- | --- |
| 端侧（默认） | 不出设备 | 无 | `CloudAIServiceTier.onDevice` |
| 语账转发 | 经 `relay.yuzhang.app`（无状态中转）发给上游模型商 | **点名供应商的同意**（5.1.2(i)，文案版本制，可撤回） | `CloudAIServiceTier.relay` |
| 自带 Key | 发给用户自己配置的服务商 | 用户自填 Key | `CloudAIServiceTier.ownKey` |

## 服务端

见 `Services/Relay/`（自包含 SwiftPM 包 + README 部署手册）。
不变量与对应测试：

- **不落库**：无数据库/文件/UserDefaults —— `NoPersistenceTests`（源码级，出现持久化 API 即红）
- 不记内容：日志 warning 级、从不打印请求/响应体
- 令牌不出服务端：客户端只持转发令牌，上游密钥只在服务端环境变量 —— 集成测试断言桩上游收到的是上游密钥
- 同意门在客户端网关层：没同意（或文案版本过期）连不出去 —— 主仓 `CloudAIServiceTierTests`
- Surface 最小化：只有 `POST /v1/chat/completions` + `GET /healthz`
- 模型白名单 / 体积上限 256KB / 暂不支持流式 —— 防令牌泄露后被滥用

## 状态（2026-10-18）

- ✅ 客户端三层 + 同意门 + 设置页（`29c7b21`）
- ✅ 服务端代码 + 19 条测试（决策表 10 + 集成 7 + 不落库守卫 1 + 环境 1）
- ⛔ **服务未部署**：需要选机器（中国境内要 ICP 备案，境外要实测访问质量——决策点见 Relay README）
- ⛔ 令牌发放是手工的（内测阶段够用；自助注册会违背"无状态"，公测前再议）
