import Foundation

// 转发的**决策核心**（纯函数，可测）：
//   鉴权 → 体积上限 → 模型改写/白名单 → 上游 URL。
// 刻意把所有拒绝路径放在这里而不是路由层：这些是隐私与成本承诺的执行点，
// 必须能被一张判定表一次性测全（见 RelayCoreTests）。

public struct RelayConfig: Sendable {
    /// 允许使用的转发令牌（Bearer）。**发放是手工的**：把令牌交给内测用户，收回就从集合里删掉。
    /// 刻意不建数据库——"不落库"是对用户的承诺，令牌列表用环境变量即可。
    public var relayTokens: Set<String>
    /// 上游（OpenAI 兼容）地址与密钥。密钥只存在服务端环境里，**永远不会下发给客户端**。
    public var upstreamBaseURL: URL
    public var upstreamAPIKey: String
    /// model == "auto" 或缺省时改写成的上游模型；nil = 不改写（要求请求自带合法模型名）。
    public var defaultModel: String?
    /// 模型白名单；空 = 不限制（默认建议配上，防令牌泄露后被当免费代理刷别的模型）。
    public var allowedModels: Set<String>
    /// 请求体上限。小票文本/口径摘要远用不了 256KB；这条主要为了"令牌泄露也不能被当网盘用"。
    public var maxBodyBytes: Int
    public var upstreamTimeoutSeconds: Int64

    public init(
        relayTokens: Set<String>, upstreamBaseURL: URL, upstreamAPIKey: String,
        defaultModel: String? = nil, allowedModels: Set<String> = [],
        maxBodyBytes: Int = 262_144, upstreamTimeoutSeconds: Int64 = 60
    ) {
        self.relayTokens = relayTokens
        self.upstreamBaseURL = upstreamBaseURL
        self.upstreamAPIKey = upstreamAPIKey
        self.defaultModel = defaultModel
        self.allowedModels = allowedModels
        self.maxBodyBytes = maxBodyBytes
        self.upstreamTimeoutSeconds = upstreamTimeoutSeconds
    }

    /// 装配失败的原因列表。
    public struct ConfigurationError: Error, Equatable, Sendable {
        public var missing: [String]
        public init(missing: [String]) { self.missing = missing }
    }

    /// 从环境变量装配。缺失项会**点名**返回，不静默用默认值——配置错误要在启动时炸出来。
    public static func fromEnvironment(_ env: [String: String]) -> Result<RelayConfig, ConfigurationError> {
        var missing: [String] = []
        func require(_ key: String) -> String? {
            let value = env[key].map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            if value.isEmpty { missing.append(key) }
            return value.isEmpty ? nil : value
        }
        let tokens = require("RELAY_TOKENS")
        let upstream = require("UPSTREAM_BASE_URL")
        let upstreamKey = require("UPSTREAM_API_KEY")
        // 刻意**不被短路**：把缺失项一次点全，省得用户改一轮环境变量重启一次
        guard let tokens, let upstream, let upstreamKey else { return .failure(.init(missing: missing)) }
        guard let url = URL(string: upstream), url.scheme != nil else {
            return .failure(.init(missing: ["UPSTREAM_BASE_URL 不是合法 URL：\(upstream)"]))
        }
        let set = { (raw: String) -> Set<String> in
            Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        }
        return .success(RelayConfig(
            relayTokens: set(tokens),
            upstreamBaseURL: url,
            upstreamAPIKey: upstreamKey,
            defaultModel: env["UPSTREAM_DEFAULT_MODEL"].flatMap { $0.isEmpty ? nil : $0 },
            allowedModels: set(env["ALLOWED_MODELS"] ?? ""),
            maxBodyBytes: env["MAX_BODY_BYTES"].flatMap(Int.init) ?? 262_144,
            upstreamTimeoutSeconds: Int64(env["UPSTREAM_TIMEOUT_SECONDS"].flatMap(Int.init) ?? 60)
        ))
    }
}

public enum RelayRejection: Error, Equatable {
    case unauthorized
    case tooLarge(limit: Int)
    case streamingNotSupported
    case modelNotAllowed(String)
    case noModelAvailable
    case pathNotFound

    public var status: UInt {
        switch self {
        case .unauthorized: return 401
        case .tooLarge: return 413
        case .streamingNotSupported: return 400
        case .modelNotAllowed, .noModelAvailable: return 400
        case .pathNotFound: return 404
        }
    }

    /// 给客户端的错误体。**固定文案，不带上游细节**——上游返回的原始错误才会透传；
    /// 这里是转发器自己的拒绝，说清楚就行，不暴露内部配置。
    public var body: String {
        let message: String
        switch self {
        case .unauthorized: message = "无效的转发令牌"
        case .tooLarge(let limit): message = "请求体超过上限 \(limit) 字节"
        case .streamingNotSupported: message = "转发暂不支持流式（stream=true）"
        case .modelNotAllowed(let model): message = "模型不在允许名单：\(model)"
        case .noModelAvailable: message = "请求未指定模型，转发也未配置默认模型"
        case .pathNotFound: message = "未知路径"
        }
        return #"{"error":{"message":"# + "\"" + message + "\"}}"
    }
}

public enum RelayCore {
    /// 鉴权：Bearer 令牌必须在配置集合内。常量时间比较不做——令牌泄露的攻击面是"盗刷"，
    /// 不是时序侧信道（拿不到差异就伪造不了别人的令牌，且每个令牌等价）。
    public static func authorize(token: String?, config: RelayConfig) -> Bool {
        guard let token, token.hasPrefix("Bearer ") else { return false }
        return config.relayTokens.contains(String(token.dropFirst("Bearer ".count)))
    }

    /// 路径映射：只放行 /v1/chat/completions（Surface 越小越安全；/v1/models 也不开——
    /// 它会把上游的模型清单泄露给客户端，客户端要什么模型在同意页与文档里写）。
    public static func upstreamURL(path: String, config: RelayConfig) -> URL? {
        guard path == "/v1/chat/completions" || path == "/chat/completions" else { return nil }
        return config.upstreamBaseURL.appending(path: "chat/completions")
    }

    /// 请求体审查 + 模型改写。返回改写后的请求体（或拒绝原因）。
    /// **唯一一处会碰请求内容的地方**，做完立刻交给转发管道，全程不写日志、不落盘。
    public static func rewrite(body: Data, config: RelayConfig) -> Result<Data, RelayRejection> {
        guard body.count <= config.maxBodyBytes else { return .failure(.tooLarge(limit: config.maxBodyBytes)) }
        let object: [String: Any]
        do {
            guard let decoded = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                return .failure(.noModelAvailable)
            }
            object = decoded
        } catch {
            // 上游会给出更专业的 JSON 错误；这里不替它做格式校验，直接透传原文让它判。
            return .success(body)
        }
        if (object["stream"] as? Bool) == true { return .failure(.streamingNotSupported) }
        let model = object["model"] as? String
        if model == nil || model == "auto" || model?.isEmpty == true {
            guard let replacement = config.defaultModel else { return .failure(.noModelAvailable) }
            var rewritten = object
            rewritten["model"] = replacement
            if let data = try? JSONSerialization.data(withJSONObject: rewritten) { return .success(data) }
            return .success(body)
        }
        if !config.allowedModels.isEmpty, let model, !config.allowedModels.contains(model) {
            return .failure(.modelNotAllowed(model))
        }
        return .success(body)
    }
}
