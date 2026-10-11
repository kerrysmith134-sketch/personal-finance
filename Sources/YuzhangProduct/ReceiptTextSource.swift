import Foundation
import ImageIO
import UniformTypeIdentifiers
import YuzhangShared

// 小票文字来源（可插拔）。
//
// 为什么要做成可插拔：本机 Apple Vision 免费、离线、**图片不出设备**，是默认；
// 但它的汉字形近误读（红烧黄鱼→红烧薄魚、芦笋→芦鲜）确实拖累菜名与部分标签。
// 百度 OCR 的高精度版实测明显更准（同一张照片：店名「芙蓉堂·中国菜」、日期 2026/5/14、
// 菜名全对，而 Vision 连店名那行都没读出来）。代价是**图片要上传到云端**——
// 与「数据只存本机」的默认承诺冲突，因此它是**用户显式开启**的可选项，默认关闭。
//
// 两类来源产出的都是同一结构（逐行文本 + 字高），因此下游抽取逻辑完全共用：
// 抽取层已按「标签与金额分作两行」「标签列与金额列整体错开一行」两种真实排版验证过。

/// 小票文字识别来源。
public protocol ReceiptTextRecognizing: Sendable {
    /// 展示给用户的名字（用于"这次是谁识别的"）。
    var sourceName: String { get }
    /// 是否会把图片发到设备外（界面必须如实告知）。
    var uploadsImage: Bool { get }
    func recognize(imageData: Data) async throws -> ReceiptOCR.Result
}

/// 本机识别（Apple Vision）：默认来源，图片不上传。
public struct OnDeviceReceiptText: ReceiptTextRecognizing {
    public init() {}
    public var sourceName: String { "本机识别" }
    public var uploadsImage: Bool { false }
    public func recognize(imageData: Data) async throws -> ReceiptOCR.Result {
        try await ReceiptOCR.recognize(imageData: imageData)
    }
}

/// 云端识别：百度 OCR 高精度版（accurate_basic）。
public struct BaiduOCRText: ReceiptTextRecognizing {
    /// 百度控制台的两个密钥（AppID 不参与调用，故不需要）。
    public struct Credentials: Sendable, Equatable {
        public var apiKey: String
        public var secretKey: String
        public init(apiKey: String, secretKey: String) {
            self.apiKey = apiKey
            self.secretKey = secretKey
        }
        public var isComplete: Bool {
            !apiKey.trimmingCharacters(in: .whitespaces).isEmpty
                && !secretKey.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    public enum BaiduError: Error, Equatable, LocalizedError {
        case missingCredentials
        case tokenRejected(String)
        case service(code: Int, message: String)
        case undecodableImage
        case emptyResult

        public var errorDescription: String? {
            switch self {
            case .missingCredentials:
                return "还没填百度 OCR 的 API Key / Secret Key"
            case .tokenRejected(let message):
                return "百度拒绝了密钥：\(message)"
            case .service(let code, let message):
                switch code {
                case 17: return "百度 OCR 今日额度已用完"
                case 18: return "百度 OCR 请求太频繁，稍后再试"
                case 4, 216101: return "百度没收到图片，请重试"
                default: return "百度 OCR 报错（\(code)）：\(message)"
                }
            case .undecodableImage:
                return "这张图片读不出来，换一张试试"
            case .emptyResult:
                return "百度没识别出任何文字，换一张更清晰的照片"
            }
        }
    }

    /// 端点可注入：让整条 wire 流程（换 token → 传图 → 解行）能在测试进程内
    /// 用最小 HTTP 服务跑通，而不必真的打百度（也不必让测试依赖网络）。
    public struct Endpoints: Sendable {
        public var tokenBase: URL
        public var ocrBase: URL
        public init(tokenBase: URL, ocrBase: URL) {
            self.tokenBase = tokenBase
            self.ocrBase = ocrBase
        }
        public static let production = Endpoints(
            tokenBase: URL(string: "https://aip.baidubce.com")!,
            ocrBase: URL(string: "https://aip.baidubce.com")!
        )
        static let tokenPath = "/oauth/2.0/token"
        static let ocrPath = "/rest/2.0/ocr/v1/accurate_basic"
    }

    private let credentials: Credentials
    private let endpoints: Endpoints
    private let session: URLSession
    private let tokenStore: BaiduAccessTokenStore

    public init(credentials: Credentials, endpoints: Endpoints = .production, session: URLSession? = nil) {
        self.credentials = credentials
        self.endpoints = endpoints
        self.tokenStore = BaiduAccessTokenStore()
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            self.session = URLSession(configuration: configuration)
        }
    }

    public var sourceName: String { "百度 OCR" }
    public var uploadsImage: Bool { true }

