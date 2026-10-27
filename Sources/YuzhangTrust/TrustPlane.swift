import Foundation
import CryptoKit
import YuzhangDomain
import YuzhangShared

// Trust Plane（L7 横切面，docs/01 §2 / docs/13 §1.11）：
// Truth / Evidence / Claim / Calculation / Verification / Policy / Authorization / Audit 八项能力。
// 本文件补齐此前缺失的五项：Truth 分级、Evidence 对象与证据链、Claim 验证、Policy Registry、Coverage。
//
// 核心原则（与普通 chatbot 的区别所在）：
//   - 任何重要结论必须有 Evidence（INV-16），且 Evidence 指向「某个版本」而非"当前值"
//   - Claim → Evidence → Calculation → Supported? 缺少证据的主张必须降级，不能静默保留
//   - TruthType 描述"这是什么"，TruthAuthority 描述"谁说的"——Authority ≠ 正确性

// MARK: - Truth 分级

/// 这条信息在真相层级中属于哪一类。
public enum TruthType: String, Codable, Sendable, CaseIterable {
    case ledgerFact          // 账本事实（唯一真值源）
    case derivedFact         // 由账本确定性派生（余额/现金流/统计）
    case externalFact        // 外部权威数据（汇率等）
    case observedSignal      // 观察到的行为信号（不足以当事实）
    case modelPrediction     // 模型预测（必然带不确定性）
    case aiHypothesis        // AI 假设（最低，需标注）
    case userStatement       // 用户陈述（用户说的，不自动等于事实）
}

/// 来源权威度（不是正确性）。数值越大越应优先采信，但 100 分也可能因实现 bug 出错。
public enum TruthAuthority: Int, Codable, Sendable, Comparable, CaseIterable {
    case ledger = 100
    case verifiedDerived = 90
    case authoritativeExternal = 80
    case userConfirmed = 70
    case observed = 60
    case modelPrediction = 40
    case aiHypothesis = 20

    public static func < (lhs: TruthAuthority, rhs: TruthAuthority) -> Bool { lhs.rawValue < rhs.rawValue }
}

// MARK: - Evidence

public struct EvidenceID: Hashable, Codable, Sendable {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
}

/// 证据类型（可追溯到的最小来源）。
public enum EvidenceType: String, Codable, Sendable, CaseIterable {
    case transaction
    case economicEvent
    case financialState
    case calculation
    case forecast
    case externalFact
    case userStatement
    case goal
    case memory
    case scenarioResult
    case executionEvidence
}

/// 证据对象。关键约束：指向版本（snapshotID / ledgerVersion），永不指向"当前值"——
/// 否则同一条结论在账本变化后会变得无法复现。
public struct Evidence: Hashable, Codable, Sendable {
    public let id: EvidenceID
    public let type: EvidenceType
    public let truthType: TruthType
    public let authority: TruthAuthority
    /// 来源对象 ID（交易 ID / 账户 ID / 引擎名 等）。
    public let sourceID: String
    /// 快照/版本标识：证明"当时看到的是这一版"。
    public let snapshotID: String
    public let observedAt: Date
    public let ledgerVersion: Int64?
    public let modelVersion: String?
    public let contentHash: String
    /// 外源数据可靠性（0…1）；账本派生数据不需要。
    public let reliability: Double?
    /// 人类可读标签（证据展开时展示）。
    public let label: String

    public init(
        id: EvidenceID = EvidenceID(),
        type: EvidenceType,
        truthType: TruthType,
        authority: TruthAuthority,
        sourceID: String,
        snapshotID: String,
        observedAt: Date,
        ledgerVersion: Int64? = nil,
        modelVersion: String? = nil,
        contentHash: String = "",
        reliability: Double? = nil,
        label: String
    ) {
        self.id = id
        self.type = type
        self.truthType = truthType
        self.authority = authority
        self.sourceID = sourceID
        self.snapshotID = snapshotID
        self.observedAt = observedAt
        self.ledgerVersion = ledgerVersion
        self.modelVersion = modelVersion
        self.contentHash = contentHash.isEmpty ? Evidence.hash("\(type.rawValue)|\(sourceID)|\(snapshotID)|\(label)") : contentHash
        self.reliability = reliability
        self.label = label
    }

