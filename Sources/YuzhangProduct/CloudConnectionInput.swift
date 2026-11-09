import Foundation
import YuzhangAI

// 云连接测试的**输入校验**（AppModel 拆分第五批）。
//
// 为什么下沉：`testCloudConnection` 此前在 App 层用 `URL(string:)` 直接判合法，
// 而它对相对串（"abc"、"/v1"）也返回非 nil——用户拿着坏地址点「测试连接」，
// 拿到的是看不懂的网络错误，而不是"地址格式不对"。
// 现在把"什么算可测的输入"变成一个可测的纯函数：缺失项要**点名**，
// 结构性错误要给出改成什么样的示例。

public enum CloudConnectionInput {
    /// 校验失败：`field` 是缺哪一项（"地址"/"Key"/"模型名"），`message` 是给用户的整句。
    public struct ValidationFailure: Error, Equatable, Sendable {
        public let field: String
        public let message: String
        public init(field: String, message: String) {
            self.field = field
            self.message = message
        }
    }

    /// 校验并产出可直接使用的配置（全部字段已 trim）。
    ///
    /// 判定口径：
    /// 1. 三项 trim 后都非空（缺哪项点名哪项）；
    /// 2. 地址必须是**绝对 http(s) URL**且带域名——`URL(string:)` 不够严，
    ///    相对串/`ftp:`/`javascript:` 它都接受，而那些拿去测只会得到误导性的网络错误。
    public static func validate(
        baseURLText: String, apiKeyText: String, modelText: String
    ) -> Result<OpenAICompatibleConfig, ValidationFailure> {
        let trimmedURL = baseURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = modelText.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedURL.isEmpty else {
            return .failure(ValidationFailure(
                field: "地址",
                message: "先把「地址」填上再测（例如 https://api.deepseek.com/v1）。"
            ))
        }
        guard !trimmedKey.isEmpty else {
            return .failure(ValidationFailure(field: "Key", message: "先把「Key」填上再测。"))
        }
        guard !trimmedModel.isEmpty else {
            return .failure(ValidationFailure(field: "模型名", message: "先把「模型名」填上再测。"))
        }
        guard let url = URL(string: trimmedURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return .failure(ValidationFailure(
                field: "地址",
                message: "「地址」格式不对：要以 http:// 或 https:// 开头，并包含域名"
                    + "（例如 https://api.deepseek.com/v1）。"
            ))
        }
        return .success(OpenAICompatibleConfig(
            baseURL: url, apiKey: trimmedKey, model: trimmedModel
        ))
    }
}
