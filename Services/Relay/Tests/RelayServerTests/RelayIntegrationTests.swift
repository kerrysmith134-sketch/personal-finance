import XCTest
import Foundation
import Vapor
@testable import RelayServer

/// 真实 HTTP 集成：进程内起转发服务 + 起一个**桩上游**，验证整条转发链。
/// 与主仓 CloudGatewayIntegrationTests 同一思路：mock 掉上游，但 HTTP 层是真的。
final class RelayIntegrationTests: XCTestCase {
    private var app: Application?
    private var port = 0
    private var upstream: StubUpstream!

    private struct ConfigBox: @unchecked Sendable { var value: RelayConfig }
    nonisolated(unsafe) private static var configBox: ConfigBox?

    override func setUp() async throws {
        upstream = try StubUpstream()
        upstream.start()
        Self.configBox = ConfigBox(value: RelayConfig(
            relayTokens: ["tok-test"],
            upstreamBaseURL: URL(string: "http://127.0.0.1:\(upstream.port)/v1")!,
            upstreamAPIKey: "upstream-key",
            defaultModel: "agnes-3.0-flash",
            allowedModels: ["agnes-3.0-flash"],
            maxBodyBytes: 4_096,
            upstreamTimeoutSeconds: 5
        ))
        port = try Self.freePort()
        app = try await Self.startServer(port: port)
    }

    override func tearDown() async throws {
        if let app {
            try? await app.server.shutdown()
            try? await app.asyncShutdown()
        }
        app = nil
        upstream.stop()
        Self.configBox = nil
    }

    /// 「先占一个空闲端口再放开」。用 **POSIX** 而不是 NWListener：
    /// 在链接了 Vapor 的测试进程里，Network.framework 的 bind 会 EINVAL（主仓同款代码
    /// 在不链接 Vapor 的进程里正常）——探针试过 .any/指定端口/IPv4 全部 EINVAL，
    /// 而 POSIX bind 同一端口成功。Vapor 自己走 NIO 的 BSD socket，不受影响。
    private static func freePort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw XCTSkip("POSIX socket 不可用（环境问题）") }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bound = withUnsafePointer(to: &addr) { pointer in
            Darwin.bind(fd, pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 },
                        socklen_t(MemoryLayout<sockaddr_in>.size))
        }
        guard bound == 0 else { throw XCTSkip("POSIX bind 失败 errno=\(errno)（环境问题）") }
        var name = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &name) { pointer in
            getsockname(fd, pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 }, &length)
        }
        guard named == 0 else { throw XCTSkip("POSIX getsockname 失败（环境问题）") }
        let port = Int(name.sin_port.bigEndian)
        guard port > 0 else { throw XCTSkip("拿不到空闲端口（环境问题）") }
        return port
    }

    private static func startServer(port: Int) async throws -> Application {
        let app = try await Application.make(.testing)
        app.http.server.configuration.hostname = "127.0.0.1"
        app.http.server.configuration.port = port
        try RelayServe.configure(app, config: configBox!.value)
        try await app.server.start()
        return app
    }

    private func post(_ path: String, token: String? = "Bearer tok-test", body: Data) async throws -> (HTTPURLResponse, Data) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = "POST"
        if let token { request.setValue(token, forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        return (response as! HTTPURLResponse, data)
    }

    private func chatBody(model: String? = "auto", stream: Bool = false) -> Data {
        var object: [String: Any] = ["messages": [["role": "user", "content": "回复两个字：可用"]], "max_tokens": 16]
        if let model { object["model"] = model }
        if stream { object["stream"] = true }
        return try! JSONSerialization.data(withJSONObject: object)
    }

    func testHealthzNeedsNoToken() async throws {
        let (data, response) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/healthz")!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok")
    }

    func testWithoutTokenIsRejectedBeforeTouchingUpstream() async throws {
        let (response, _) = try await post("/v1/chat/completions", token: nil, body: chatBody())
        XCTAssertEqual(response.statusCode, 401)
        XCTAssertEqual(upstream.receivedRequests, 0, "鉴权失败绝不能打到上游")
    }

    func testForwardsToUpstreamWithUpstreamCredentialsAndRewrittenModel() async throws {
        upstream.respond(status: 200, body: #"{"choices":[{"message":{"content":"可用"}}]}"#)
        let (response, data) = try await post("/v1/chat/completions", body: chatBody(model: "auto"))
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("可用"), "上游的响应要原样透传")
        let request = try XCTUnwrap(upstream.lastRequest)
        XCTAssertTrue(request.path.hasSuffix("/chat/completions"), "实际路径：\(request.path)")
        XCTAssertEqual(request.authorization, "Bearer upstream-key", "上游收到的是**上游**密钥，转发令牌不出服务端")
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        XCTAssertEqual(object["model"] as? String, "agnes-3.0-flash", "auto 已被改写")
    }

    func testUpstreamErrorStatusPassesThroughVerbatim() async throws {
        upstream.respond(status: 429, body: #"{"error":{"message":"rate limited"}}"#)
        let (response, data) = try await post("/v1/chat/completions", body: chatBody(model: "agnes-3.0-flash"))
        XCTAssertEqual(response.statusCode, 429, "上游的限流要原样给客户端，转述反而失真")
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("rate limited"))
    }

    func testStreamingRejectedBeforeUpstream() async throws {
        let (response, _) = try await post("/v1/chat/completions", body: chatBody(stream: true))
        XCTAssertEqual(response.statusCode, 400)
        XCTAssertEqual(upstream.receivedRequests, 0)
    }

    func testOversizedBodyRejectedBeforeUpstream() async throws {
        let (response, _) = try await post("/v1/chat/completions", body: Data(repeating: 0x61, count: 5_000))
        XCTAssertEqual(response.statusCode, 413)
        XCTAssertEqual(upstream.receivedRequests, 0)
    }

    func testUnknownPathIs404() async throws {
        let (response, _) = try await post("/v1/models", body: chatBody())
        XCTAssertEqual(response.statusCode, 404)
        XCTAssertEqual(upstream.receivedRequests, 0)
    }
}