    /// 内容哈希：证据不可静默改写（审计链用）。
    public static func hash(_ payload: String) -> String {
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 造一条账本事实证据（最常用，authority = ledger）。
    public static func ledgerFact(
        transactionID: String,
        ledgerVersion: Int64,
        observedAt: Date,
        amountLabel: String
    ) -> Evidence {
        Evidence(
            type: .transaction, truthType: .ledgerFact, authority: .ledger,
            sourceID: transactionID, snapshotID: "ledger-v\(ledgerVersion)",
            observedAt: observedAt, ledgerVersion: ledgerVersion,
            label: amountLabel
        )
    }

    /// 造一条确定性派生证据（统计/余额等，authority = verifiedDerived）。
    public static func derived(
        engine: String,
        snapshotID: String,
        ledgerVersion: Int64,
        observedAt: Date,
        label: String
    ) -> Evidence {
        Evidence(
            type: .calculation, truthType: .derivedFact, authority: .verifiedDerived,
            sourceID: engine, snapshotID: snapshotID, observedAt: observedAt,
            ledgerVersion: ledgerVersion, modelVersion: engine, label: label
        )
    }

    /// 造一条模型预测证据（必须带 modelVersion，INV-17）。
    public static func prediction(
        engine: String, modelVersion: String, snapshotID: String,
        observedAt: Date, reliability: Double?, label: String
    ) -> Evidence {
        Evidence(
            type: .forecast, truthType: .modelPrediction, authority: .modelPrediction,
            sourceID: engine, snapshotID: snapshotID, observedAt: observedAt,
            modelVersion: modelVersion, reliability: reliability, label: label
        )
    }
}

/// 证据链：从结论一路回到原始交易/事实（规格要求 ≤3 次点击可回到原始交易）。
public struct EvidenceChain: Hashable, Codable, Sendable {
    public let conclusion: String
    /// 由结论向下的节点，最后一项应落到 .transaction（账本事实）。
    public let nodes: [Evidence]

    public init(conclusion: String, nodes: [Evidence]) {
        self.conclusion = conclusion
        self.nodes = nodes
    }

    /// 是否一路可追溯回账本事实。
    public var reachesLedgerFact: Bool {
        nodes.contains { $0.truthType == .ledgerFact && $0.ledgerVersion != nil }
    }

    /// 链上的最低权威度（用来给整条结论定标注）。
    public var weakestAuthority: TruthAuthority {
        nodes.map(\.authority).min() ?? .aiHypothesis
    }
}

// MARK: - Claim 验证

public enum ClaimKind: String, Codable, Sendable {
    case numeric        // 数值主张（"本月花了 4,300"）
    case causal         // 因果主张（"因为聚餐变多所以超支"）——最易滥用，必须降级
    case comparative    // 对比主张（"比上月多 20%"）
    case predictive     // 预测主张（"月底将结余 1 万"）
    case descriptive    // 描述性（"你常点咖啡"）
}

public struct Claim: Hashable, Codable, Sendable {
    public let statement: String
    public let kind: ClaimKind
    public let evidence: [Evidence]
    public let calculation: String?

    public init(statement: String, kind: ClaimKind, evidence: [Evidence], calculation: String? = nil) {
        self.statement = statement
        self.kind = kind
        self.evidence = evidence
        self.calculation = calculation
    }
}

public struct ClaimVerification: Hashable, Codable, Sendable {
    public let claim: Claim
    public let supported: Bool
    /// 是否因缺少证据被降级改写。
    public let downgraded: Bool
    /// 降级/支持后的最终表述（UI 应展示这一条）。
    public let finalStatement: String

