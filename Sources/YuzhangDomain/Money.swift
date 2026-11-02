import Foundation

// CurrencyCode（docs/02 §2）：ISO 4217 三位大写字母。
public struct CurrencyCode: Hashable, Codable, Sendable, RawRepresentable, CustomStringConvertible {
    public let rawValue: String

    public init?(rawValue: String) {
        let code = rawValue.uppercased()
        guard code.count == 3, code.allSatisfy({ $0.isLetter && $0.isASCII }) else { return nil }
        self.rawValue = code
    }

    public init(unchecked rawValue: String) { self.rawValue = rawValue }

    public static let cny = CurrencyCode(unchecked: "CNY")
    public static let usd = CurrencyCode(unchecked: "USD")
    public static let jpy = CurrencyCode(unchecked: "JPY")
    public static let eur = CurrencyCode(unchecked: "EUR")

    public var description: String { rawValue }

    /// 该币种的**最小单位指数**（C-35）：1 元 = 10^scale 个最小单位。
    ///
    /// 修前导入对所有币种一律 ×100：日元没有小数位，JPY 账单的 ¥1000 会被记成
    /// 1000×100 minor units（放大 100 倍），而且不会报错。
    /// 只列**确定**的无小数币种；未列出的按 2 位（绝大多数 ISO 4217 币种）。
    public var minorUnitScale: Int {
        switch rawValue.uppercased() {
        case "JPY", "KRW", "VND", "CLP", "ISK", "XAF", "XOF", "XPF", "BIF", "DJF",
             "GNF", "KMF", "MGA", "PYG", "RWF", "UGX", "VUV", "XAG", "XAU":
            return 0
        case "BHD", "IQD", "JOD", "KWD", "LYD", "OMR", "TND":
            return 3
        default:
            return 2
        }
    }
}

// Money（INV-01 真值语义）：minorUnits 恒正，方向由 TransactionType/EconomicEffect 决定。
// 绝对禁止 Double/Float 参与金融真值计算（docs/02 §2）。
public struct Money: Hashable, Codable, Sendable, CustomStringConvertible {
    public let minorUnits: Int64
    public let currency: CurrencyCode

    public init?(minorUnits: Int64, currency: CurrencyCode) {
        guard minorUnits >= 0 else { return nil }
        self.minorUnits = minorUnits
        self.currency = currency
    }

    public init(unchecked minorUnits: Int64, currency: CurrencyCode) {
        self.minorUnits = minorUnits
        self.currency = currency
    }

    public var description: String { "\(minorUnits) \(currency.rawValue)" }
}

public enum MoneyError: Error, Equatable, Sendable {
    case currencyMismatch(CurrencyCode, CurrencyCode)
    case negativeAmount
    /// 金额加减超出 Int64 可表示范围。
    ///
    /// 为什么单独一个 case：溢出与"金额为负"是两回事——此前 add 溢出抛
    /// `negativeAmount`，调用方会把数据异常（出现 9.2e18 分的账）误当正常业务分支。
    case amountOverflow
}

// 币种相同才可加减；跨币种必须显式走 FX（Phase 3）。
public enum MoneyCalculator {
    public static func add(_ lhs: Money, _ rhs: Money) throws -> Money {
        guard lhs.currency == rhs.currency else {
            throw MoneyError.currencyMismatch(lhs.currency, rhs.currency)
        }
        let (sum, overflow) = lhs.minorUnits.addingReportingOverflow(rhs.minorUnits)
        if overflow { throw MoneyError.amountOverflow }
        return Money(unchecked: sum, currency: lhs.currency)
    }

    public static func subtract(_ lhs: Money, _ rhs: Money) throws -> Money {
        guard lhs.currency == rhs.currency else {
            throw MoneyError.currencyMismatch(lhs.currency, rhs.currency)
        }
        guard lhs.minorUnits >= rhs.minorUnits else { throw MoneyError.negativeAmount }
        return Money(unchecked: lhs.minorUnits - rhs.minorUnits, currency: lhs.currency)
    }

    /// 金额 × 系数（FX/折扣/税率），四舍五入到整数分。跨币种拒绝（显式 FX 才可换算）。
    public static func multiply(_ money: Money, by factor: Decimal) throws -> Money {
        var scaled = Decimal(money.minorUnits) * factor
        scaled = NSDecimalNumber(decimal: scaled).rounding(accordingToBehavior:
            NSDecimalNumberHandler(roundingMode: .plain, scale: 0, raiseOnExactness: false, raiseOnOverflow: false, raiseOnUnderflow: false, raiseOnDivideByZero: false)).decimalValue
        guard scaled >= 0, scaled <= Decimal(Int64.max) else { throw MoneyError.negativeAmount }
        return Money(unchecked: NSDecimalNumber(decimal: scaled).int64Value, currency: money.currency)
    }
}

// 余额/净额可以带符号（透支），与恒正的 Money 区分。
public struct SignedAmount: Hashable, Codable, Sendable, CustomStringConvertible {
    public let minorUnits: Int64
    public let currency: CurrencyCode

    public init(minorUnits: Int64, currency: CurrencyCode) {
        self.minorUnits = minorUnits
        self.currency = currency
    }

    public var description: String { "\(minorUnits) \(currency.rawValue)" }
}
