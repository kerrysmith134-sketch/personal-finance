import Vapor
import AsyncHTTPClient
import Foundation

// 服务入口。**隐私不变量（不落库）在这里落地为三件具体的事**：
//   1. 日志级别压到 warning，且从不打印请求/响应体（内容只在 rewrite 里短暂经过内存）；
//   2. 整个服务没有任何持久化依赖：无数据库、无文件写入——Tests 里有源码检查盯着
//      （NoPersistenceTests：出现 FileManager/Data.write/SQLite 即红）；
//   3. 计数器只是两个进程内整数（请求数/拒绝数），重启归零，不含内容。

/// 上游 HTTP 客户端（进程级单例；AsyncHTTPClient 自己管连接池）。
enum Upstream {
    static let client = HTTPClient(eventLoopGroupProvider: .singleton)

    /// 发往上游。返回 (状态码, Content-Type, 响应体)。错误由调用方包装成 502/504。
    static func post(url: URL, body: Data, config: RelayConfig) async throws -> (UInt, String, Data) {
        var request = HTTPClientRequest(url: url.absoluteString)
        request.method = .POST
        request.headers.add(name: "Authorization", value: "Bearer \(config.upstreamAPIKey)")
        request.headers.add(name: "Content-Type", value: "application/json")
        request.body = .bytes(ByteBuffer(bytes: body))
        let response = try await client.execute(request, timeout: .seconds(config.upstreamTimeoutSeconds))
        let buffer = try await response.body.collect(upTo: 4 * 1024 * 1024)
        let contentType = response.headers.first(name: "content-type") ?? "application/json"
        return (UInt(response.status.code), contentType, Data(buffer: buffer))
    }
}

@main
struct RelayServe {
    static func main() async throws {
        let env = Environment(name: "relay", arguments: ["vapor"])
        let app = try await Application.make(env)
        defer { Task { try? await app.asyncShutdown() } }

        switch RelayConfig.fromEnvironment(ProcessInfo.processInfo.environment) {
        case .failure(let missing):
            app.logger.error("缺少环境变量：\(missing.missing.joined(separator: ", "))")
            print("relay 配置不完整，缺少：\(missing.missing.joined(separator: ", "))")
            exit(1)   // 配置错误必须在启动时炸出来，而不是带着半套配置上线
        case .success(let config):
            try configure(app, config: config)
            app.logger.info("relay 启动：令牌 \(config.relayTokens.count) 枚，模型白名单 \(config.allowedModels.isEmpty ? "不限" : "\(config.allowedModels.count) 个")")
            try await app.execute()
        }
    }

    static func configure(_ app: Application, config: RelayConfig) throws {
        app.logger.logLevel = .warning
        app.http.server.configuration.serverName = "yuzhang-relay"

        app.get("healthz") { _ async -> String in "ok" }

        app.post("v1", "chat", "completions") { req async throws -> Response in
            guard RelayCore.authorize(token: req.headers[.authorization].first, config: config) else {
                return Self.respond(.unauthorized)
            }
            let body = req.body.data.map { Data(buffer: $0) } ?? Data()
            let rewritten: Data
            switch RelayCore.rewrite(body: body, config: config) {
            case .failure(let rejection): return Self.respond(rejection)
            case .success(let data): rewritten = data
            }
            guard let upstreamURL = RelayCore.upstreamURL(path: req.url.path, config: config) else {
                return Self.respond(.pathNotFound)
            }
            do {
                let (status, contentType, data) = try await Upstream.post(
                    url: upstreamURL, body: rewritten, config: config
                )
                let response = Response(status: HTTPResponseStatus(statusCode: Int(status)),
                                        headers: HTTPHeaders([("Content-Type", contentType)]))
                response.body = .init(data: data)
                return response
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let description = String(describing: error)
                if description.contains("timeout") {
                    // AsyncHTTPClient 没有便捷的 isTimeout 判定；按描述匹配（全服务仅此一处）。
                    req.logger.warning("relay→上游超时（\(config.upstreamTimeoutSeconds)s）")
                    return Self.plainError(status: 504, message: "上游超时，稍后再试")
                }
                req.logger.warning("relay→上游失败：\(description)")
                return Self.plainError(status: 502, message: "转发服务连不上上游（不是你的问题，稍后再试）")
            }
        }

        // 其它路径一律 404：转发器的 Surface 只有一条业务路径 + healthz。
        // （Vapor 没有 fallback 路由；用通配参数兜底。）
        app.on(.POST, "**") { _ async -> Response in Self.respond(.pathNotFound) }
        app.on(.GET, "**") { _ async -> Response in Self.respond(.pathNotFound) }
    }

    static func respond(_ rejection: RelayRejection) -> Response {
        plainError(status: rejection.status, rawBody: rejection.body)
    }

    static func plainError(status: UInt, message: String? = nil, rawBody: String? = nil) -> Response {
        let payload = rawBody ?? #"{"error":{"message":"# + "\"" + (message ?? "") + "\"}}"
        let response = Response(status: HTTPResponseStatus(statusCode: Int(status)),
                                headers: HTTPHeaders([("Content-Type", "application/json; charset=utf-8")]))
        response.body = .init(string: payload)
        return response
    }
}