    public init(claim: Claim, supported: Bool, downgraded: Bool, finalStatement: String) {
        self.claim = claim
        self.supported = supported
        self.downgraded = downgraded
        self.finalStatement = finalStatement
    }
}

public enum ClaimVerifier {
    /// Claim → Evidence → Calculation → Supported?
    /// 规则（冻结）：
    /// - 无任何证据 → 不支持（禁止无证据结论）
    /// - 因果主张且没有「计算/派生」类证据 → 降级为「是主要贡献项」，不做因果断言
    /// - 数值/预测主张要求至少一条 authority ≥ observed 的证据
    /// - 预测主张必须带 modelVersion（可重放）
    public static func verify(_ claim: Claim) -> ClaimVerification {
        guard !claim.evidence.isEmpty else {
            return ClaimVerification(claim: claim, supported: false, downgraded: false, finalStatement: claim.statement)
        }
        let hasDerivation = claim.evidence.contains {
            $0.type == .calculation || $0.truthType == .derivedFact
        }
        let strongEnough = claim.evidence.contains { $0.authority >= .observed }

        switch claim.kind {
        case .causal:
            if !hasDerivation {
                return ClaimVerification(
                    claim: claim, supported: false, downgraded: true,
                    finalStatement: "\(claim.statement)（可确认的是：这是主要贡献项，尚不能断定因果关系）"
                )
            }
        case .numeric, .comparative:
            // **数值/比较主张必须有可复算的派生证据**（C-14）：修前只要有一条
            // authority ≥ observed 的证据就放行——而"观察信号"也算 observed，
            // 于是"AI 看到这句话里有个数"足以支撑一个金额主张。
            // 现在要求：至少一条证据是 calculation / derivedFact，且 authority 达标。
            let hasVerifiableDerivation = claim.evidence.contains {
                ($0.type == .calculation || $0.truthType == .derivedFact) && $0.authority >= .observed
            }
            if !strongEnough || !hasVerifiableDerivation {
                return ClaimVerification(
                    claim: claim, supported: false, downgraded: true,
                    finalStatement: "\(claim.statement)（这个数字缺少可复算的依据，暂不作断言）"
                )
            }
        case .predictive:
            // 预测本就来自模型，不要求账本级权威；但必须带模型版本才能重放（INV-17）。
            if claim.evidence.allSatisfy({ $0.modelVersion == nil }) {
                return ClaimVerification(
                    claim: claim, supported: false, downgraded: true,
                    finalStatement: "\(claim.statement)（预测缺少模型版本，无法重放）"
                )
            }
        case .descriptive:
            break
        }
        return ClaimVerification(claim: claim, supported: true, downgraded: false, finalStatement: claim.statement)
    }

    /// 证据覆盖率 = 被支持的主张 / 全部主张。Release Gate 要求 100%。
    public static func coverage(of claims: [Claim]) -> Double {
        // **没有主张 ≠ 100% 覆盖**（C-13）：空集合既没有可验证对象，也没有证据，
        // 记为"满覆盖"会让 Gate 在"什么都没验证"时通过。0 才是诚实的。
        guard !claims.isEmpty else { return 0 }
        let supported = claims.filter { verify($0).supported }.count
        return Double(supported) / Double(claims.count)
    }
}

// MARK: - Policy Registry

/// 策略注册表：阈值必须集中、带版本、可审计（规格：Policy Registry 是冻结项，
/// 但"部分阈值"属不冻结层——因此值可迭代，键与结构稳定）。
public struct PolicyRegistry: Codable, Sendable {
    public private(set) var values: [String: Int]
    public let version: String

    public init(values: [String: Int], version: String = "policy-v1") {
        self.values = values
        self.version = version
    }

    public func int(_ key: PolicyKey) -> Int {
        values[key.rawValue] ?? key.frozenDefault
    }

    /// 冻结默认值（docs/01 §6、Sprint 91）：注意力预算 3/天、Action 低风险 ≤5/天、
    /// 金融变更 ≤2/天、推送 ≤3/天、通知去重冷却 24h、显著波动 15% 或 ¥2,000。
    public static let `default` = PolicyRegistry(values: [:])

    public enum PolicyKey: String, CaseIterable, Sendable {
        case attentionDailyBudget
        case actionLowRiskPerDay
        case actionFinancialPerDay
        case notificationMaxPerDay
        case notificationCooldownHours
        case spikeDeltaPercent
        case spikeDeltaMinor
        case minDataDaysForAnomaly
        case minDataDaysForStrongBaseline

        public var frozenDefault: Int {
            switch self {
            case .attentionDailyBudget: return 3
            case .actionLowRiskPerDay: return 5
            case .actionFinancialPerDay: return 2
            case .notificationMaxPerDay: return 3
            case .notificationCooldownHours: return 24
            case .spikeDeltaPercent: return 15
            case .spikeDeltaMinor: return 2_000_000        // ¥20,000
            case .minDataDaysForAnomaly: return 14
            case .minDataDaysForStrongBaseline: return 90
            }
        }
    }
}

// MARK: - 审计事件（Action/AI 全链路）

/// 审计事件类型（docs/13 §1.10 的 17 项 Action 事件 + AI 运行）。
public enum AuditEventType: String, Codable, Sendable, CaseIterable {
    case actionProposed, actionValidated, policyEvaluated
    case authorizationRequested, authorizationGranted, authorizationDenied
    case actionPrepared, actionConfirmed
    case executionStarted, executionSucceeded, executionFailed, executionUnknown
    case verificationStarted, verificationSucceeded, verificationFailed
    case reconciliationStarted, reconciliationCompleted
    case outcomeRecorded
    case aiRun
}
