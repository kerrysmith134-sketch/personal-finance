import Foundation
import YuzhangShared

// 云端 AI 的**联通测试**。
//
// 为什么必须有它：用户填完 API Key 点"保存生效"，此前的反馈只是**配置完整性检查**
// （`CloudAIStatus`：Key 非空、地址非空、模型非空 → 显示"已配置"）。
// 那**不代表真的连得上**——地址写错、Key 失效、模型名不存在、被限流、公司网络拦了，
// 全都显示成"已配置"。用户的实际感受就是"看着反馈了，但到底通没通不知道"。
//
// 这里做一次**最小的真实请求**，并把失败原因**分辨清楚**（这是关键：
// 401 与 404 的处理方式完全不同——一个是 Key 错，一个是地址错）。

/// 联通测试结果。刻意区分可操作的失败原因，而不是笼统的"失败"。
public enum ConnectionTestResult: Sendable, Equatable {
    case ok(model: String, latencyMilliseconds: Int, reply: String)
    /// 凭据被拒（401/403）：Key 错、过期、或没开通该模型。
    case unauthorized(status: Int)
    /// 地址或路径不对（404）：base URL 少了/多了 `/v1` 之类的版本段。
    case notFound(status: Int)
    /// 模型名不存在（部分服务返回 400 + 明确文案）。
    case modelRejected(status: Int, message: String)
    /// 被限流或余额不足（429 / 402）。
    case rateLimitedOrUnpaid(status: Int)
    /// 服务端故障（5xx）。
    case serverError(status: Int)
    /// 连不上（DNS / 超时 / 网络不通）。
    case unreachable(detail: String)
    /// 连上了但响应不是 OpenAI 兼容格式（多半是代理/网关拦了）。
    case unexpectedResponse(detail: String)

    public var isSuccess: Bool {
        if case .ok = self { return true }
        return false
    }

    /// 给用户看的一句话。**必须可操作**：说清是改 Key、改地址、还是等一会儿。
    public var message: String {
        switch self {
        case .ok(let model, let ms, let reply):
            return "连上了：\(model) 响应正常（\(ms) ms）。它回答「\(reply)」"
        case .unauthorized(let status):
            return "Key 被拒（HTTP \(status)）。检查 API Key 是否复制完整、是否已过期、账号是否开通了这个模型。"
        case .notFound(let status):
            return "地址不对（HTTP \(status)）。常见原因：地址少了或多了版本段——"
                + "多数服务是 `https://api.deepseek.com/v1` 这种形式（结尾带 /v1）。"
        case .modelRejected(let status, let message):
            return "模型名不被接受（HTTP \(status)）：\(message)。检查「模型名」是否与服务商文档一致。"
        case .rateLimitedOrUnpaid(let status):
            return "被服务商拒绝（HTTP \(status)）：可能是限流或余额不足。稍后重试或检查账户余额。"
        case .serverError(let status):
            return "服务商侧故障（HTTP \(status)）。稍后重试；这不代表你的配置有问题。"
        case .unreachable(let detail):
            return "连不上：\(detail)。检查网络/代理，以及地址是否写对。"
        case .unexpectedResponse(let detail):
            return "连上了但响应不是 OpenAI 兼容格式（\(detail)）。"
                + "若地址指向的是网页或网关而不是 API，请改成 API 端点。"
        }
    }
}

public enum ConnectionTester {
    /// 发一次最小请求。**不读账本、不带任何用户数据**（只发一句固定的话），
    /// 这样"测试连接"本身不会泄露隐私——它甚至不需要用户同意上传账目。
    public static func test(
        config: OpenAICompatibleConfig,
        session: URLSession? = nil
    ) async -> ConnectionTestResult {
        var urlRequest = URLRequest(url: config.baseURL.appending(path: "chat/completions"))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 超时收紧：测试要让用户等得下去，而不是像正式调用那样给 15s
        urlRequest.timeoutInterval = min(config.timeout, 10)

        let body: [String: Any] = [
            "model": config.model,
            "messages": [["role": "user", "content": "回复两个字：可用"]],
            "max_tokens": 16,
            "temperature": 0,
        ]
        urlRequest.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let activeSession = session ?? {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = min(config.timeout, 10)
            return URLSession(configuration: configuration)
        }()

        let started = Date()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await activeSession.data(for: urlRequest)
        } catch {
            return .unreachable(detail: shortDescription(error))
        }
        let elapsed = Int(Date().timeIntervalSince(started) * 1000)

        guard let http = response as? HTTPURLResponse else {
            return .unexpectedResponse(detail: "响应不是 HTTP")
        }

        switch http.statusCode {
        case 200..<300:
            guard let reply = Self.extractReply(from: data) else {
                return .unexpectedResponse(detail: "HTTP \(http.statusCode) 但读不到回复内容")
            }
            return .ok(model: config.model, latencyMilliseconds: elapsed, reply: reply)
        case 401, 403:
            return .unauthorized(status: http.statusCode)
        case 404:
            return .notFound(status: http.statusCode)
        case 429, 402:
            return .rateLimitedOrUnpaid(status: http.statusCode)
        case 400, 422:
            // 400 多半是模型名或参数问题——服务商通常会在 body 里说清，尽量透出原文
            return .modelRejected(status: http.statusCode, message: Self.extractErrorMessage(from: data) ?? "服务商未说明原因")
        case 500...:
            return .serverError(status: http.statusCode)
        default:
            return .unexpectedResponse(detail: "HTTP \(http.statusCode)")
        }
    }

    /// 从 OpenAI 兼容响应里取回复文本（与生产解析同构，但更宽松：测试只想知道"有回复"）。
    static func extractReply(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return String(content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24))
    }

    /// 取服务商的错误说明（OpenAI 兼容格式：`{"error":{"message":"..."}}`）。
    static func extractErrorMessage(from data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let error = object["error"] as? [String: Any], let message = error["message"] as? String {
            return String(message.prefix(120))
        }
        if let message = object["message"] as? String { return String(message.prefix(120)) }
        return nil
    }

    /// 错误描述压缩到一句话（`localizedDescription` 有时很长且带上下文噪音）。
    static func shortDescription(_ error: Error) -> String {
        let urlError = error as? URLError
        switch urlError?.code {
        case .timedOut: return "请求超时"
        case .cannotFindHost: return "域名解析不了（地址可能写错）"
        case .cannotConnectToHost: return "连不上主机（端口/代理问题）"
        case .notConnectedToInternet: return "当前没有网络"
        case .secureConnectionFailed, .serverCertificateUntrusted: return "TLS 证书校验失败（可能是代理）"
        default: return String(error.localizedDescription.prefix(80))
        }
    }
}