    public func recognize(imageData: Data) async throws -> ReceiptOCR.Result {
        guard credentials.isComplete else { throw BaiduError.missingCredentials }
        // 百度要求 base64 后不超过 4MB；手机原图动辄 3–8MB，必须先压。
        // 也顺带把最长边压到 2048——实测高精度版在这个尺寸上仍然把菜名读全。
        guard let jpeg = Self.compressedJPEG(from: imageData, maxPixel: 2_048, quality: 0.9) else {
            throw BaiduError.undecodableImage
        }
        let token = try await tokenStore.token(
            for: credentials, endpoints: endpoints, session: session
        )
        let data = try await callAccurateBasic(jpeg: jpeg, token: token)
        let lines = try Self.lines(from: data)
        guard !lines.isEmpty else { throw BaiduError.emptyResult }
        return ReceiptOCR.Result(text: lines.joined(separator: "\n"), lines: lines)
    }

    private func callAccurateBasic(jpeg: Data, token: String) async throws -> Data {
        var components = URLComponents(
            url: endpoints.ocrBase.appending(path: Endpoints.ocrPath),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [URLQueryItem(name: "access_token", value: token)]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        // 用表单编码（而非 multipart）：百度这个接口只认 application/x-www-form-urlencoded。
        // base64 里的 + / = 必须转义，否则服务端收到的是被破坏的图片。
        var body = "image=" + Self.formEncode(jpeg.base64EncodedString())
        body += "&detect_direction=true&paragraph=false&probability=false"
        request.httpBody = Data(body.utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BaiduError.service(code: -1, message: "无 HTTP 响应") }
        // 百度的业务错误也是 200，靠 error_code 判断；非 200 只可能是网关层问题
        guard (200..<300).contains(http.statusCode) else {
            throw BaiduError.service(code: http.statusCode, message: "HTTP \(http.statusCode)")
        }
        return data
    }

    // MARK: - 可测的纯函数部分

    /// 表单值转义。**不要用 `addingPercentEncoding(.urlQueryAllowed)`**：它保留了 `+`，
    /// 而 `+` 在表单里表示空格——base64 里的 `+` 会被服务端解成空格，图片随之损坏。
    static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// 解码百度返回：`words_result[].words` 逐行文本。
    /// 百度把标签与金额按各自的列分别输出（同一行可能被拆成两条），
    /// 这里**保持它给的顺序、不做任何几何合并**——实测合并反而更糟：
    /// 这张票的金额列在纸上比标签列高一整行，一旦按坐标并成「应收： 88.00」，
    /// 关键词层就会直接采信行内的 88，而"按列配对 + 算术自洽"才是对的。
    static func lines(from data: Data) throws -> [String] {
        struct Response: Decodable {
            struct Word: Decodable { let words: String }
            let words_result: [Word]?
            let error_code: Int?
            let error_msg: String?
        }
        let decoded: Response
        do {
            decoded = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw BaiduError.service(code: -1, message: "返回不是合法 JSON")
        }
        if let code = decoded.error_code, code != 0 {
            throw BaiduError.service(code: code, message: decoded.error_msg ?? "")
        }
        let lines = (decoded.words_result ?? [])
            .map { $0.words.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return lines
    }

    /// 解码并压到 JPEG（ImageIO，跨平台）。返回 nil 表示图片解不开。
    static func compressedJPEG(from imageData: Data, maxPixel: Int, quality: Double) -> Data? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

/// 百度 access_token 缓存。
///
/// 百度默认有效期 30 天，且有**每日换取次数上限**；每张小票都去换一次 token
/// 会在轻度使用下就把额度耗光（真实踩坑警告：换 token 的失败会表现成"OCR 不可用"）。
/// 这里按 apiKey 缓存，到期前 5 分钟提前失效。
actor BaiduAccessTokenStore {
    private var cache: [String: (token: String, expiresAt: Date)] = [:]
    private static let refreshMargin: TimeInterval = 300

    func token(
        for credentials: BaiduOCRText.Credentials,
        endpoints: BaiduOCRText.Endpoints,
        session: URLSession,
        now: Date = Date()
    ) async throws -> String {
        if let cached = cache[credentials.apiKey], cached.expiresAt > now {
            return cached.token
        }
        var components = URLComponents(
            url: endpoints.tokenBase.appending(path: BaiduOCRText.Endpoints.tokenPath),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "grant_type", value: "client_credentials"),
            URLQueryItem(name: "client_id", value: credentials.apiKey),
            URLQueryItem(name: "client_secret", value: credentials.secretKey),
        ]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw BaiduOCRText.BaiduError.tokenRejected("网络请求失败")
        }
        struct TokenResponse: Decodable {
            let access_token: String?
            let expires_in: Double?
            let error: String?
            let error_description: String?
        }
        guard let decoded = try? JSONDecoder().decode(TokenResponse.self, from: data),
              let token = decoded.access_token, !token.isEmpty else {
            let message = (try? JSONDecoder().decode(TokenResponse.self, from: data))?.error_description
                ?? "密钥无效或已停用"
            throw BaiduOCRText.BaiduError.tokenRejected(message)
        }
        let lifetime = (decoded.expires_in ?? 2_592_000) - Self.refreshMargin
        cache[credentials.apiKey] = (token, now.addingTimeInterval(max(60, lifetime)))
        YuzhangLog.info("百度 OCR token 已刷新")
        return token
    }

    /// 测试用：清空缓存，模拟 token 过期。
    func reset() { cache.removeAll() }
}
