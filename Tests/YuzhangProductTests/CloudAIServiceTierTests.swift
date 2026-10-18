import XCTest
import Foundation
import YuzhangAI
@testable import YuzhangProduct

/// 路线 A 的三层选择与**同意门**。
/// 核心性质：没点名征得同意（或文案版本过期）时，relay 层在**网关这一层**就连不出去——
/// 这不是 UI 禁用状态，而是可以被测试证明的"不可能"。
final class CloudAIServiceTierTests: XCTestCase {
    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = []
        return URLSession(configuration: configuration)
    }

    func testConsentGateClosesTheRelayPath() {
        XCTAssertFalse(CloudAIService.canUseRelay(nil), "从没同意过 → 不通")
        XCTAssertFalse(CloudAIService.canUseRelay(RelayConsent(granted: false, consentVersion: CloudAIService.relayConsentVersion)),
                       "拒绝了 → 不通")
        XCTAssertFalse(CloudAIService.canUseRelay(RelayConsent(granted: true, consentVersion: "2020-old")),
                       "旧版本的同意不算数（供应商/文案变了必须重新征得）")
        XCTAssertTrue(CloudAIService.canUseRelay(RelayConsent(granted: true, consentVersion: CloudAIService.relayConsentVersion, date: Date())))
    }

    func testRelayGatewayRequiresConsentNotJustAToken() {
        let gatewayWithoutConsent = CloudAIService.cloudGateway(
            tier: .relay, consent: nil, ownKey: nil, relayToken: "tok", session: makeSession()
        )
        XCTAssertNil(gatewayWithoutConsent, "有 token 也不行——同意是独立的前置条件")

        let gatewayWithConsent = CloudAIService.cloudGateway(
            tier: .relay,
            consent: RelayConsent(granted: true, consentVersion: CloudAIService.relayConsentVersion),
            ownKey: nil, relayToken: "tok", session: makeSession()
        )
        XCTAssertNotNil(gatewayWithConsent)
    }

    func testOwnKeyTierNeedsBothURLAndKey() {
        XCTAssertNil(CloudAIService.cloudGateway(tier: .ownKey, consent: nil, ownKey: nil,
                                                 relayToken: "", session: makeSession()))
        XCTAssertNil(CloudAIService.cloudGateway(
            tier: .ownKey, consent: nil,
            ownKey: .init(baseURL: "https://api.example.com/v1", apiKey: "  ", model: "m"),
            relayToken: "", session: makeSession()
        ), "空白 Key 不算配好")
        XCTAssertNotNil(CloudAIService.cloudGateway(
            tier: .ownKey, consent: nil,
            ownKey: .init(baseURL: "https://api.example.com/v1", apiKey: "k", model: "m"),
            relayToken: "", session: makeSession()
        ))
    }

    func testOnDeviceTierNeverBuildsACloudGateway() {
        XCTAssertNil(CloudAIService.cloudGateway(tier: .onDevice, consent: nil, ownKey: nil,
                                                 relayToken: "", session: makeSession()))
    }

    /// 同意文案里必须点名接收方（转发服务 + 上游模型商），这是 5.1.2(i) 的硬要求。
    func testDisclosureNamesTheRecipient() {
        XCTAssertTrue(CloudAIService.relayDisclosure.contains("relay.yuzhang.app"),
                      "要点名转发服务")
        XCTAssertTrue(CloudAIService.relayDisclosure.contains("上游模型服务商"), "要点名上游模型商")
        XCTAssertTrue(CloudAIService.relayDisclosure.contains("不落库"), "要说明不存储的承诺")
        XCTAssertTrue(CloudAIService.relayDisclosure.contains("擦除"), "要说明已做的脱敏")
    }
}
