import XCTest
import Foundation
@testable import RelayServer

/// 转发决策核心的判定表。所有拒绝路径都在这一张表里，漏一条就是漏洞。
final class RelayCoreTests: XCTestCase {
    private var config: RelayConfig {
        RelayConfig(
            relayTokens: ["tok-1", "tok-2"],
            upstreamBaseURL: URL(string: "https://upstream.example/v1")!,
            upstreamAPIKey: "upstream-key",
            defaultModel: "agnes-3.0-flash",
            allowedModels: ["agnes-3.0-flash"]
        )
    }

    // MARK: 鉴权

    func testAuthorizeMatrix() {
        XCTAssertFalse(RelayCore.authorize(token: nil, config: config), "没带令牌")
        XCTAssertFalse(RelayCore.authorize(token: "tok-1", config: config), "缺 Bearer 前缀")
        XCTAssertFalse(RelayCore.authorize(token: "Bearer wrong", config: config))
        XCTAssertTrue(RelayCore.authorize(token: "Bearer tok-1", config: config))
        XCTAssertTrue(RelayCore.authorize(token: "Bearer tok-2", config: config))
    }

    // MARK: 路径

    func testOnlyTheSingleBusinessPathIsForwarded() {
        XCTAssertNotNil(RelayCore.upstreamURL(path: "/v1/chat/completions", config: config))
        XCTAssertNotNil(RelayCore.upstreamURL(path: "/chat/completions", config: config))
        XCTAssertNil(RelayCore.upstreamURL(path: "/v1/models", config: config), "模型清单会泄露上游信息，不开")
        XCTAssertNil(RelayCore.upstreamURL(path: "/v1/embeddings", config: config))
        XCTAssertNil(RelayCore.upstreamURL(path: "/admin", config: config))
    }

    // MARK: 请求体审查 + 模型改写

    func testBodyOverLimitIsRejected() {
        let big = Data(repeating: 0x61, count: 300_000)
        XCTAssertEqual(RelayCore.rewrite(body: big, config: config).failure, .tooLarge(limit: 262_144))
    }

    func testStreamingIsRejected() {
        let body = try! JSONSerialization.data(withJSONObject: ["model": "agnes-3.0-flash", "stream": true])
        XCTAssertEqual(RelayCore.rewrite(body: body, config: config).failure, .streamingNotSupported)
    }

    func testAutoModelIsRewrittenToTheDefault() throws {
        let body = try JSONSerialization.data(withJSONObject: ["model": "auto", "messages": []])
        let rewritten = try XCTUnwrap(RelayCore.rewrite(body: body, config: config).success)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: rewritten) as? [String: Any])
        XCTAssertEqual(object["model"] as? String, "agnes-3.0-flash", "auto 必须在服务端改写，客户端不知道上游模型名")
    }

    func testModelOutsideAllowlistIsRejected() throws {
        let body = try JSONSerialization.data(withJSONObject: ["model": "gpt-5", "messages": []])
        XCTAssertEqual(RelayCore.rewrite(body: body, config: config).failure, .modelNotAllowed("gpt-5"))
    }

    func testMissingModelWithoutDefaultIsRejected() {
        let strict = RelayConfig(
            relayTokens: config.relayTokens, upstreamBaseURL: config.upstreamBaseURL,
            upstreamAPIKey: config.upstreamAPIKey, defaultModel: nil
        )
        let body = try! JSONSerialization.data(withJSONObject: ["messages": []])
        XCTAssertEqual(RelayCore.rewrite(body: body, config: strict).failure, .noModelAvailable)
    }

    /// 非 JSON 请求体不在这里判——透传给上游，让它给出专业的格式错误。
    func testNonJSONBodyPassesThrough() {
        let body = Data("这不是 JSON".utf8)
        XCTAssertEqual(try RelayCore.rewrite(body: body, config: config).get(), body)
    }

    // MARK: 环境变量装配

    func testMissingEnvironmentVariablesAreNamed() {
        switch RelayConfig.fromEnvironment(["RELAY_TOKENS": "tok"]) {
        case .failure(let error):
            XCTAssertEqual(error.missing, ["UPSTREAM_BASE_URL", "UPSTREAM_API_KEY"], "缺失项要点名")
        case .success: XCTFail("应当失败")
        }
    }

    func testEnvironmentIsParsed() throws {
        let result = RelayConfig.fromEnvironment([
            "RELAY_TOKENS": " a , b , ",
            "UPSTREAM_BASE_URL": "https://up.example/v1",
            "UPSTREAM_API_KEY": "k",
            "UPSTREAM_DEFAULT_MODEL": "m1",
            "ALLOWED_MODELS": "m1, m2",
            "MAX_BODY_BYTES": "1024",
            "UPSTREAM_TIMEOUT_SECONDS": "7",
        ])
        let config = try result.get()
        XCTAssertEqual(config.relayTokens, ["a", "b"])
        XCTAssertEqual(config.allowedModels, ["m1", "m2"])
        XCTAssertEqual(config.maxBodyBytes, 1024)
        XCTAssertEqual(config.upstreamTimeoutSeconds, 7)
        XCTAssertEqual(config.defaultModel, "m1")
    }
}

extension Result where Failure == RelayRejection {
    var failure: RelayRejection? {
        if case .failure(let error) = self { return error }
        return nil
    }
    var success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }
    func get() throws -> Success {
        switch self {
        case .success(let value): return value
        case .failure(let error): throw error
        }
    }
}
