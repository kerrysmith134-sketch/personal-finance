import XCTest
import YuzhangDomain
import YuzhangTrust
@testable import YuzhangFinance

/// Trust Plane：证据链 / 主张验证 / 真相分级 / 策略注册表（INV-16，Release Gate: coverage 100%）。
final class TrustPlaneTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_800_000_000)

    private func evidence(_ type: EvidenceType, _ truth: TruthType, _ authority: TruthAuthority,
                          model: String? = nil, label: String = "证据") -> Evidence {
        Evidence(type: type, truthType: truth, authority: authority,
                 sourceID: "src", snapshotID: "snap", observedAt: ref,
                 ledgerVersion: 7, modelVersion: model, label: label)
    }

    // MARK: 证据对象

    func testEvidencePointsToVersionNotCurrentValue() {
        let e = Evidence.ledgerFact(transactionID: "tx-1", ledgerVersion: 42, observedAt: ref, amountLabel: "¥35")
        XCTAssertEqual(e.ledgerVersion, 42)
        XCTAssertEqual(e.snapshotID, "ledger-v42", "证据指向版本，而非「当前值」")
        XCTAssertEqual(e.authority, .ledger)
        XCTAssertFalse(e.contentHash.isEmpty, "证据必须带内容哈希（不可静默改写）")
    }

    func testContentHashIsStableAndInputSensitive() {
        let a = Evidence.ledgerFact(transactionID: "tx-1", ledgerVersion: 1, observedAt: ref, amountLabel: "¥35")
        let b = Evidence.ledgerFact(transactionID: "tx-1", ledgerVersion: 1, observedAt: ref, amountLabel: "¥35")
        XCTAssertEqual(a.contentHash, b.contentHash, "同输入同哈希（可重放）")
        let c = Evidence.ledgerFact(transactionID: "tx-1", ledgerVersion: 2, observedAt: ref, amountLabel: "¥35")
        XCTAssertNotEqual(a.contentHash, c.contentHash, "账本版本变则证据变")
    }

    func testChainMustReachLedgerFact() {
        let onlyDerived = EvidenceChain(conclusion: "本月花了 4,300", nodes: [
            evidence(.calculation, .derivedFact, .verifiedDerived)
        ])
        XCTAssertFalse(onlyDerived.reachesLedgerFact)

        let full = EvidenceChain(conclusion: "本月花了 4,300", nodes: [
            evidence(.calculation, .derivedFact, .verifiedDerived),
            evidence(.transaction, .ledgerFact, .ledger),
        ])
        XCTAssertTrue(full.reachesLedgerFact, "结论必须能回到账本事实")
        XCTAssertEqual(full.weakestAuthority, .verifiedDerived)
    }

    // MARK: 主张验证

    func testClaimWithoutEvidenceIsUnsupported() {
        let claim = Claim(statement: "你花太多了", kind: .numeric, evidence: [])
        let verdict = ClaimVerifier.verify(claim)
        XCTAssertFalse(verdict.supported, "无证据的主张不得通过（INV-16）")
    }

    func testCausalClaimWithoutCalculationIsDowngraded() {
        let causal = Claim(
            statement: "因为聚餐变多，所以本月超支",
            kind: .causal,
            evidence: [evidence(.transaction, .ledgerFact, .ledger)]
        )
        let verdict = ClaimVerifier.verify(causal)
        XCTAssertFalse(verdict.supported)
        XCTAssertTrue(verdict.downgraded, "无计算证据的因果主张必须降级")
        XCTAssertTrue(verdict.finalStatement.contains("主要贡献项"),
                      "降级为贡献项表述，而非保留因果断言")
    }

    func testCausalClaimWithCalculationIsSupported() {
        let causal = Claim(
            statement: "餐饮贡献了主要增量",
            kind: .causal,
            evidence: [
                evidence(.calculation, .derivedFact, .verifiedDerived),
                evidence(.transaction, .ledgerFact, .ledger),
            ]
        )
        XCTAssertTrue(ClaimVerifier.verify(causal).supported)
    }

    func testPredictiveClaimRequiresModelVersion() {
        let noModel = Claim(
            statement: "月底将结余 1 万",
            kind: .predictive,
            evidence: [evidence(.forecast, .modelPrediction, .modelPrediction, model: nil)]
        )
        XCTAssertFalse(ClaimVerifier.verify(noModel).supported, "预测必须可重放（带模型版本）")
        XCTAssertTrue(ClaimVerifier.verify(noModel).finalStatement.contains("模型版本"))

        let withModel = Claim(
            statement: "月底将结余 1 万",
            kind: .predictive,
            evidence: [evidence(.forecast, .modelPrediction, .modelPrediction, model: "forecast-v1")]
        )
        XCTAssertTrue(ClaimVerifier.verify(withModel).supported)
    }

    func testCoverageReport() {
        let good = Claim(statement: "本月支出 4,300", kind: .numeric,
                         evidence: [evidence(.calculation, .derivedFact, .verifiedDerived)])
        let bad = Claim(statement: "你该少花点", kind: .numeric, evidence: [])
        XCTAssertEqual(ClaimVerifier.coverage(of: [good]), 1.0, accuracy: 0.0001)
        XCTAssertEqual(ClaimVerifier.coverage(of: [good, bad]), 0.5, accuracy: 0.0001)
        // **空主张不是满覆盖**（C-13）：没有可验证主张 = 没有证据，
        // 记为 1.0 会让 Gate 在"什么都没验证"时通过。
        XCTAssertEqual(ClaimVerifier.coverage(of: []), 0.0, accuracy: 0.0001, "无主张即无覆盖")
    }

    // MARK: 策略注册表

    func testPolicyRegistryFrozenDefaults() {
        let policy = PolicyRegistry.default
        XCTAssertEqual(policy.int(.attentionDailyBudget), 3)
        XCTAssertEqual(policy.int(.actionLowRiskPerDay), 5)
        XCTAssertEqual(policy.int(.actionFinancialPerDay), 2)
        XCTAssertEqual(policy.int(.notificationMaxPerDay), 3)
        XCTAssertEqual(policy.int(.minDataDaysForAnomaly), 14)
        XCTAssertEqual(policy.int(.minDataDaysForStrongBaseline), 90)
    }

    func testPolicyOverrideKeepsDefaultsForOthers() {
        let policy = PolicyRegistry(values: ["attentionDailyBudget": 5])
        XCTAssertEqual(policy.int(.attentionDailyBudget), 5, "阈值属「不冻结」层，可迭代")
        XCTAssertEqual(policy.int(.actionFinancialPerDay), 2, "未覆盖的键回落冻结默认")
    }

    // MARK: Grounding（答案 → 证据链）

    func testGroundedAnswerHasFullCoverageAndLedgerTrace() {
        let tx = Transaction(accountID: AccountID(), type: .expense,
                             amount: Money(unchecked: 3_500, currency: .cny),
                             occurredAt: ref.addingTimeInterval(-3_600), source: .manual)
        let answer = FinancialAnswer(
            intent: .howMuchSpent,
            headline: "本月已支出 ¥35",
            keyMetrics: [AskMetric(label: "支出", valueMinor: 3_500, currency: .cny)],
            evidence: ["餐饮 ¥35"],
            calculations: ["按本月 1 日至今汇总"],
            caveats: []
        )
        let grounded = AnswerGrounding.ground(answer, ledgerVersion: 9, transactions: [tx], reference: ref)
        XCTAssertEqual(grounded.coverage, 1.0, accuracy: 0.0001, "Release Gate：证据覆盖 100%")
        XCTAssertTrue(grounded.chain.reachesLedgerFact, "可回溯到原始交易（≤3 次点击的前提）")
        // 标注取链上最低权威度：本条链含派生计算(90) + 账本事实(100) → 派生
        XCTAssertEqual(grounded.authorityLabel, "确定性派生")
        XCTAssertTrue(grounded.claims.allSatisfy(\.supported))
    }
}

