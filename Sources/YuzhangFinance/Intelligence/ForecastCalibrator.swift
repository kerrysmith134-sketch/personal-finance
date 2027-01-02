import Foundation
import YuzhangDomain
import YuzhangShared

// 审计 P1-10「Forecast Backtesting」的闭环：**发布 → 到期对账 → 记分 → 校准下一次**。
//
// 走查式回测（ForecastEngine.backtest）回答"模型在历史上准不准"；本文件回答
// "当时发出去的那条预测后来兑现了没有"，并把误差回流到下一次发布：
//   · 系统性偏差（总是高估/低估）→ 按样本量收缩后修正中位数；
//   · 区间覆盖率不足 → 按正态分位比放宽 P10–P90（不是拍脑袋乘个系数）；
//   · 样本不足 → 明说"校准中"，并至少放宽 ×1.5，不给"看起来很准"的窄区间。
// 纪律：预测不可靠时**主动降低置信度**，而不是强行给出精确数字。

public struct ForecastScorecard: Hashable, Codable, Sendable {
    public enum Reliability: String, Codable, Sendable {
        /// 到期样本不足（< minSamples）：还在校准，不给"可靠"结论。
        case calibrating
        case reliable
        /// |bias| ≥ 25%：系统性高估/低估。
        case biased
        /// 区间覆盖率 50%–75%：区间偏窄。
        case underCovered
        /// 覆盖率 < 50%：区间基本不可信。
        case unreliable

        public var title: String {
            switch self {
            case .calibrating: return "校准中"
            case .reliable: return "已校准"
            case .biased: return "有系统性偏差"
            case .underCovered: return "区间偏窄"
            case .unreliable: return "不可靠"
            }
        }
    }

    public let samples: Int
    public let maeMinor: Double
    /// 平均绝对百分比误差；实际值为 0 的样本不计；全为 0 → nil。
    public let mapePercent: Double?
    /// 系统性偏差（%）：正 = 高估，负 = 低估。
    public let biasPercent: Double
    /// 实际值落入 P10–P90 的比例（0…1）。
    public let coveragePercent: Double
    /// 方向准确率（相对上一周期：涨/跌判对的比例）；没有基线的记录 → nil。
    public let directionAccuracyPercent: Double?
    /// 下一次发布应把区间放宽的倍数（≥ 1）。
    public let intervalFactor: Double
    public let reliability: Reliability
    public let note: String
}

public struct CalibratedForecast: Hashable, Sendable {
    public let p10Minor: Int64
    public let p50Minor: Int64
    public let p90Minor: Int64
    public let rawP50Minor: Int64
    public let intervalFactor: Double
    public let biasAppliedPercent: Double
    public let reliability: ForecastScorecard.Reliability?
    /// 给用户看的一句话（含置信度）。
    public let label: String

    public init(
        p10Minor: Int64, p50Minor: Int64, p90Minor: Int64, rawP50Minor: Int64,
        intervalFactor: Double, biasAppliedPercent: Double,
        reliability: ForecastScorecard.Reliability?, label: String
    ) {
        self.p10Minor = p10Minor
        self.p50Minor = p50Minor
        self.p90Minor = p90Minor
        self.rawP50Minor = rawP50Minor
        self.intervalFactor = intervalFactor
        self.biasAppliedPercent = biasAppliedPercent
        self.reliability = reliability
        self.label = label
    }
}

public enum ForecastCalibrator {
    public static let minSamples = 3
    public static let targetCoverage = 0.80
    public static let maxIntervalFactor = 3.0
    public static let calibratingIntervalFactor = 1.5
    static let biasThresholdPercent = 25.0

