import XCTest
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

/// 审计 P1-10「Forecast Backtesting」：预测校准闭环（发布 → 到期对账 → 记分 → 校准下一次）。
///
/// 纪律：样本不足明说"校准中"并放宽区间；系统性偏差按样本量收缩后修正；区间放宽倍数来自
/// 正态分位比（不是拍脑袋）；预测与回测的实际值必须同一口径（折算 / 退款 / 单日下限 0）。
final class ForecastCalibrationTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var made: Date { calendar.date(from: DateComponents(year: 2026, month: 9, day: 1, hour: 12))! }

    private func record(
        _ p10: Int64, _ p50: Int64, _ p90: Int64, actual: Int64?, baseline: Int64? = nil, day: Int = 1
    ) -> ForecastRecord {
        ForecastRecord(
            id: "2026-09-0\(day)", madeAt: made.addingTimeInterval(Double(day - 1) * 86_400), horizonDays: 30,
            currency: "CNY", p10Minor: p10, p50Minor: p50, p90Minor: p90, baselineMinor: baseline,
            ledgerVersion: 1, inputSnapshot: "abc", modelVersion: "montecarlo-v1", segment: "s", actualMinor: actual
        )
    }

    // 第 179 轮：记分卡的 MAE / 偏差 / 覆盖率逐项可复算；覆盖 50% → 区间偏窄，放宽倍数 = z80/z50。
    func testScorecardIsComputable() {
        let records = [
            record(8_000, 10_000, 12_000, actual: 11_000),
            record(8_000, 10_000, 12_000, actual: 9_000, day: 2),
            record(8_000, 10_000, 12_000, actual: 13_000, day: 3),
            record(8_000, 10_000, 12_000, actual: 7_000, day: 4),
        ]
        let card = ForecastCalibrator.scorecard(records: records)
        XCTAssertEqual(card?.samples, 4)
        XCTAssertEqual(card?.maeMinor ?? 0, 2_000, accuracy: 0.001)
        // 偏差按"误差/实际值"计，不对称：(−10/110 + 10/90 − 30/130 + 30/70)/4
        XCTAssertEqual(card?.biasPercent ?? 99, 5.45, accuracy: 0.01)
        XCTAssertEqual(card?.mapePercent ?? 0, 21.53, accuracy: 0.05)
        XCTAssertEqual(card?.coveragePercent ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(card?.reliability, .underCovered)
        XCTAssertEqual(card?.intervalFactor ?? 0, 1.2816 / 0.6745, accuracy: 0.01)
        XCTAssertTrue(card?.note.contains("50%") ?? false, card?.note ?? "")
        XCTAssertNil(card?.directionAccuracyPercent, "没有基线就不给方向准确率")
    }

    // 第 180 轮：不到 3 次到期对账 → 校准中，区间至少放宽 ×1.5；一条都没有 → nil。
    func testFewSamplesAreCalibrating() {
        let card = ForecastCalibrator.scorecard(records: [record(8_000, 10_000, 12_000, actual: 10_000), record(8_000, 10_000, 12_000, actual: 10_000, day: 2)])
        XCTAssertEqual(card?.reliability, .calibrating)
        XCTAssertEqual(card?.intervalFactor ?? 0, 1.5, accuracy: 0.001)
        XCTAssertTrue(card?.note.contains("只有 2 次") ?? false, card?.note ?? "")
        XCTAssertNil(ForecastCalibrator.scorecard(records: []))
        XCTAssertNil(ForecastCalibrator.scorecard(records: [record(8_000, 10_000, 12_000, actual: nil)]), "没回填实际值的记录不算样本")
    }

    // 第 181 轮：区间够宽但总是高估 30% → 有系统性偏差；覆盖 < 50% → 不可靠。
    func testBiasAndUnreliableLabels() {
        let biased = ForecastCalibrator.scorecard(records: (1...4).map {
            record(5_000, 10_000, 15_000, actual: 7_000, day: $0)
        })
        XCTAssertEqual(biased?.reliability, .biased)
        XCTAssertEqual(biased?.biasPercent ?? 0, 42.86, accuracy: 0.05, "误差按实际值计：3000/7000")
        XCTAssertTrue(biased?.note.contains("高估 43%") ?? false, biased?.note ?? "")

        let unreliable = ForecastCalibrator.scorecard(records: (1...4).map {
            record(9_500, 10_000, 10_500, actual: Int64([2_000, 30_000, 1_000, 50_000][$0 - 1]), day: $0)
        })
        XCTAssertEqual(unreliable?.reliability, .unreliable)
        XCTAssertEqual(unreliable?.intervalFactor, ForecastCalibrator.maxIntervalFactor, "放宽有上限，不无限放大")
    }

    // 第 182 轮：校准——中位数按偏差修正（按样本量收缩），区间按倍数放宽；没有记分卡不改数字。
    func testCalibrateAdjustsCenterAndWidth() {
        let biased = ForecastCalibrator.scorecard(records: (1...4).map {
            record(5_000, 10_000, 15_000, actual: 8_000, day: $0)   // bias = 2000/8000 = +25%
        })!
        XCTAssertEqual(biased.reliability, .biased)
        let adjusted = ForecastCalibrator.calibrate(p10Minor: 5_000, p50Minor: 10_000, p90Minor: 15_000, scorecard: biased)
        // applied = 25% × 4/(4+8) = 8.33% → 10,000 × 0.9167 = 9,167
        XCTAssertEqual(adjusted.p50Minor, 9_167)
        XCTAssertEqual(adjusted.rawP50Minor, 10_000)
        XCTAssertEqual(adjusted.biasAppliedPercent, 8.33, accuracy: 0.01)
        XCTAssertEqual(adjusted.reliability, .biased)
        XCTAssertTrue(adjusted.label.contains("下调 8%"), adjusted.label)

        let raw = ForecastCalibrator.calibrate(p10Minor: 5_000, p50Minor: 10_000, p90Minor: 15_000, scorecard: nil)
        XCTAssertEqual(raw.p10Minor, 5_000); XCTAssertEqual(raw.p50Minor, 10_000); XCTAssertEqual(raw.p90Minor, 15_000)
        XCTAssertTrue(raw.label.contains("还没有到期对账"), raw.label)

        // 覆盖不足 → 区间放宽且中位数不动（bias 0）
        let narrow = ForecastCalibrator.scorecard(records: (1...4).map {
            record(8_000, 10_000, 12_000, actual: Int64([$0 == 1 ? 11_000 : ($0 == 2 ? 9_000 : ($0 == 3 ? 13_000 : 7_000))][0]), day: $0)
        })!
        let widened = ForecastCalibrator.calibrate(p10Minor: 8_000, p50Minor: 10_000, p90Minor: 12_000, scorecard: narrow)
        XCTAssertEqual(narrow.reliability, .underCovered)
        // 中位数只按（收缩后的）小偏差微调：+5.45% × 1/3 ≈ −1.8%
        XCTAssertEqual(widened.p50Minor, 9_818)
        XCTAssertEqual(widened.intervalFactor, narrow.intervalFactor)
        XCTAssertLessThan(widened.p10Minor, 8_000)
        XCTAssertGreaterThan(widened.p90Minor, 12_000)
        XCTAssertGreaterThanOrEqual(widened.p10Minor, 0)
    }

    // 第 183 轮：方向准确率（相对上一周期涨/跌）只在有基线时计算。
    func testDirectionAccuracyNeedsBaseline() {
        let card = ForecastCalibrator.scorecard(records: [
            record(8_000, 10_000, 12_000, actual: 11_000, baseline: 9_000),   // 涨 ✓
            record(8_000, 10_000, 12_000, actual: 8_500, baseline: 9_000, day: 2),   // 预测涨实际跌 ✗
            record(7_000, 8_000, 9_000, actual: 8_500, baseline: 9_000, day: 3),     // 跌 ✓
        ])
        XCTAssertEqual(card?.directionAccuracyPercent ?? 0, 66.67, accuracy: 0.01)
    }

    // 第 184 轮：分段键 = 收入规律 × 记账密度 × 账本年龄。
    func testSegmentKey() {
        XCTAssertEqual(ForecastCalibrator.segmentKey(incomeRegularity: .regular, transactionsPerDay: 0.2, ledgerAgeDays: 10),
                       "income:regular|density:sparse|age:new")
        XCTAssertEqual(ForecastCalibrator.segmentKey(incomeRegularity: nil, transactionsPerDay: 1.5, ledgerAgeDays: 100),
                       "income:none|density:normal|age:young")
        XCTAssertEqual(ForecastCalibrator.segmentKey(incomeRegularity: .irregular, transactionsPerDay: 3, ledgerAgeDays: 400),
                       "income:irregular|density:dense|age:mature")
    }

    // 第 185 轮：正态分位函数的已知值。
    func testInverseNormalCDFKnownValues() {
        XCTAssertEqual(ForecastCalibrator.inverseNormalCDF(0.5), 0, accuracy: 1e-9)
        XCTAssertEqual(ForecastCalibrator.inverseNormalCDF(0.9), 1.2816, accuracy: 1e-3)
        XCTAssertEqual(ForecastCalibrator.inverseNormalCDF(0.975), 1.9600, accuracy: 1e-3)
        XCTAssertEqual(ForecastCalibrator.inverseNormalCDF(0.05), -1.6449, accuracy: 1e-3)
    }

    // MARK: 预测 / 回测口径一致

    private func tx(_ type: TransactionType, _ yuan: Int64, day: Int, currency: CurrencyCode = .cny, effect: Int64? = nil) -> Transaction {
        Transaction(
            accountID: AccountID(), type: type, amount: Money(unchecked: yuan * 100, currency: currency),
            occurredAt: calendar.date(byAdding: .day, value: -day, to: made)!, source: .manual,
            effectAmountMinor: effect, effectCurrency: effect == nil ? nil : .cny
        )
    }

    // 第 186 轮：实际净支出 = 折算后的支出 − 退款（单日下限 0）；无快照的外币排除。
    func testActualNetExpenseConvention() {
        let period = DateInterval(start: calendar.date(byAdding: .day, value: -10, to: made)!, duration: 10 * 86_400)
        let txs = [
            tx(.expense, 1_000, day: 1), tx(.refund, 300, day: 1),
            tx(.expense, 12, day: 2, currency: .jpy, effect: 62),        // 有快照 → 计 0.62 元
            tx(.expense, 9_999, day: 3, currency: .jpy),                 // 无快照 → 排除
            tx(.expense, 100, day: 4), tx(.refund, 500, day: 4),         // 当日退多了 → 当日记 0
            tx(.expense, 200, day: 5),
            tx(.income, 50_000, day: 6),                                   // 收入不进支出
        ]
        let expectedNet: Int64 = 700_00 + 62 + 200_00
        XCTAssertEqual(ForecastEngine.actualNetExpense(transactions: txs, currency: cny, period: period), expectedNet)
    }

    // 第 187 轮：预测窗口里的外币（有快照）也参与预测；退款压低日均。
    func testForecastUsesSettledAmounts() {
        var txs: [Transaction] = []
        for d in 1...20 { txs.append(tx(.expense, 100, day: d)) }
        let base = ForecastEngine.expenseForecast(transactions: txs, reference: made, currency: cny, simulations: 500)!
        XCTAssertEqual(base.p50Minor, 3_000_00, "每天 100 → 30 天 = 3,000")

        // 把其中一天换成外币快照 2,000 日元 = 100 元（同额）→ 预测不变
        var foreign = txs
        foreign[3] = tx(.expense, 2_000, day: 4, currency: .jpy, effect: 10_000)
        let withForeign = ForecastEngine.expenseForecast(transactions: foreign, reference: made, currency: cny, simulations: 500)!
        XCTAssertEqual(withForeign.p50Minor, base.p50Minor)

        // 把最后一天换成同额支出 + 50 元退款 → 日均降 2.5 → 中位数降
        var refunded = txs
        refunded.append(tx(.refund, 50, day: 20))
        let withRefund = ForecastEngine.expenseForecast(transactions: refunded, reference: made, currency: cny, simulations: 500)!
        XCTAssertLessThan(withRefund.p50Minor, base.p50Minor)
    }
}
