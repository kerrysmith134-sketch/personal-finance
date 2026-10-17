import XCTest
import YuzhangDomain
@testable import YuzhangAI

/// PCC（Apple 免费云端模型）这一层的**可测部分**：
/// 可用性判定、额度用尽、不可用时的降级、以及给用户的说明是否诚实。
///
/// 为什么只测这些：真正调用 PCC 需要 **iOS 27 设备 + Apple 智能可用地区 + PCC entitlement**，
/// 本机环境测不到。所以这里测的是"**决定要不要走 PCC**"以及"走不了的时候说什么"——
/// 那恰恰是出错时用户唯一能看到的东西（含糊成"AI 没回答"就是这里没写好）。
final class PCCModelsProviderTests: XCTestCase {
    private struct Payload: Codable, Sendable, Equatable { let headline: String }

    private func request() -> StructuredLLMRequest<Payload> {
        StructuredLLMRequest(
            promptVersion: "test", schemaVersion: "test",
            systemPrompt: "输出 JSON", userContent: "问题",
            model: ModelDescriptor(provider: "pcc", model: "afm-cloud", version: nil)
        )
    }

    // MARK: 可用性判定

    func testUnavailableProviderRefusesWithoutCallingTheModel() async {
        let provider = PCCModelsProvider(availabilityProbe: { .unavailable(.systemTooOld) })
        XCTAssertFalse(provider.availability.isAvailable)
        do {
            _ = try await provider.generate(request: request())
            XCTFail("不可用时不该成功")
        } catch let error as LLMGatewayError {
            // 必须是 providerUnavailable（可重试且会触发上层回落），而不是 schemaViolation/refusal
            guard case .providerUnavailable = error else {
                return XCTFail("应为 providerUnavailable，实际 \(error)")
            }
            XCTAssertTrue(AgentRuntime.isTransient(error), "不可用属于瞬时故障，应当能让上层尝试其它层")
        } catch {
            XCTFail("应抛 LLMGatewayError，实际 \(error)")
        }
    }

    func testQuotaExhaustedIsReportedAsItsOwnReason() {
        let provider = PCCModelsProvider(availabilityProbe: { .unavailable(.quotaExhausted) })
        XCTAssertEqual(provider.availability, .unavailable(.quotaExhausted))
        // 额度用尽的说明必须**告诉用户明天会恢复**（否则他会以为功能坏了）
        let message = PCCModelsProvider.message(for: .quotaExhausted)
        XCTAssertTrue(message.contains("明天"), "实际：\(message)")
    }

    func testEveryUnavailableReasonHasAnHonestChineseMessage() {
        let reasons: [PCCUnavailableReason] = [
            .systemTooOld, .deviceNotEligible, .systemNotReady, .quotaExhausted, .entitlementMissing,
        ]
        for reason in reasons {
            let message = PCCModelsProvider.message(for: reason)
            XCTAssertFalse(message.isEmpty, "\(reason) 没有说明文案")
            XCTAssertTrue(message.contains("。"), "\(reason) 的文案不是一句完整的话：\(message)")
            // 不许出现内部枚举名（用户看过的历史缺陷：界面直接插值枚举）
            XCTAssertFalse(message.contains(reason.rawValue), "\(reason) 把内部标识漏给了用户：\(message)")
        }
    }

    /// 额度用尽与"设备不支持"必须能被用户区分：前者等明天或填 Key，后者只能换设备。
    func testQuotaAndDeviceMessagesAreDistinguishable() {
        XCTAssertNotEqual(
            PCCModelsProvider.message(for: .quotaExhausted),
            PCCModelsProvider.message(for: .deviceNotEligible)
        )
        XCTAssertTrue(PCCModelsProvider.message(for: .quotaExhausted).contains("Key"),
                      "额度用尽时应同时给出「填自己的 Key」这条出路")
    }

    // MARK: 可用时的行为（本机跑不到真实 PCC，故断言"它会去试"）

    /// 即使探测说"可用"，本机（无 Apple 智能 / 无 entitlement）也必须**失败关闭**——
    /// 绝不能返回一个编造的答案。真实 PCC 需要：iOS 27 设备 + Apple 智能可用地区 + PCC entitlement。
    func testAvailableProbeStillFailsClosedWithoutRealPCCEnvironment() async {
        let provider = PCCModelsProvider(availabilityProbe: { .available })
        XCTAssertTrue(provider.availability.isAvailable, "注入的探测结果应当被采纳")
        do {
            let result = try await provider.generate(request: request())
            XCTFail("不该在没有真实 PCC 的环境里返回结果：\(result)")
        } catch {
            // 期望是系统抛出的"本机不支持 Apple 智能"一类错误。
            // 不断言具体类型（跨平台/版本会不同），只断言**确实是抛错而不是假成功**。
            XCTAssertFalse("\(error)".isEmpty)
        }
    }

    /// 探测结果用 `==` 比较（`ModelRouter` 与设置页要据此分支）。
    func testAvailabilityEquatable() {
        XCTAssertEqual(PCCAvailability.available, .available)
        XCTAssertNotEqual(PCCAvailability.available, .unavailable(.quotaExhausted))
        XCTAssertTrue(PCCAvailability.available.isAvailable)
        XCTAssertFalse(PCCAvailability.unavailable(.systemNotReady).isAvailable)
    }
}