    /// 从**已到期并回填**的记录算记分卡。一条都没有 → nil（没有历史就没有校准结论）。
    public static func scorecard(records: [ForecastRecord]) -> ForecastScorecard? {
        let evaluated = records.filter { $0.isEvaluated }
        guard !evaluated.isEmpty else { return nil }
        let n = Double(evaluated.count)

        var errors: [Double] = []
        var percentErrors: [Double] = []
        var biases: [Double] = []
        var covered = 0
        var directionHits = 0
        var directionSamples = 0
        for r in evaluated {
            guard let actual = r.actualMinor else { continue }
            let error = Double(r.p50Minor) - Double(actual)
            errors.append(abs(error))
            if actual > 0 {
                percentErrors.append(abs(error) / Double(actual) * 100)
                biases.append(error / Double(actual) * 100)
            }
            if Double(actual) >= Double(r.p10Minor), Double(actual) <= Double(r.p90Minor) { covered += 1 }
            if let baseline = r.baselineMinor {
                directionSamples += 1
                let predictedUp = r.p50Minor >= baseline
                let actualUp = actual >= baseline
                if predictedUp == actualUp { directionHits += 1 }
            }
        }
        guard !errors.isEmpty else { return nil }
        let coverage = Double(covered) / n
        let bias = biases.isEmpty ? 0 : biases.reduce(0, +) / Double(biases.count)
        let samples = evaluated.count

        var factor = clamp(zScore(forCoverage: targetCoverage) / zScore(forCoverage: coverage), 1, maxIntervalFactor)
        let reliability: ForecastScorecard.Reliability
        if samples < minSamples {
            reliability = .calibrating
            factor = max(factor, calibratingIntervalFactor)
        } else if coverage < 0.5 {
            reliability = .unreliable
        } else if coverage < 0.75 {
            reliability = .underCovered
        } else if abs(bias) >= biasThresholdPercent {
            reliability = .biased
        } else {
            reliability = .reliable
        }
        let direction = directionSamples > 0 ? Double(directionHits) / Double(directionSamples) * 100 : nil
        return ForecastScorecard(
            samples: samples,
            maeMinor: errors.reduce(0, +) / Double(errors.count),
            mapePercent: percentErrors.isEmpty ? nil : percentErrors.reduce(0, +) / Double(percentErrors.count),
            biasPercent: bias, coveragePercent: coverage, directionAccuracyPercent: direction,
            intervalFactor: factor, reliability: reliability, note: note(
                samples: samples, bias: bias, coverage: coverage, reliability: reliability
            )
        )
    }

    /// 用记分卡校准下一次发布。没有记分卡 → 不改数字，标"校准中"。
    public static func calibrate(
        p10Minor: Int64, p50Minor: Int64, p90Minor: Int64, scorecard: ForecastScorecard?
    ) -> CalibratedForecast {
        guard let scorecard, scorecard.samples > 0 else {
            return CalibratedForecast(
                p10Minor: p10Minor, p50Minor: p50Minor, p90Minor: p90Minor, rawP50Minor: p50Minor,
                intervalFactor: 1, biasAppliedPercent: 0, reliability: nil,
                label: "还没有到期对账的预测，区间按模型原值"
            )
        }
        // 偏差修正：按样本量收缩（n/(n+8)），4 个样本只修 1/3——不拿两三次的偏差当规律
        let applied = scorecard.biasPercent * sampleFactor(scorecard.samples)
        let center = Double(p50Minor) * (1 - applied / 100)
        // 饱和减法：p90 = Int64.max 且 p10 为负时裸减会溢出 trap。
        let halfWidth = Double(max(0, SafeInt64.subtracting(p90Minor, p10Minor))) / 2 * scorecard.intervalFactor
        let adjustedCenter = SafeInt64.convertingSaturating(center.rounded())
        let width = SafeInt64.convertingSaturating(halfWidth.rounded())
        let low = max(0, SafeInt64.subtracting(adjustedCenter, width))
        let high = SafeInt64.adding(adjustedCenter, width)
        let factorText = scorecard.intervalFactor > 1.01
            ? "，区间放宽 ×\(String(format: "%.1f", scorecard.intervalFactor))" : ""
        let biasText = abs(applied) >= 1
            ? String(format: "，中位数按近 %d 次偏差 %@ %.0f%%", scorecard.samples, applied > 0 ? "下调" : "上调", abs(applied))
            : ""
        return CalibratedForecast(
            p10Minor: low, p50Minor: adjustedCenter, p90Minor: high, rawP50Minor: p50Minor,
            intervalFactor: scorecard.intervalFactor, biasAppliedPercent: applied,
            reliability: scorecard.reliability,
            label: "\(scorecard.reliability.title)（近 \(scorecard.samples) 次对账：偏差 \(signedPercent(scorecard.biasPercent))，区间覆盖 \(Int((scorecard.coveragePercent * 100).rounded()))%\(factorText)\(biasText)）"
        )
    }

