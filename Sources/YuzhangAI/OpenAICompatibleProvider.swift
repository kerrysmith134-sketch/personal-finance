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

        let body = ChatRequest(
            model: config.model,
            messages: [
                .init(role: "system", content: request.systemPrompt),
                .init(role: "user", content: request.userContent),
            ],
            temperature: 0, // 结构化抽取需要确定性，温度 0
            response_format: .init(type: "json_object"),
            max_tokens: request.maxTokens
        )
        urlRequest.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else { throw LLMGatewayError.providerUnavailable }
        guard (200..<300).contains(http.statusCode) else {
            YuzhangLog.info("LLM HTTP \(http.statusCode)")
            throw LLMGatewayError.providerUnavailable
        }
        let content = try Self.contentString(from: data)
        return try Self.decodePayload(content, as: T.self)
    }

    // MARK: - 可测的解析步骤（generate 的纯函数部分）

    static func contentString(from data: Data) throws -> String {
        let chat = try? JSONDecoder().decode(ChatResponse.self, from: data)
        guard let content = chat?.choices?.first?.message?.content, !content.isEmpty else {
            throw LLMGatewayError.refusal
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