/// C-14：数值主张必须有**可复算的派生证据**，"观察信号"不足以支撑金额断言。
final class NumericClaimEvidenceTests: XCTestCase {
    private func evidence(_ type: EvidenceType, _ truth: TruthType,
                          _ authority: TruthAuthority) -> Evidence {
        Evidence(
            type: type, truthType: truth, authority: authority,
            sourceID: "src", snapshotID: "snap", observedAt: Date(),
            ledgerVersion: 7, modelVersion: nil, label: "test"
        )
    }

    func testObservationAloneCannotSupportNumericClaim() {
        let claim = Claim(
            statement: "本月花了 4,300",
            kind: .numeric,
            evidence: [evidence(.userStatement, .observedSignal, .observed)]
        )
        let verified = ClaimVerifier.verify(claim)
        XCTAssertFalse(verified.supported, "只有观察信号不能支撑金额主张")
        XCTAssertTrue(verified.downgraded)
        XCTAssertTrue(verified.finalStatement.contains("缺少可复算的依据"))
    }

    func testCalculationEvidenceSupportsNumericClaim() {
        let claim = Claim(
            statement: "本月花了 4,300",
            kind: .numeric,
            evidence: [evidence(.calculation, .derivedFact, .verifiedDerived)]
        )
        XCTAssertTrue(ClaimVerifier.verify(claim).supported)
    }
}