    /// 分段校准键：收入规律 × 记账密度 × 账本年龄。同类账本才放在一起比
    /// （工资族的预测误差和自由职业者的不该混成一个平均）。
    public static func segmentKey(
        incomeRegularity: IncomeIntelligence.Regularity?, transactionsPerDay: Double, ledgerAgeDays: Int
    ) -> String {
        let income = incomeRegularity?.rawValue ?? "none"
        let density = transactionsPerDay < 0.5 ? "sparse" : (transactionsPerDay < 2 ? "normal" : "dense")
        let age = ledgerAgeDays < 30 ? "new" : (ledgerAgeDays < 180 ? "young" : "mature")
        return "income:\(income)|density:\(density)|age:\(age)"
    }

    // MARK: - 内部

    /// 正态分位 |z|：覆盖率 c 对应的双侧分位（c 夹到 [0.05, 0.98]，避免 0/∞）。
    static func zScore(forCoverage coverage: Double) -> Double {
        abs(inverseNormalCDF((1 + min(0.98, max(0.05, coverage))) / 2))
    }

    static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(hi, max(lo, v)) }

    static func sampleFactor(_ n: Int, half: Double = 8) -> Double { Double(n) / (Double(n) + half) }

    static func signedPercent(_ v: Double) -> String {
        let rounded = Int(v.rounded())
        return rounded > 0 ? "+\(rounded)%" : "\(rounded)%"
    }

    static func note(samples: Int, bias: Double, coverage: Double, reliability: ForecastScorecard.Reliability) -> String {
        switch reliability {
        case .calibrating:
            return "只有 \(samples) 次到期对账（需要 \(minSamples) 次），还在校准——区间已放宽"
        case .reliable:
            return "近 \(samples) 次对账偏差 \(signedPercent(bias))、区间覆盖 \(Int((coverage * 100).rounded()))%，预测可用"
        case .biased:
            return "近 \(samples) 次系统性\(bias > 0 ? "高估" : "低估") \(abs(Int(bias.rounded())))%——下次发布已按偏差修正"
        case .underCovered, .unreliable:
            return "近 \(samples) 次只有 \(Int((coverage * 100).rounded()))% 落在区间内（目标 80%）——区间已放宽，数字仅供参考"
        }
    }

    /// 标准正态分位函数（Acklam 有理逼近，相对误差 < 1.15e-9）。
    static func inverseNormalCDF(_ p: Double) -> Double {
        guard p.isFinite else { return 0 }
        if p <= 0 { return -6 }
        if p >= 1 { return 6 }
        let a = [-3.969683028665376e+01, 2.209460984245205e+02, -2.759285104469687e+02, 1.383577518672690e+02, -3.066479806614716e+01, 2.506628277459239e+00]
        let b = [-5.447609879822406e+01, 1.615858368580409e+02, -1.556989798598866e+02, 6.680131188771972e+01, -1.328068155288572e+01]
        let c = [-7.784894002430293e-03, -3.223964580411365e-01, -2.400758277161838e+00, -2.549732539343734e+00, 4.374664141464968e+00, 2.938163982698783e+00]
        let d = [7.784695709041462e-03, 3.224671290700398e-01, 2.445134137142996e+00, 3.754408661907416e+00]
        let plow = 0.02425
        let phigh = 1 - plow
        if p < plow {
            let q = (-2 * log(p)).squareRoot()
            return (((((c[0] * q + c[1]) * q + c[2]) * q + c[3]) * q + c[4]) * q + c[5])
                / ((((d[0] * q + d[1]) * q + d[2]) * q + d[3]) * q + 1)
        }
        if p <= phigh {
            let q = p - 0.5
            let r = q * q
            return (((((a[0] * r + a[1]) * r + a[2]) * r + a[3]) * r + a[4]) * r + a[5]) * q
                / (((((b[0] * r + b[1]) * r + b[2]) * r + b[3]) * r + b[4]) * r + 1)
        }
        let q = (-2 * log(1 - p)).squareRoot()
        return -(((((c[0] * q + c[1]) * q + c[2]) * q + c[3]) * q + c[4]) * q + c[5])
            / ((((d[0] * q + d[1]) * q + d[2]) * q + d[3]) * q + 1)
    }
}
