# 语账转发（relay.yuzhang.app）

路线 A 的服务端：**无状态** OpenAI 兼容中转。App（客户端已内置三层选择与同意门）
把请求发给它，它换上**服务端持有**的上游密钥转发给真正的模型服务商，响应原样返回。

## 不变量（对用户的承诺，均有测试守着）

| 承诺 | 落地 | 测试 |
| --- | --- | --- |
| 不落库 | 无数据库/文件/UserDefaults；计数器只是两个进程内整数，重启归零 | `NoPersistenceTests`（源码级：出现持久化 API 即红） |
| 不记内容 | 日志级别 warning，从不打印请求/响应体 | 代码评审 + 日志配置在 `entry.swift` |
| 令牌不出服务端 | 客户端只持转发令牌；上游密钥只在这个进程的环境变量里 | `RelayIntegrationTests.testForwardsToUpstream…` |
| 首次使用前同意 | 客户端 `CloudAIService.canUseRelay` 同意门（文案版本制），App Store 5.1.2(i) | 主仓 `CloudAIServiceTierTests` |
| Surface 最小化 | 只有 `POST /v1/chat/completions` 与 `GET /healthz`，其余 404 | `RelayCoreTests.testOnlyTheSingleBusinessPath…` |
| 模型白名单 | `ALLOWED_MODELS` 之外的模型一律 400，防令牌泄露后被当免费代理 | `RelayCoreTests.testModelOutsideAllowlist…` |
| 体积上限 | 默认 256KB，防令牌泄露后被当网盘/代理滥用 | `RelayCoreTests.testBodyOverLimit…` |
| 暂不支持流式 | `stream:true` → 400（App 本就不流式） | `RelayIntegrationTests.testStreamingRejected…` |

## 配置（全部环境变量，缺失项启动时点名报错并退出）

| 变量 | 必填 | 说明 |
| --- | --- | --- |
| `RELAY_TOKENS` | ✅ | 逗号分隔的转发令牌。**发放是手工的**：给内测用户发、收回就删 |
| `UPSTREAM_BASE_URL` | ✅ | 上游 OpenAI 兼容地址（例 `https://api.agnes-ai.cn/v1`） |
| `UPSTREAM_API_KEY` | ✅ | 上游密钥，只在服务端 |
| `UPSTREAM_DEFAULT_MODEL` | 建议 | 客户端传 `auto` 时改写成的模型 |
| `ALLOWED_MODELS` | 建议 | 模型白名单（逗号分隔），空 = 不限 |
| `MAX_BODY_BYTES` | | 默认 262144 |
| `UPSTREAM_TIMEOUT_SECONDS` | | 默认 60 |
| `PORT` | | Vapor 默认 8080 |

## 本地跑

```bash
cd Services/Relay
RELAY_TOKENS=dev-token \
UPSTREAM_BASE_URL=https://api.agnes-ai.cn/v1 \
UPSTREAM_API_KEY=sk-xxx \
UPSTREAM_DEFAULT_MODEL=agnes-3.0-flash \
ALLOWED_MODELS=agnes-3.0-flash,agnes-2.5-flash \
swift run RelayServer
# 另一个终端：
curl -s localhost:8080/healthz
curl -s localhost:8080/v1/chat/completions -H 'Authorization: Bearer dev-token' \
  -H 'Content-Type: application/json' -d '{"model":"auto","messages":[{"role":"user","content":"回复两个字：可用"}],"max_tokens":16}'
```

## 测试

```bash
cd Services/Relay && swift test
```

## 部署（需要用户操作的部分，按顺序）

1. **选机器**：任何能跑 Swift 5.9 的 Linux/macOS 盒子。
   **中国合规决策点**（需要拍板，不是技术问题）：
   - 部署在中国大陆 → 域名要 ICP 备案；转发服务属"信息网络通道"，建议法务确认是否触发算法备案/增值电信问题。
   - 部署在境外（香港等）→ 免备案但大陆访问质量要实测。
2. **跑起来**：建议 systemd 或容器；`swift build -c release` 后运行二进制。
3. **DNS/TLS**：`relay.yuzhang.app` 指过去；TLS 用反向代理（caddy/nginx）或 Vapor 前挂 LB。
4. **发令牌**：生成随机串（`openssl rand -hex 24`），加进 `RELAY_TOKENS` 重启；把令牌交给内测用户，
   用户在 App「我的 → 云端 AI → 语账转发」里填入并点同意。
5. **改上游**：换模型商只改 `UPSTREAM_*` 重启，客户端零改动（这正是三层设计的意义）。

## 已知边界（如实）

- 令牌发放是手工的，没有自助注册——内测阶段够用，公测前要评估是否值得建账号体系（那会违背"无状态"）。
- 不支持流式（App 不需要；要支持时需要 SSE 透传，重新评估"体积上限/超时"两条不变量）。
- 单实例。横向扩容前，"无状态"意味着可以直接起多实例挂 LB，无需会话粘性。
