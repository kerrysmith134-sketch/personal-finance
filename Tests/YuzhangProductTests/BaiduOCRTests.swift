import XCTest
import Foundation
import ImageIO
import YuzhangShared
@testable import YuzhangProduct

// MARK: 百度 OCR provider 的 wire 与解析

/// URLProtocol 打桩：不去真打百度，也不依赖网络。
/// 关心的是**发出去的请求长什么样**（token 走 query、图片走表单、base64 转义）与
/// **回来的东西怎么解**——这两件事决定了接入是否真的能通。
private final class StubProtocol: URLProtocol {
    struct Stub: Sendable {
        var statusCode: Int = 200
        var body: Data = Data()
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [String: Stub] = [:]
    nonisolated(unsafe) private static var requests: [URLRequest] = []
    nonisolated(unsafe) private static var bodies: [Data] = []

    static func stub(pathContaining fragment: String, _ stub: Stub) {
        lock.lock(); defer { lock.unlock() }
        responses[fragment] = stub
    }
    static func reset() {
        lock.lock(); defer { lock.unlock() }
        responses = [:]; requests = []; bodies = []
    }
    static var capturedRequests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return requests
    }
    /// 请求体。**必须从 httpBodyStream 取**：URLSession 发出 POST 时把 body 放流里，
    /// `request.httpBody` 在 URLProtocol 里是 nil（实测踩到，断言因此假失败）。
    static var capturedBodies: [Data] {
        lock.lock(); defer { lock.unlock() }
        return bodies
    }
    private static func drain(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let body = Self.drain(request)
        Self.lock.lock()
        Self.requests.append(request)
        Self.bodies.append(body)
        let stub = Self.responses.first { request.url?.path.contains($0.key) == true }?.value
        Self.lock.unlock()
        guard let stub else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: stub.statusCode,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class BaiduOCRTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        StubProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        session = URLSession(configuration: configuration)
    }

