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
    /// 冻结决策表（docs/01 §8：Need → Complexity → Risk → Privacy → Latency → Cost）：
    /// 1. 本地规则置信度达标 → localRules（最快、零成本、零隐私面）
    /// 2. 复杂但端侧可用 → onDevice（免费/离线/私有）
    /// 3. 端侧不可用且用户开启云端 → cloud
    /// 4. 其余 → localRules 兜底（INV-18：AI 不可用记账照常）
    ///
    /// **关于"输入长度"**：原实现给云端加了 `inputLength > 12` 的门槛。
    /// 那个判据对中文记账是错的复杂度代理——「昨天那个东西」只有 6 个字，
    /// 却恰恰是最需要补全的一句；而按冻结规格，阈值属于**不冻结**清单（docs/01 §9），
    /// 可以按产品判断修正。真正的成本优化在前面：本地规则能解析就根本走不到这里。
    /// 所以只要用户**显式开启了云端**、本地与端侧都没接住，就应该让云端兜住这一层；
    /// 否则会出现"本地没解析出来 + 端侧不可用 + 用户开了云端 → 仍然静默退回本地"，
    /// 用户看到的是"AI 没反应"，且没有任何地方说明为什么。
    /// 复杂度信号仍然采集（`complexitySignals`），供排序/遥测使用，不再作为硬门槛。
    public static func route(_ ctx: RouteContext) -> ModelTier {
        if ctx.localConfidenceSufficient { return .localRules }
        if ctx.onDeviceAvailable { return .onDevice }
        if ctx.cloudEnabled { return .cloud }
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