/// 桩上游：**纯 POSIX** 的最小 HTTP 服务（Network.framework 在链接 Vapor 的测试进程里
/// bind 会 EINVAL，见 freePort 的注释）。单线程 accept 循环、一请求一连接（Connection: close），
/// 只需要应付测试流量。
final class StubUpstream: @unchecked Sendable {
    struct Snapshot { let path: String; let authorization: String?; let body: Data }

    private let lock = NSLock()
    private var serverFD: Int32 = -1
    private var portStorage: Int = 0
    private var receivedRequestsStorage = 0
    private var lastStorage: Snapshot?
    private var respondStatusStorage = 200
    private var respondBodyStorage = Data()
    private var shouldStop = false

    var port: Int { lock.lock(); defer { lock.unlock() }; return portStorage }
    var receivedRequests: Int { lock.lock(); defer { lock.unlock() }; return receivedRequestsStorage }
    var lastRequest: Snapshot? { lock.lock(); defer { lock.unlock() }; return lastStorage }

    init() throws {
        serverFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard serverFD >= 0 else { throw NSError(domain: "stub-upstream", code: 1) }
        var reuse: Int32 = 1
        _ = setsockopt(serverFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bound = withUnsafePointer(to: &addr) { pointer in
            Darwin.bind(serverFD, pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 },
                        socklen_t(MemoryLayout<sockaddr_in>.size))
        }
        guard bound == 0 else { throw NSError(domain: "stub-upstream", code: 2) }
        guard Darwin.listen(serverFD, 8) == 0 else { throw NSError(domain: "stub-upstream", code: 3) }
        var name = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &name) { pointer in
            getsockname(serverFD, pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { $0 }, &length)
        }
        portStorage = Int(name.sin_port.bigEndian)
    }

    func start() {
        let fd = serverFD
        Thread.detachNewThread { [weak self] in
            while true {
                self?.lock.lock()
                let stop = self?.shouldStop ?? true
                self?.lock.unlock()
                if stop { close(fd); return }
                var clientAddr = sockaddr()
                var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
                let client = accept(fd, &clientAddr, &clientLen)
                guard client >= 0 else { continue }
                self?.handle(client: client)
            }
        }
    }

    func stop() {
        lock.lock(); shouldStop = true; lock.unlock()
        Darwin.shutdown(serverFD, SHUT_RDWR)
        close(serverFD)
    }

    func respond(status: Int, body: String) {
        lock.lock(); respondStatusStorage = status; respondBodyStorage = Data(body.utf8); lock.unlock()
    }

    /// 读完一个请求（头 + Content-Length 的体）、记账、应答、关连接。
    private func handle(client: Int32) {
        defer { close(client) }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        let headerEnd = Data("\r\n\r\n".utf8)
        var headerRange: Range<Data.Index>?
        while headerRange == nil {
            let read = read(client, &chunk, chunk.count)
            guard read > 0 else { return }
            buffer.append(contentsOf: chunk[0..<read])
            headerRange = buffer.range(of: headerEnd)
        }
        guard let headerEndRange = headerRange else { return }
        let headerText = String(decoding: buffer[..<headerEndRange.lowerBound], as: UTF8.self)
        let lines = headerText.split(separator: "\r\n").map(String.init)
        let path = lines.first.flatMap { $0.split(separator: " ").dropFirst(1).first.map(String.init) } ?? ""
        let authorization = lines.first { $0.lowercased().hasPrefix("authorization:") }
            .map { $0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces) }
        let declared = lines.first { $0.lowercased().hasPrefix("content-length:") }
            .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
        var bodyData = buffer[headerEndRange.upperBound...]
        while bodyData.count < declared {
            let got = read(client, &chunk, chunk.count)
            guard got > 0 else { break }
            buffer.append(contentsOf: chunk[0..<got])
            bodyData = buffer[headerEndRange.upperBound...]
        }

        lock.lock()
        receivedRequestsStorage += 1
        lastStorage = Snapshot(path: path, authorization: authorization, body: Data(buffer[headerEndRange.upperBound...]))
        let status = respondStatusStorage
        let payload = respondBodyStorage
        lock.unlock()

        let head = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(payload)
        out.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(client, raw.baseAddress! + sent, raw.count - sent)
                if n <= 0 { return }
                sent += n
            }
        }
    }
}