import Foundation
import YuzhangDomain

// Trust 横切面的核心类型（docs/01 §2 L7、Sprint 75 §42）。
// Recommendation ≠ Authorization ≠ Execution ≠ Verification（INV-07/08/09）。

public enum RiskLevel: String, Codable, Sendable, Comparable {
    case r0 = "R0" // 只读
    case r1 = "R1" // 本地可逆
    case r2 = "R2" // 本地影响状态
    case r3 = "R3" // 需确认的变更
    case r4 = "R4" // 外部副作用准备
    case r5 = "R5" // 外部副作用执行（P0 禁止自动执行）

    public static func < (lhs: RiskLevel, rhs: RiskLevel) -> Bool {
        let order: [RiskLevel] = [.r0, .r1, .r2, .r3, .r4, .r5]
        guard let l = order.firstIndex(of: lhs), let r = order.firstIndex(of: rhs) else { return false }
        return l < r
    }
}

public enum AuthorizationDecision: String, Codable, Sendable {
    case authorized
    case denied
    case confirmationRequired
}

/// Action 执行前的授权证明：任一关键检查为 false → 不执行。
public struct AuthorizationProof: Codable, Sendable {
    public let actionID: ActionID
    public let principalID: PrincipalID
    public let permissionID: String
    public let scopeMatched: Bool
    public let constraintsMatched: Bool
    public let amountWithinLimit: Bool
    public let timeWithinLimit: Bool
    public let policyVersion: String
    public let decision: AuthorizationDecision
    public let evaluatedAt: Date

    public init(
        actionID: ActionID,
        principalID: PrincipalID,
        permissionID: String,
        scopeMatched: Bool,
        constraintsMatched: Bool,
        amountWithinLimit: Bool,
        timeWithinLimit: Bool,
        policyVersion: String,
        decision: AuthorizationDecision,
        evaluatedAt: Date = Date()
    ) {
        self.actionID = actionID
        self.principalID = principalID
        self.permissionID = permissionID
        self.scopeMatched = scopeMatched
        self.constraintsMatched = constraintsMatched
        self.amountWithinLimit = amountWithinLimit
        self.timeWithinLimit = timeWithinLimit
        self.policyVersion = policyVersion
        self.decision = decision
        self.evaluatedAt = evaluatedAt
    }

    /// 所有硬性检查必须全部通过才允许执行（fail closed）。
    public var isExecutionSafe: Bool {
        decision == .authorized
            && scopeMatched
            && constraintsMatched
            && amountWithinLimit
            && timeWithinLimit
    }
}

/// 用户认定「绝不可违反」的约束（Constitution），与 Configuration/Preference 严格区分（docs/01 §7）。
public struct FinancialConstitution: Codable, Sendable {
    /// 例：最低现金缓冲（主币种 minor units）。
    public var minimumCashBufferMinor: Int64?
    public var policyVersion: String

    public init(minimumCashBufferMinor: Int64? = nil, policyVersion: String = "constitution-v1") {
        self.minimumCashBufferMinor = minimumCashBufferMinor
        self.policyVersion = policyVersion
    }
}
