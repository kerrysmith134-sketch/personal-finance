import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
import YuzhangDomain
import YuzhangShared

// PCC Models Provider（Apple Private Cloud Compute，iOS 27+）：
//
// 为什么值得单独一层：语账此前的"云端 AI"有一个结构性摩擦——**要用户自己申请并填入 API Key**。
// 这既劝退普通用户，也让"订阅制"很难自圆其说（"AI 花的还是我自己的钱"）。
// Apple 给小开发者的政策是：**加入 App Store Small Business Program 且首次下载 < 200 万次**，
// 即可**免费**使用 Foundation Models on Private Cloud Compute（零云 API 成本）。
// 来源：https://developer.apple.com/private-cloud-compute/
//
// 于是云端那一档可以变成：
//   ① PCC（免费、用户无需任何 Key）
//   ② 用户自带 Key（PCC 不可用 / 当日额度用尽 / 中国大陆等 Apple Intelligence 未覆盖地区）
//   ③ 确定性兜底（INV-18）
//
// 两条必须遵守的边界（都来自 Apple 同页）：
//   · **有每日用量上限**（`quotaUsage` 可读）→ 超限时如实降级，绝不静默变差；
//   · **只在 Apple Intelligence 可用地区生效** → 中国区仍需"自带 Key"兜底，
//     所以本 Provider 是**新增一层**，不是替换 `OpenAICompatibleProvider`。

/// PCC 不可用的原因（用于给用户一句人话，而不是"AI 没回答"）。
public enum PCCUnavailableReason: String, Sendable {
    case systemTooOld        // 系统版本不到（需 iOS 27+）
    case deviceNotEligible   // 设备不支持
    case systemNotReady      // Apple Intelligence 未就绪
    case quotaExhausted      // 当日额度用尽
    case entitlementMissing  // 未取得 PCC entitlement（或非 SBP 成员）
}

/// PCC 可用性探测结果。
public enum PCCAvailability: Sendable, Equatable {
    case available
    case unavailable(PCCUnavailableReason)

    public var isAvailable: Bool { self == .available }
}

public final class PCCModelsProvider: LLMGateway, @unchecked Sendable {
    /// 可用性探测（可注入，便于测试；生产默认问系统）。
    private let availabilityProbe: () -> PCCAvailability

    public init(availabilityProbe: (() -> PCCAvailability)? = nil) {
        self.availabilityProbe = availabilityProbe ?? { Self.systemAvailability() }
    }

    // MARK: 探测

    public static func systemAvailability() -> PCCAvailability {
        // PCC（PrivateCloudComputeLanguageModel）是 iOS 27 SDK 才有的类型：
        // 旧工具链（如 CI 的 Xcode 26.3）里 `canImport(FoundationModels)` 为真、但该类型不存在，
        // 编译会直接失败 → 用编译器版本守卫；旧工具链一律如实回"系统太旧"。
        #if canImport(FoundationModels) && swift(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            let model = PrivateCloudComputeLanguageModel()
            switch model.availability {
            case .available:
                // 额度用尽时"可用"是骗人的：客户端自己先判一次，避免白跑一趟再失败。
                return model.quotaUsage.isLimitReached ? .unavailable(.quotaExhausted) : .available
            case .unavailable(let why):
                switch why {
                case .deviceNotEligible: return .unavailable(.deviceNotEligible)
                case .systemNotReady: return .unavailable(.systemNotReady)
                @unknown default: return .unavailable(.systemNotReady)
                }
            }
        }
        return .unavailable(.systemTooOld)
        #else
        return .unavailable(.systemTooOld)
        #endif
    }

    /// 当前可用性（供 `ModelRouter` / 设置页展示）。
    public var availability: PCCAvailability { availabilityProbe() }

    /// 给用户看的原因说明。**不许含糊成"AI 不可用"**——用户要知道该等明天、还是该配 Key。
    public static func message(for reason: PCCUnavailableReason) -> String {
        switch reason {
        case .systemTooOld: return "这台设备/系统还不支持 Apple 的免费云端模型（需要 iOS 27 及以上）。"
        case .deviceNotEligible: return "这台设备不在 Apple 智能的支持范围内。"
        case .systemNotReady: return "Apple 智能还没就绪（可能未开启或正在准备）。"
        case .quotaExhausted: return "今天的免费 AI 额度用完了，明天恢复；也可以填自己的 API Key 立刻继续。"
        case .entitlementMissing: return "当前构建没有取得 Apple 免费云端模型的授权。"
        }
    }

    // MARK: LLMGateway

    public func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
        guard availabilityProbe().isAvailable else {
            throw LLMGatewayError.providerUnavailable
        }
        #if canImport(FoundationModels) && swift(>=6.4)
        if #available(iOS 27.0, macOS 27.0, *) {
            return try await generateWithPCC(request: request)
        }
        #endif
        throw LLMGatewayError.providerUnavailable
    }

    #if canImport(FoundationModels) && swift(>=6.4)
    /// 与端侧 `FoundationModelsProvider` 相同的 Schema-first 形态：
    /// 提示词要求 JSON，模型产出后解码成目标 `T`（解码失败 → `schemaViolation`，由上层决定降级）。
    @available(iOS 27.0, macOS 27.0, *)
    private func generateWithPCC<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
        let session = LanguageModelSession(model: PrivateCloudComputeLanguageModel())
        let prompt = """
        \(request.systemPrompt)

        只输出 JSON，不要任何解释或 Markdown 代码块。

        \(request.userContent)
        """
        let response = try await session.respond(to: prompt, generating: PCCJSONText.self)
        let content = response.content.text
        guard let data = content.data(using: .utf8) else {
            throw LLMGatewayError.schemaViolation("PCC 返回内容不是 UTF-8")
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw LLMGatewayError.schemaViolation("PCC 返回的 JSON 与目标 schema 不符：\(error)")
        }
    }
    #endif
}

#if canImport(FoundationModels) && swift(>=6.4)
/// 让 PCC 直接产出**一段 JSON 文本**：我们自己在外面解码成目标 `T`，
/// 这样同一个 Provider 能服务多种载荷（规划、作答、抽取），不必为每种载荷写一个 @Generable 结构。
@available(iOS 27.0, macOS 27.0, *)
@Generable
struct PCCJSONText {
    @Guide(description: "严格按调用方要求的 JSON 结构输出，不要加解释、不要加 Markdown 代码块")
    var text: String
}
#endif
