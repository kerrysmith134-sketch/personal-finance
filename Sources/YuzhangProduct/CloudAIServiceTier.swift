import Foundation
import YuzhangAI

// 云端 AI 的**三层服务**（路线 A，2026-10 拍板）：
//   .onDevice —— 端侧模型（Foundation Models）。默认，数据不出设备；
//   .relay    —— 语账转发：自建无状态中转（不落库、只发脱敏后的内容），零配置可用；
//   .ownKey   —— 自带 Key。高级用户，发送范围以隐私说明 §三 为准。
//
// 为什么要把"选层"放进可测的包里而不是 AppModel：**同意门是合规要求**（App Store 5.1.2(i)：
// 数据发给第三方 AI 前要点名供应商、说明用途、并在首次传输前拿到明确同意）。
// "没同意就一定连不出去"必须是能被测试证明的性质，而不是 UI 上的一道禁用状态。

public enum CloudAIServiceTier: String, Sendable, CaseIterable, Codable {
    case onDevice
    case relay
    case ownKey

    public var displayName: String {
        switch self {
        case .onDevice: return "端侧（默认）"
        case .relay: return "语账转发"
        case .ownKey: return "自带 Key"
        }
    }
}

/// 用户对「语账转发」的一次同意。**点名供应商 + 文案版本**：
/// 转发链路或文案大改时升版本号，旧同意自动作废、必须重新征得。
public struct RelayConsent: Sendable, Equatable, Codable {
    public var granted: Bool
    public var consentVersion: String
    public var date: Date?

    public init(granted: Bool, consentVersion: String, date: Date? = nil) {
        self.granted = granted
        self.consentVersion = consentVersion
        self.date = date
    }
}

public enum CloudAIService {
    /// 同意文案版本。改动发送范围/供应商名单时必须升版本（旧同意即失效）。
    public static let relayConsentVersion = "2026-10-a"

    /// 转发服务端点（无状态中转）。
    /// 如实说明：**转发服务端尚未部署**（需要服务器与备案评估，是独立的工作项）。
    /// 在它上线前，选这一层只会得到"云端不可用"的如实提示，不会有数据发去任何地方。
    public static let relayBaseURL = URL(string: "https://relay.yuzhang.app/v1")!
    public static let relayModel = "auto"

    /// 首次传输前的同意门：granted 且**文案版本一致**才算数。
    public static func canUseRelay(_ consent: RelayConsent?) -> Bool {
        guard let consent else { return false }
        return consent.granted && consent.consentVersion == relayConsentVersion
    }

    /// 同意页要点名的内容（界面直接展示；改这里 = 升 consentVersion）。
    public static let relayDisclosure =
        "开启「语账转发」后，你提问涉及的口径摘要、或小票识别出的文本（已经本机擦除手机号/卡号/证件号），"
        + "会经语账的转发服务（relay.yuzhang.app）发给上游模型服务商用于生成回答。"
        + "转发服务不落库、不存储你的内容，也不含你的账目数据库、账户名或任何身份信息。"

    public struct OwnKeyConfig: Sendable {
        public var baseURL: String
        public var apiKey: String
        public var model: String
        public init(baseURL: String, apiKey: String, model: String) {
            self.baseURL = baseURL
            self.apiKey = apiKey
            self.model = model
        }
    }

    /// 按层选云端网关。返回 nil = 这一层当前不可用（端侧层本来就不在这里出网）。
    /// `session` 可注入以便测试。
    public static func cloudGateway(
        tier: CloudAIServiceTier,
        consent: RelayConsent?,
        ownKey: OwnKeyConfig?,
        relayToken: String,
        session: URLSession? = nil
    ) -> (any LLMGateway)? {
        switch tier {
        case .onDevice:
            return nil
        case .ownKey:
            guard let ownKey, let url = URL(string: ownKey.baseURL),
                  !ownKey.apiKey.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return OpenAICompatibleProvider(
                config: OpenAICompatibleConfig(baseURL: url, apiKey: ownKey.apiKey, model: ownKey.model),
                session: session
            )
        case .relay:
            // 同意门：没点名征得同意（或文案版本已旧）→ 一律连不出去
            guard canUseRelay(consent) else { return nil }
            return OpenAICompatibleProvider(
                config: OpenAICompatibleConfig(baseURL: relayBaseURL, apiKey: relayToken, model: relayModel),
                session: session
            )
        }
    }
}