    private var fixtureURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/yz_receipt_furongtang.png")
    }

    private var credentials: BaiduOCRText.Credentials {
        BaiduOCRText.Credentials(apiKey: "test-ak", secretKey: "test-sk")
    }

    // MARK: 纯函数

    /// 表单转义必须把 base64 的 + / = 都换掉。
    /// 用 `.urlQueryAllowed` 会保留 `+`，而 `+` 在表单里等于空格——上传的图片会坏掉，
    /// 表现为"百度说图片格式不对"，很难查。
    func testFormEncodingEscapesBase64Characters() {
        XCTAssertEqual(BaiduOCRText.formEncode("a+b/c="), "a%2Bb%2Fc%3D")
        XCTAssertEqual(BaiduOCRText.formEncode("AZaz09-._~"), "AZaz09-._~")
        XCTAssertFalse(BaiduOCRText.formEncode("+/=").contains("+"))
    }

    func testParsesWordsResultInOrder() throws {
        let json = """
        {"words_result":[{"words":"芙蓉堂·中国菜"},{"words":"  "},{"words":"应收："},{"words":"609.00"}],
         "words_result_num":4}
        """
        let lines = try BaiduOCRText.lines(from: Data(json.utf8))
        XCTAssertEqual(lines, ["芙蓉堂·中国菜", "应收：", "609.00"], "空白行要丢掉，顺序要原样保留")
    }

    /// 百度的业务错误也是 HTTP 200，必须按 error_code 判失败，并给出能行动的文案。
    func testSurfacesBaiduBusinessError() {
        let json = #"{"error_code":17,"error_msg":"Open api daily request limit reached"}"#
        XCTAssertThrowsError(try BaiduOCRText.lines(from: Data(json.utf8))) { error in
            guard let baidu = error as? BaiduOCRText.BaiduError else { return XCTFail("错误类型不对：\(error)") }
            XCTAssertEqual(baidu, .service(code: 17, message: "Open api daily request limit reached"))
            XCTAssertTrue(baidu.errorDescription?.contains("额度") == true,
                          "要给用户能行动的文案：\(baidu.errorDescription ?? "nil")")
        }
    }

    func testEmptyResultYieldsNoLines() throws {
        XCTAssertEqual(try BaiduOCRText.lines(from: Data(#"{"words_result":[]}"#.utf8)), [])
    }

    // MARK: 端到端（打桩）

    func testTokenThenOCRRoundTrip() async throws {
        StubProtocol.stub(pathContaining: "oauth/2.0/token", .init(body: Data(
            #"{"access_token":"tok-123","expires_in":2592000}"#.utf8)))
        let ocrBody = #"{"words_result":[{"words":"应收： 697.00"},{"words":"实收： 609.00"}]}"#
        StubProtocol.stub(pathContaining: "accurate_basic", .init(body: Data(ocrBody.utf8)))

        let provider = BaiduOCRText(credentials: credentials, endpoints: .production, session: session)
        let result = try await provider.recognize(imageData: try Data(contentsOf: fixtureURL))

        XCTAssertEqual(result.lines, ["应收： 697.00", "实收： 609.00"])
        XCTAssertEqual(result.text, "应收： 697.00\n实收： 609.00")
        XCTAssertTrue(provider.uploadsImage, "云端来源必须如实标注会上传图片")
        XCTAssertEqual(provider.sourceName, "百度 OCR")

        let requests = StubProtocol.capturedRequests
        XCTAssertEqual(requests.count, 2, "一次识别 = 换 token + 一次 OCR")
        guard requests.count >= 2 else { return }
        XCTAssertTrue(requests[0].url?.path.contains("oauth/2.0/token") == true)
        XCTAssertTrue(requests[0].url?.query?.contains("client_id=test-ak") == true, "AK 走 query")
        XCTAssertTrue(requests[1].url?.path.contains("accurate_basic") == true)
        XCTAssertTrue(requests[1].url?.query?.contains("access_token=tok-123") == true, "token 走 query")
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Content-Type"),
                       "application/x-www-form-urlencoded", "百度这个接口只认表单编码")

        // 上传的图片：表单体 + 转义后的 base64，且必须是压过的小图
        let body = String(decoding: StubProtocol.capturedBodies.dropFirst().first ?? Data(), as: UTF8.self)
        XCTAssertTrue(body.hasPrefix("image="), "图片必须以 image= 开头")
        XCTAssertTrue(body.contains("detect_direction=true"))
        XCTAssertFalse(body.contains("+"), "base64 里的 + 必须转义，否则服务端解成空格")
        let firstField = body.split(separator: "&").first.map(String.init) ?? ""
        let base64 = String(firstField.dropFirst("image=".count))
        let uploaded = try XCTUnwrap(
            Data(base64Encoded: base64.removingPercentEncoding ?? ""),
            "上传的必须是合法 base64"
        )
        XCTAssertLessThan(uploaded.count, 4 * 1024 * 1024, "百度要求 base64 后 ≤4MB")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(uploaded as CFData, nil), "上传的必须是可解码图片")
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        XCTAssertLessThanOrEqual(max(width, height), 2_048, "最长边要压到 2048 以内（实测这个尺寸识别仍准）")
    }

    /// token 缓存：百度换 token 有**每日次数上限**，每张小票换一次会很快耗光额度。
    func testTokenIsCachedAcrossRecognitions() async throws {
        StubProtocol.stub(pathContaining: "oauth/2.0/token", .init(body: Data(
            #"{"access_token":"tok-cache","expires_in":2592000}"#.utf8)))
        StubProtocol.stub(pathContaining: "accurate_basic", .init(body: Data(
            #"{"words_result":[{"words":"合计 12.00"}]}"#.utf8)))

        let provider = BaiduOCRText(credentials: credentials, endpoints: .production, session: session)
        let image = try Data(contentsOf: fixtureURL)
        _ = try await provider.recognize(imageData: image)
        _ = try await provider.recognize(imageData: image)

        let tokenRequests = StubProtocol.capturedRequests.filter { $0.url?.path.contains("oauth") == true }
        XCTAssertEqual(tokenRequests.count, 1, "第二次识别要复用缓存 token")
    }

    /// 密钥没填全时不该发请求，直接给出可行动的提示。
    func testMissingCredentialsFailsFast() async throws {
        let provider = BaiduOCRText(
            credentials: .init(apiKey: " ", secretKey: ""),
            endpoints: .production, session: session
        )
        do {
            _ = try await provider.recognize(imageData: try Data(contentsOf: fixtureURL))
            XCTFail("应该抛错")
        } catch let error as BaiduOCRText.BaiduError {
            XCTAssertEqual(error, .missingCredentials)
            XCTAssertTrue(error.errorDescription?.contains("API Key") == true)
        }
        XCTAssertTrue(StubProtocol.capturedRequests.isEmpty, "缺密钥时不该发起网络请求")
    }

    /// 密钥被拒（百度把错误放在 token 响应体里，HTTP 仍是 200）。
    func testRejectedTokenIsReported() async throws {
        StubProtocol.stub(pathContaining: "oauth/2.0/token", .init(body: Data(
            #"{"error":"invalid_client","error_description":"unknown client id"}"#.utf8)))
        let provider = BaiduOCRText(credentials: credentials, endpoints: .production, session: session)
        do {
            _ = try await provider.recognize(imageData: try Data(contentsOf: fixtureURL))
            XCTFail("应该抛错")
        } catch let error as BaiduOCRText.BaiduError {
            XCTAssertEqual(error, .tokenRejected("unknown client id"))
        }
    }

    /// 图片解不开时要说"读不出来"，而不是把空图发给百度。
    func testUndecodableImageFailsBeforeUpload() async throws {
        let provider = BaiduOCRText(credentials: credentials, endpoints: .production, session: session)
        do {
            _ = try await provider.recognize(imageData: Data("not an image".utf8))
            XCTFail("应该抛错")
        } catch let error as BaiduOCRText.BaiduError {
            XCTAssertEqual(error, .undecodableImage)
        }
        XCTAssertTrue(StubProtocol.capturedRequests.isEmpty, "解不开的图不该上传")
    }
}

// MARK: 「菜名一行、单价一行」的排版（百度对这张票就是这样）

extension BaiduOCRTests {
    /// 真实百度输出：每道菜的名字与单价**分作两行**（23 行）。
    /// 单看每一行都数不出商品，旧实现于是退化取"票面最大单项"= ¥68（最大那道菜）。
    static let baiduNoTotalLines: [String] = [
            "川味小馆（建国路店）",
            "宫保鸡丁",
            "38.00",
            "水煮牛肉",
            "68.00",
            "干煸四季豆",
            "26.00",
            "麻婆豆腐",
            "22.00",
            "酸辣汤",
            "18.00",
            "蒜泥白肉",
            "42.00",
            "番茄炒蛋",
            "16.00",
            "清炒时蔬",
            "14.00",
            "米饭",
            "4.00",
            "酸梅汤",
            "12.00",
            "2026-10-1019:32",
            "感谢光临",
    ]

    /// 十道菜的票没有合计行时，必须求和得到 260.00，而不是取最大那道菜 68.00。
    func testSplitNameAndPriceLinesStillSum() {
        let total = ReceiptOCR.extractTotal(in: Self.baiduNoTotalLines)
        XCTAssertEqual(total?.amountMinor, 26_000, "10 道菜之和 260.00；实际：\(String(describing: total))")
        XCTAssertNotEqual(total?.amountMinor, 6_800, "¥68 是最大那道菜，不是总额")
        let itemized = ReceiptOCR.itemizedSum(in: Self.baiduNoTotalLines)
        XCTAssertEqual(itemized.lineCount, 10, "十道菜都要数到：\(itemized.lineCount)")
    }

    /// 拆行排版**不能**把汇总区算进明细：汇总行本身带汇总字样，必须排除。
    func testSplitLinesDoNotLeakSummaryRowsIntoItems() {
        let lines = ["小馆", "应收：", "697.00", "优惠：", "88.00", "实收：", "609.00", "拿铁", "32.00"]
        let itemized = ReceiptOCR.itemizedSum(in: lines)
        XCTAssertEqual(itemized.sumMinor, 3_200, "只有「拿铁 32.00」是商品：\(itemized)")
        XCTAssertEqual(itemized.lineCount, 1)
    }
}
