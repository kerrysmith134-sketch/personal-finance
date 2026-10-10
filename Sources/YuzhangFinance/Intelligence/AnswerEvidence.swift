import Foundation
import YuzhangDomain
import YuzhangTrust

// Grounded Answer：把确定性引擎的答案接上 Trust Plane。
// 规格要求（Release Gates）：Evidence coverage = 100%、Unsupported financial claim = 0。
// 因此每个 Ask 答案在离开引擎前必须变成「主张 + 证据链」，而不是裸字符串。

public struct GroundedAnswer: Hashable, Sendable {
    public let answer: FinancialAnswer
    /// 从结论回到账本事实的证据链。
    public let chain: EvidenceChain
    public let claims: [ClaimVerification]
    public let coverage: Double

    public init(answer: FinancialAnswer, chain: EvidenceChain, claims: [ClaimVerification], coverage: Double) {
        self.answer = answer
        self.chain = chain
        self.claims = claims
        self.coverage = coverage
    }

    /// 整条回答的可信度标注（取链上最低权威度）。
    public var authorityLabel: String {
        switch chain.weakestAuthority {
        case .ledger: return "账本事实"
        case .verifiedDerived: return "确定性派生"
        case .authoritativeExternal: return "外部权威数据"
        case .userConfirmed: return "用户确认"
        case .observed: return "观察信号"
        case .modelPrediction: return "模型预测"
        case .aiHypothesis: return "AI 假设"
        }
    }
}

public enum AnswerGrounding {
    /// 取多少条底层交易作为账本事实证据（其余以统计证据代表，避免 UI 爆炸）。
    static let maxLedgerEvidence = 8

    public static func ground(
        _ answer: FinancialAnswer,
        ledgerVersion: Int64,
        transactions: [Transaction],
        reference: Date,
        engine: String = "AskEngine",
        modelVersion: String? = nil
    ) -> GroundedAnswer {
        var nodes: [Evidence] = []

        // 1) 顶层：派生/预测证据（回答本身的数字来自哪个引擎与哪一版账本）
        let snapshot = "ledger-v\(ledgerVersion)@\(Int(reference.timeIntervalSince1970))"
        if let metric = answer.keyMetrics.first {
            nodes.append(.derived(
                engine: engine, snapshotID: snapshot, ledgerVersion: ledgerVersion, observedAt: reference,
                label: "\(metric.label) = \(formatMinor(metric.valueMinor, metric.currency))"
            ))
        }

        // 2) 计算口径
        if let calc = answer.calculations.first {
            nodes.append(Evidence(
                type: .calculation, truthType: .derivedFact, authority: .verifiedDerived,
                sourceID: engine, snapshotID: snapshot, observedAt: reference,
                ledgerVersion: ledgerVersion, modelVersion: modelVersion, label: calc
            ))
        }

        // 3) 底层账本事实
        for tx in transactions.prefix(maxLedgerEvidence) where tx.financialStatus == .active {
            nodes.append(.ledgerFact(
                transactionID: tx.id.rawValue.uuidString,
                ledgerVersion: ledgerVersion,
                observedAt: tx.occurredAt,
                amountLabel: "\(tx.type.rawValue) \(formatMinor(tx.amount.minorUnits, tx.amount.currency))"
            ))
        }

        let chain = EvidenceChain(conclusion: answer.headline, nodes: nodes)

        // 主张：headline 的性质由意图决定（花多少=数值；为什么=对比/描述）
        let kind: ClaimKind = {
            switch answer.intent {
            case .howMuchSpent, .howMuchIncome, .netFlow, .safeToSpend: return .numeric
            case .whySpendingMore: return .descriptive
            case .unknown: return .descriptive
            }
        }()
        let claims = [Claim(statement: answer.headline, kind: kind, evidence: nodes,
                            calculation: answer.calculations.first)]
        let verifications = claims.map(ClaimVerifier.verify)

        return GroundedAnswer(
            answer: answer, chain: chain, claims: verifications,
            coverage: ClaimVerifier.coverage(of: claims)
        )
    }

    static func formatMinor(_ minor: Int64, _ currency: CurrencyCode) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        formatter.groupingSeparator = ","
        let amount = formatter.string(from: NSNumber(value: Double(minor) / 100)) ?? "\(minor)"
        return "\(currency.rawValue) \(amount)"
    }
}
