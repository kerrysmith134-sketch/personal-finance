import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangAI

/// 云 AI 的**失败路径**：超时、限流、Key 失效、返回乱码、返回空内容。
///
/// 这些不是"如果"而是"一定"会发生的事。判据有两条：
///   1. **不能静默**——必须抛出可分辨的错误，让上层能如实告诉用户；
///   2. **不能把垃圾当答案**——schema 不合规就是不合规（Fail Closed），不能"尽力解析"。
final class CloudFailurePathTests: XCTestCase {
    private struct Payload: Codable, Sendable, Equatable {
        let answer: String
    }

    private func request() -> StructuredLLMRequest<Payload> {
        StructuredLLMRequest(
            promptVersion: "test-v1", schemaVersion: "test-1",
            systemPrompt: "系统提示", userContent: "用户内容",
            model: ModelDescriptor(provider: "test", model: "m"),
            maxTokens: 128
        )
    }

    private func provider(
        status: Int = 200,
        body: Data = Data(),
        error: Error? = nil,
        headers: [String: String] = [:]
    ) -> OpenAICompatibleProvider {
        StubProtocol.status = status
        StubProtocol.body = body
        StubProtocol.error = error
        StubProtocol.capturedRequest = nil
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: configuration)
        let config = OpenAICompatibleConfig(
            baseURL: URL(string: "https://api.example.com/v1")!, apiKey: "sk-test-secret",
            model: "test-model", timeout: 5
        )
        return OpenAICompatibleProvider(config: config, session: session)
    }

    private func chatBody(content: String) -> Data {
        Data(#"{"choices":[{"message":{"content":"\#(content.replacingOccurrences(of: "\"", with: "\\\""))"}}]}"#.utf8)
    }

    /// 从 URLProtocol 捕获的请求里取出 body（`httpBody` 在 URLProtocol 中恒为 nil）。
    static func drainBody(_ request: URLRequest?) -> Data? {
        guard let request else { return nil }
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    // MARK: - 成功路径（对照组）

    func testValidResponseDecodes() async throws {
        let provider = provider(body: chatBody(content: #"{"answer":"可以买"}"#))
        let result = try await provider.generate(request: request())
        XCTAssertEqual(result.answer, "可以买")
    }

    // MARK: - 失败路径

    /// Key 失效（401）→ 必须是可分辨的错误（上层要能告诉用户"Key 不对"）。
    func testUnauthorizedIsReported() async {
        let provider = provider(status: 401, body: Data(#"{"error":"invalid key"}"#.utf8))
        do {
            _ = try await provider.generate(request: request())
            XCTFail("401 不该成功")
        } catch {
            XCTAssertTrue(error is LLMGatewayError, "应抛 LLMGatewayError，实际 \(error)")
        }
    }

    /// 限流（429）→ 同样要抛错，不能返回空答案。
    func testRateLimitIsReported() async {
        let provider = provider(status: 429, body: Data("{}".utf8))
        do {
            _ = try await provider.generate(request: request())
            XCTFail("429 不该成功")
        } catch {
            XCTAssertTrue(error is LLMGatewayError)
        }
    }

    /// 服务端 500 → 抛错。
    func testServerErrorIsReported() async {
        let provider = provider(status: 500, body: Data("oops".utf8))
        do {
            _ = try await provider.generate(request: request())
            XCTFail("500 不该成功")
        } catch {
            XCTAssertTrue(error is LLMGatewayError)
        }
    }

    /// 网络层错误（超时/断网）→ 抛错，不能吞掉。
    func testTransportErrorIsReported() async {
        let provider = provider(error: URLError(.timedOut))
        do {
            _ = try await provider.generate(request: request())
            XCTFail("超时不该成功")
        } catch {
            XCTAssertTrue(error is LLMGatewayError || error is URLError, "实际 \(error)")
        }
    }

    /// 返回内容是空（推理模型把 token 全用在思考上时会发生）→ 必须当成**可重试的畸形响应**。
    ///
    /// 曾经这里断言的是 `.refusal`（"模型拒绝"），而 `isTransient` 把 refusal 判为不可重试——
    /// 于是一个**随机**的截断问题被永久定性为"模型不肯答"，用户只看到"AI 没回答"。
    /// 空 content 与"模型拒绝"是两回事：前者重试常常就好。
    func testEmptyContentIsRetryableMalformedResponse() async {
        let provider = provider(body: Data(#"{"choices":[{"message":{"content":""}}]}"#.utf8))
        do {
            _ = try await provider.generate(request: request())
            XCTFail("空内容不该当成有效答案")
        } catch let error as LLMGatewayError {
            if case .malformedResponse = error {
                XCTAssertTrue(AgentRuntime.isTransient(error), "空 content 应当可重试")
            } else {
                XCTFail("应为 malformedResponse，实际 \(error)")
            }
        } catch {
            XCTFail("应抛 LLMGatewayError.malformedResponse，实际 \(error)")
        }
    }

    /// 返回的不是 JSON → schemaViolation（Fail Closed，绝不"尽力解析"）。
    func testNonJSONContentIsSchemaViolation() async {
        let provider = provider(body: chatBody(content: "我不太确定，可能是可以买吧？"))
        do {
            _ = try await provider.generate(request: request())
            XCTFail("非 JSON 内容不该被接受")
        } catch let error as LLMGatewayError {
            if case .schemaViolation = error { /* 预期 */ } else { XCTFail("应为 schemaViolation，实际 \(error)") }
        } catch {
            XCTFail("应抛 schemaViolation，实际 \(error)")
        }
    }

    /// JSON 结构不对（字段名/类型不符）→ schemaViolation。
    func testWrongSchemaIsRejected() async {
        let provider = provider(body: chatBody(content: #"{"wrong_field":123}"#))
        do {
            _ = try await provider.generate(request: request())
            XCTFail("结构不符不该被接受")
        } catch {
            XCTAssertTrue(error is LLMGatewayError)
        }
    }

    /// 整个响应体不是 JSON → 抛错（不是崩，也不是空答案）。
    func testGarbageResponseBodyIsRejected() async {
        let provider = provider(body: Data("<html>502 Bad Gateway</html>".utf8))
        do {
            _ = try await provider.generate(request: request())
            XCTFail("非 JSON 响应体不该被接受")
        } catch {
            XCTAssertTrue(error is LLMGatewayError)
        }
    }

    // MARK: - 密钥不得经 URL 或请求体泄漏

    /// Key 只能放在 Authorization 头里；**不能**出现在 URL（会被写进日志/代理记录）。
    func testAPIKeyNeverTravelsInTheURL() async throws {
        let provider = provider(body: chatBody(content: #"{"answer":"ok"}"#))
        _ = try await provider.generate(request: request())
        let captured = try XCTUnwrap(StubProtocol.capturedRequest)
        XCTAssertFalse(captured.url?.absoluteString.contains("sk-test-secret") ?? false,
                       "Key 不该出现在 URL：\(captured.url?.absoluteString ?? "nil")")
        XCTAssertEqual(captured.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test-secret",
                       "Key 应放在 Authorization 头")
    }

    /// 系统提示与用户内容照常发送（这是它的用途），但**审计只存哈希**——
    /// 见 RecordingGatewayTests：账本内容不进审计原文。
    func testRequestCarriesPromptsAsExpected() async throws {
        let provider = provider(body: chatBody(content: #"{"answer":"ok"}"#))
        _ = try await provider.generate(request: request())
        // 注意：URLProtocol 里 `httpBody` 恒为 nil（URLSession 把 body 转成了 stream），
        // 必须读 httpBodyStream——第一次就是在这里踩了坑。
        let body = try XCTUnwrap(Self.drainBody(StubProtocol.capturedRequest))
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("用户内容"), "用户内容应被发送（那是它的用途）")
    }
}

/// 拦截 URLSession 的桩：可指定状态码/响应体/网络错误，并记录请求。
final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var error: Error?
    nonisolated(unsafe) static var capturedRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.capturedRequest = request
        if let error = Self.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: Self.status,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
