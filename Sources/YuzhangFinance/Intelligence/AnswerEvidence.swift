import Foundation
import YuzhangDomain
import YuzhangShared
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

    /// 未被证据支持的主张（C-12：这些主张**必须**影响最终发布文本，而不是只挂在数据里）。
    public var unsupportedClaims: [ClaimVerification] { claims.filter { !$0.supported } }

    /// 这条回答离开引擎前是否需要附加限定说明。
    public var requiresQualification: Bool { coverage < 1.0 || !unsupportedClaims.isEmpty }

    /// **实际发布给用户的陈述**：优先用每条主张的 `finalStatement`
    /// （Trust Plane 已把"无法证实的主张"降级成"能确认的是…"的措辞）。
    ///
    /// 修前 `finalStatement` 全仓没有消费方——证据链算完就丢，
    /// 于是"数值主张不被支持"照样原样展示（审计 C-12）。
    public var publishedStatement: String {
        let statements = claims.map(\.finalStatement)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !statements.isEmpty else { return answer.headline }
        // 去重但保序：同一句在多个主张里出现不要重复说
        var seen = Set<String>()
        return statements.filter { seen.insert($0).inserted }.joined(separator: " ")
    }

    /// 需要挂在回答旁的说明（nil = 无需说明）。
    public var qualification: String? {
        guard requiresQualification else { return nil }
        let unsupported = unsupportedClaims.count
        if unsupported > 0 {
            return "有 \(unsupported) 项主张缺少账本证据支持，已降级为说明性表述。"
        }
        return "这条回答的证据覆盖不完整（\(Int((coverage * 100).rounded()))%），仅供参考。"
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

    /// 这条结论牵涉账本里哪一段时间。`nil` = 与账本无关（例如贷款计算）。
    ///
    /// 为什么要显式区分：证据链的意义是"这条结论是从哪几笔账推出来的"。
    /// 此前实现是从调用方给的一整份交易列表里取 `prefix(8)`，而该列表按 `occurred_at` **升序**——
    /// 于是"本月花了多少"的证据链列出的是**全账本最老的那 8 笔**（真实用户会看到几年前的账）；
    /// 而贷款计算这种与账本毫无关系的结论，也会被塞进 8 笔交易当"证据"（假证据比没证据更糟）。
    static func evidencePeriod(for intent: AskIntent, reference: Date, calendar: Calendar) -> DateInterval? {
        switch intent {
        case .howMuchSpent, .howMuchIncome, .netFlow, .safeToSpend, .whySpendingMore:
            let start = calendar.date(from: calendar.dateComponents([.year, .month], from: reference)) ?? reference
            return DateInterval(start: start, end: reference.addingTimeInterval(1))
        case .debtCalculation, .unknown:
            // 纯计算 / 答不上来：证据是计算口径本身，不是账本里的交易。
            // （把不相干的交易列成"证据"比没有证据更糟：它看起来像有依据。）
            return nil
        }
    }

    public static func ground(
        _ answer: FinancialAnswer,
        ledgerVersion: Int64,
        transactions: [Transaction],
        reference: Date,
        engine: String = "AskEngine",
        modelVersion: String? = nil,
        calendar: Calendar = .current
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

        // 3) 底层账本事实：**先筛（算数 + 落在结论对应的时间段内）再截断**，
        //    顺序反了会得到"8 笔里混着不算数的"或"列出了别的月份的账"。
        if let period = evidencePeriod(for: answer.intent, reference: reference, calendar: calendar) {
            for tx in transactions
                .filter({ $0.countsTowardTotals && $0.occurredAt >= period.start && $0.occurredAt < period.end })
                .sorted(by: { $0.occurredAt > $1.occurredAt })      // 近的在前：读起来就是"最近的几笔"
                .prefix(maxLedgerEvidence) {
                nodes.append(.ledgerFact(
                    transactionID: tx.id.rawValue.uuidString,
                    ledgerVersion: ledgerVersion,
                    observedAt: tx.occurredAt,
                    amountLabel: "\(tx.type.rawValue) \(formatMinor(tx.amount.minorUnits, tx.amount.currency))"
                ))
            }
        }

        let chain = EvidenceChain(conclusion: answer.headline, nodes: nodes)

        // 主张：headline 的性质由意图决定（花多少=数值；为什么=对比/描述）
        let kind: ClaimKind = {
            switch answer.intent {
            case .howMuchSpent, .howMuchIncome, .netFlow, .safeToSpend: return .numeric
            case .whySpendingMore: return .descriptive
            case .debtCalculation, .unknown: return .descriptive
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

    /// 金额呈现只有一处实现（`MoneyText`）：此前这里又写了一份 NumberFormatter，
    /// 于是证据链上写的是「CNY 88.00」，而卡片标题写的是「¥88」——同一笔钱两种写法。
    static func formatMinor(_ minor: Int64, _ currency: CurrencyCode) -> String {
        MoneyText.format(minor: minor, currencyCode: currency.rawValue, minorUnitScale: currency.minorUnitScale)
    }
}
