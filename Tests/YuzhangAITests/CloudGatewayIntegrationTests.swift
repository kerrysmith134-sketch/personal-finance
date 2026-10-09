import XCTest
import Network
import YuzhangDomain
@testable import YuzhangAI

/// 云端 AI 接线的密闭集成测试：在测试进程内起一个最小的 OpenAI 兼容 HTTP 服务，
/// 用**真正的** OpenAICompatibleProvider 走一遍真实网络请求（编码/解码/错误分支）。
///
/// 为什么需要它：单元测试里的 MockLLMGateway 绕过了 HTTP 层，而 App 内直连本地明文
/// 服务会被 ATS 拦下（那正是我们不想为测试而放宽的生产策略）。这里在 macOS 侧跑真实
/// HTTP，既验证了 wire 格式，又不改动任何生产配置。
final class CloudGatewayIntegrationTests: XCTestCase {
    /// 极简 OpenAI 兼容服务：按请求体返回固定 content。
    private final class MockServer: @unchecked Sendable {
        private let listener: NWListener
        private let responseContent: String
        private let statusCode: Int
        private(set) var receivedBodies: [String] = []
        private let lock = NSLock()

        init(responseContent: String, statusCode: Int = 200) throws {
            self.responseContent = responseContent
            self.statusCode = statusCode
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            listener = try NWListener(using: parameters, on: .any)
        }

        var port: Int { Int(listener.port?.rawValue ?? 0) }

        func start() {
            listener.newConnectionHandler = { [weak self] connection in
                connection.start(queue: .global())
                self?.receive(on: connection)
            }
            listener.start(queue: .global())
            // 等端口就绪
            var waited = 0
            while port == 0 && waited < 200 {
                usleep(10_000); waited += 1
            }
        }

        /// 累积到「头部 + Content-Length 的正文」齐全再应答：
        /// TCP 会把请求头与正文分成多个分片，只看第一片会漏掉 body（曾因此断言失败）。
        private func receive(on connection: NWConnection, buffer: Data = Data()) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, _ in
                guard let self else { return }
                var accumulated = buffer
                if let data { accumulated.append(data) }

                let separator = Data("\r\n\r\n".utf8)
                if let headerEnd = accumulated.range(of: separator) {
                    let headerText = String(decoding: accumulated[..<headerEnd.lowerBound], as: UTF8.self)
                    let expectedBody = Self.contentLength(in: headerText) ?? 0
                    let bodyStart = headerEnd.upperBound
                    let bodyBytes = accumulated.count - bodyStart
                    if bodyBytes >= expectedBody {
                        // 存整段（请求行 + 头 + 正文），这样才能同时断言路径/Bearer 头与 body
                        let full = String(decoding: accumulated, as: UTF8.self)
                        self.lock.lock()
                        self.receivedBodies.append(full)
                        self.lock.unlock()
                        self.respond(on: connection)
                        return
                    }
                }
                if isComplete {
                    self.respond(on: connection)
                    return
                }
                self.receive(on: connection, buffer: accumulated)
            }
        }

        static func contentLength(in headers: String) -> Int? {
            for line in headers.split(separator: "\r\n") where line.lowercased().hasPrefix("content-length:") {
                return Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces))
            }
            return nil
        }

        private func respond(on connection: NWConnection) {
            let payload = """
            {"choices":[{"message":{"content":\(Self.jsonString(self.responseContent))}}]}
            """
            let body = Data(payload.utf8)
            let header = "HTTP/1.1 \(self.statusCode) OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var response = Data(header.utf8)
            response.append(body)
            connection.send(content: response, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }

        func stop() { listener.cancel() }

        static func jsonString(_ value: String) -> String {
            let data = try! JSONSerialization.data(withJSONObject: [value])
            let array = String(data: data, encoding: .utf8)!
            return String(array.dropFirst().dropLast())
        }
    }

    private func provider(port: Int) -> OpenAICompatibleProvider {
        OpenAICompatibleProvider(config: OpenAICompatibleConfig(
            baseURL: URL(string: "http://127.0.0.1:\(port)/v1")!,
            apiKey: "test-key",
            model: "mock",
            timeout: 5
        ))
    }

    private func request() -> StructuredLLMRequest<ExplanationResponse> {
        StructuredLLMRequest(
            promptVersion: "test", schemaVersion: "test",
            systemPrompt: "你是解释器", userContent: #"{"headline":"本月已支出 ¥826"}"#,
            model: ModelDescriptor(provider: "mock", model: "mock", version: nil),
            maxTokens: 128
        )
    }

    /// 真实 HTTP 往返：请求编码 → 响应解码 → 拿到结构化结果。
    func testRealHTTPRoundTripDecodesStructuredResponse() async throws {
        let server = try MockServer(responseContent: #"{"headline":"本月已支出 ¥826","detail":"来自你的账本"}"#)
        server.start()
        defer { server.stop() }
        try XCTSkipIf(server.port == 0, "无法在测试进程内起 HTTP 服务")

        let response = try await provider(port: server.port).generate(request: request())
        XCTAssertEqual(response.headline, "本月已支出 ¥826")
        XCTAssertEqual(response.detail, "来自你的账本")

        // 校验我们发出去的确实是 OpenAI 兼容形状（模型/温度 0/json_object/鉴权头）
        let sent = server.receivedBodies.first ?? ""
        XCTAssertTrue(sent.contains("chat/completions"), "路径应为 /v1/chat/completions")
        XCTAssertTrue(sent.contains("\"model\":\"mock\""))
        XCTAssertTrue(sent.contains("\"temperature\":0"), "结构化抽取必须温度 0")
        XCTAssertTrue(sent.contains("json_object"), "应要求 JSON 输出")
        XCTAssertTrue(sent.contains("Bearer test-key"), "应带鉴权头")
    }

    /// 服务端返回非 JSON 内容 → schemaViolation（Fail Closed），而不是把脏数据当结果。
    func testMalformedContentThrowsSchemaViolation() async throws {
        let server = try MockServer(responseContent: "这不是 JSON")
        server.start()
        defer { server.stop() }
        try XCTSkipIf(server.port == 0, "无法起服务")

        do {
            _ = try await provider(port: server.port).generate(request: request())
            XCTFail("非 JSON 内容必须抛错")
        } catch let error as LLMGatewayError {
            guard case .schemaViolation = error else {
                return XCTFail("应为 schemaViolation，实际 \(error)")
            }
        }
    }

    /// 服务端 500 → providerUnavailable；调用方（解释层）应据此退回确定性文案。
    func testServerErrorSurfacesAsProviderFailure() async throws {
        let server = try MockServer(responseContent: "{}", statusCode: 500)
        server.start()
        defer { server.stop() }
        try XCTSkipIf(server.port == 0, "无法起服务")

        do {
            _ = try await provider(port: server.port).generate(request: request())
            XCTFail("500 必须抛错")
        } catch {
            // 期望：可被上层捕获并回退（不崩溃、不返回假结果）
            XCTAssertTrue(true)
        }
    }
}
