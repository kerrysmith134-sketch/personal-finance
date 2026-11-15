import Foundation
import YuzhangShared

// OpenAI 兼容 Provider（docs/04 §2 双轨策略的实现载体）：
// DeepSeek / 通义 Qwen / GLM / Kimi / OpenAI 均提供 OpenAI Chat Completions 兼容接口，
// 一个客户端即可覆盖中国区 + 全球两条路由；Anthropic 等专用协议后续按需增加。
// Schema-first：response_format=json_object + 强类型解码，失败抛 schemaViolation（Fail Closed）。

public struct OpenAICompatibleConfig: Sendable {
    public var baseURL: URL          // 如 https://api.deepseek.com/v1 或 https://api.openai.com/v1
    public var apiKey: String
    public var model: String
    public var timeout: TimeInterval

    public init(baseURL: URL, apiKey: String, model: String, timeout: TimeInterval = 15) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.timeout = timeout
    }
}

public final class OpenAICompatibleProvider: LLMGateway, @unchecked Sendable {
    private let config: OpenAICompatibleConfig
    private let session: URLSession

    /// `session` 可注入：让超时 / 限流 / 返回乱码这些**一定会发生**的失败路径可被确定性测试
    /// （默认仍是自己的 ephemeral 会话，生产行为不变）。
    public init(config: OpenAICompatibleConfig, session: URLSession? = nil) {
        self.config = config
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = config.timeout
            self.session = URLSession(configuration: configuration)
        }
    }

    private struct ChatRequest: Encodable {
        let model: String
        let messages: [Message]
        let temperature: Double
        let response_format: ResponseFormat
        let max_tokens: Int

        struct Message: Encodable {
            let role: String
            let content: String
        }
        struct ResponseFormat: Encodable {
            let type: String
        }
    }

    private struct ChatResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
                /// OpenAI 兼容协议里的显式拒绝字段（部分服务用它而不是 content）。
                let refusal: String?
            }
            let message: Message?
        }
        let choices: [Choice]?
    }

    public func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
        var urlRequest = URLRequest(url: config.baseURL.appending(path: "chat/completions"))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // 出网前的最后一道工序：号码类个人信息不出设备。
        // 脱敏组件不可用时**拒绝出网**（fail closed）——宁可这次不回答，也不发原文。
        guard let scrubbed = CloudScrubber.scrub(request.userContent) else {
            throw LLMGatewayError.sanitizationUnavailable
        }
        let body = ChatRequest(
            model: config.model,
            messages: [
                .init(role: "system", content: request.systemPrompt),
                .init(role: "user", content: scrubbed),
            ],
            temperature: 0, // 结构化抽取需要确定性，温度 0
            response_format: .init(type: "json_object"),
            max_tokens: request.maxTokens
        )
        urlRequest.httpBody = try JSONEncoder().encode(body)

        // 限流/暂时性故障**重试**（此前一次 429 就静默回落规则，用户看到的是"AI 时灵时不灵"）。
        // 只重试可恢复的状态：429 与 5xx；401/403/404 是配置错误，重试没有意义。
        var attempt = 0
        while true {
            let (data, response) = try await session.data(for: urlRequest)
            guard let http = response as? HTTPURLResponse else {
                throw LLMGatewayError.providerUnavailable
            }
            if (200..<300).contains(http.statusCode) {
                let content = try Self.contentString(from: data)
                return try Self.decodePayload(content, as: T.self)
            }
            let error = LLMGatewayError.httpFailure(status: http.statusCode)
            guard error.isRetryable, attempt < Self.maxRateLimitRetries else {
                YuzhangLog.info("LLM HTTP \(http.statusCode)（第 \(attempt + 1) 次，放弃）")
                throw error
            }
            attempt += 1
            YuzhangLog.info("LLM HTTP \(http.statusCode)，\(Self.retryDelay(attempt))s 后重试")
            try? await Task.sleep(nanoseconds: UInt64(Self.retryDelay(attempt) * 1_000_000_000))
        }
    }

    /// 限流重试次数上限：2 次（总计最多 3 次请求）。
    /// 再多的重试会让一次记账卡住十几秒，那不是"更可靠"，是"更难用"。
    public static let maxRateLimitRetries = 2

    /// 退避（秒）：0.8 → 2.0。免费额度常见窗口是 1 分钟，短退避只能救瞬时抖动，
    /// 但足以把"连续记几笔"从失败变成成功。
    public static func retryDelay(_ attempt: Int) -> Double {
        attempt <= 1 ? 0.8 : 2.0
    }

    // MARK: - 可测的解析步骤（generate 的纯函数部分）

    /// 从 OpenAI 兼容响应里取出正文。
    ///
    /// **畸形/空响应不是"模型拒绝"**：此前一律抛 `.refusal`，而
    /// `AgentRuntime.isTransient` 把 `.refusal` 判为**不可重试**——
    /// 于是一次截断、一次空 content（推理模型 token 被思考吃光就是这种）
    /// 就被记成"模型拒绝了"，连一次重试都拿不到。
    /// 这里按语义区分：
    ///   · 信封解析失败 / content 为空 → `.malformedResponse`（随机传输/截断问题，值得重试一次）
    ///   · 明确的拒绝文案（`refusal` 字段）→ `.refusal`（重试也不会有用）
    static func contentString(from data: Data) throws -> String {
        let decoded = try? JSONDecoder().decode(ChatResponse.self, from: data)
        guard let chat = decoded else {
            throw LLMGatewayError.malformedResponse("响应不是合法的 OpenAI 兼容信封")
        }
        // 有些服务把拒绝放在 message.refusal 里（而不是 content）
        if let refusal = chat.choices?.first?.message?.refusal, !refusal.isEmpty {
            throw LLMGatewayError.refusal
        }
        guard let content = chat.choices?.first?.message?.content, !content.isEmpty else {
            throw LLMGatewayError.malformedResponse("content 为空（可能是被 max_tokens 截断或服务端异常）")
        }
        return content
    }

    static func decodePayload<T: Decodable>(_ content: String, as type: T.Type) throws -> T {
        guard let data = content.data(using: .utf8) else { throw LLMGatewayError.schemaViolation("content 不是 UTF-8") }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw LLMGatewayError.schemaViolation(String(describing: error))
        }
    }
}
