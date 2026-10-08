import Foundation
import YuzhangDomain

// Model Router 正式化（docs/01 §8 冻结路由公式）：
// Need → Complexity → Risk → Privacy → Latency → Cost → Model Router。
// 不是"什么都给最强模型"，也不是"永远本地"——按请求特征分层。

public enum ModelTier: String, Codable, Sendable {
    case localRules    // 本地规则引擎（零成本，最快）
    case onDevice      // 端侧 FM（免费/离线/私有）
    case cloud         // 云端 LLM（最强推理，用户显式开启）
}

public struct RouteContext: Sendable {
    /// 本地规则引擎的置信度是否达标。
    public var localConfidenceSufficient: Bool
    /// 输入复杂度信号：长度、含数字、含多意图连接词。
    public var inputLength: Int
    public var containsNumbers: Bool
    public var multiClause: Bool
    /// 用户是否开启云端 AI。
    public var cloudEnabled: Bool
    /// 端侧模型是否可用（设备支持 + 已授权）。
    public var onDeviceAvailable: Bool

    public init(
        localConfidenceSufficient: Bool, inputLength: Int, containsNumbers: Bool,
        multiClause: Bool, cloudEnabled: Bool, onDeviceAvailable: Bool
    ) {
        self.localConfidenceSufficient = localConfidenceSufficient
        self.inputLength = inputLength
        self.containsNumbers = containsNumbers
        self.multiClause = multiClause
        self.cloudEnabled = cloudEnabled
        self.onDeviceAvailable = onDeviceAvailable
    }
}

public enum ModelRouter {
    /// 冻结决策表（docs/01 §6 升级 1 三层路由的正式化）：
    /// 1. 本地规则置信度达标 → localRules（最快、零成本、零隐私面）
    /// 2. 复杂但端侧可用 → onDevice（免费/离线/私有）
    /// 3. 端侧不可用且用户开启云端 → cloud
    /// 4. 其余 → localRules 兜底（INV-18：AI 不可用记账照常）
    public static func route(_ ctx: RouteContext) -> ModelTier {
        if ctx.localConfidenceSufficient { return .localRules }
        if ctx.onDeviceAvailable { return .onDevice }
        if ctx.cloudEnabled && ctx.inputLength > 12 { return .cloud }
        return .localRules
    }

    /// 复杂度信号采集（从原始输入）。
    public static func complexitySignals(for input: String) -> (length: Int, numbers: Bool, multiClause: Bool) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let numbers = trimmed.rangeOfCharacter(from: .decimalDigits) != nil
        let multiClause = trimmed.contains("，") || trimmed.contains(",") || trimmed.contains("；")
        return (trimmed.count, numbers, multiClause)
    }
}
