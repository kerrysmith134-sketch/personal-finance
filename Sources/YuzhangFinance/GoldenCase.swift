import Foundation
import YuzhangDomain

// Golden Case 体系（docs/06 §2）：统一 JSON 格式 + 统一 Runner，一次可跑几千条。
// LLM 一律 Mock —— 模型随机性绝不进入测试不确定性（docs/06 §1）。

public struct GoldenExpected: Decodable, Sendable {
    public let type: TransactionType?
    public let amountMinor: Int64?
    public let currency: String?
    public let merchant: String?
    public let category: String?
    public let accountHint: String?
    public let dateExpression: String?
    public let noteContains: String?
    public let minConfidence: Double?
    public let needsCloud: Bool?
}

public struct GoldenCase: Decodable, Sendable {
    public let id: String
    public let input: String
    /// 语义参考时间（ISO8601）—— 时间可 Replay（INV-17）。
    public let referenceDate: String
    public let expected: GoldenExpected
}

public struct GoldenCaseResult: Sendable {
    public let caseID: String
    public let failures: [String]

    public var passed: Bool { failures.isEmpty }
}

/// NL 记账 Golden Runner：解析 + 确定性解析链，与期望值逐字段比对。
public enum NLGoldenRunner {
    public static func decode(_ data: Data) throws -> [GoldenCase] {
        let decoder = JSONDecoder()
        return try decoder.decode([GoldenCase].self, from: data)
    }

    public static func run(
        _ golden: GoldenCase,
        reference: Date,
        timeZone: TimeZone = TimeZone(identifier: "Asia/Shanghai")!
    ) -> GoldenCaseResult {
        let parsed = ChineseRuleParser.parse(golden.input)
        let extraction = parsed.extraction
        var failures: [String] = []

        func expect<T: Equatable>(_ field: String, _ actual: T?, _ expected: T?) {
            guard let expected else { return }
            if actual != expected {
                failures.append("[\(golden.id)] \(field): expected \(String(describing: expected)), got \(String(describing: actual))")
            }
        }

        expect("type", extraction.type, golden.expected.type)

        if let expectedMinor = golden.expected.amountMinor {
            let actualMinor = extraction.amount?.minorUnits
            if actualMinor != expectedMinor {
                failures.append("[\(golden.id)] amountMinor: expected \(expectedMinor), got \(actualMinor.map(String.init) ?? "nil")")
            }
        }
        if let expectedCurrency = golden.expected.currency {
            expect("currency", extraction.amount?.currency?.rawValue, expectedCurrency)
        }

        expect("merchant", extraction.merchant, golden.expected.merchant)
        expect("category", extraction.category, golden.expected.category)
        expect("accountHint", extraction.accountHint, golden.expected.accountHint)
        expect("dateExpression", extraction.dateExpression, golden.expected.dateExpression)

        if let noteContains = golden.expected.noteContains {
            if let note = extraction.note, !note.contains(noteContains) {
                failures.append("[\(golden.id)] note: expected to contain \(noteContains), got \(note)")
            } else if extraction.note == nil {
                failures.append("[\(golden.id)] note: expected to contain \(noteContains), got nil")
            }
        }
        if let minConfidence = golden.expected.minConfidence,
           extraction.confidence.value < minConfidence {
            failures.append("[\(golden.id)] confidence: expected ≥\(minConfidence), got \(extraction.confidence.value)")
        }
        if let needsCloud = golden.expected.needsCloud,
           parsed.needsCloudCompletion != needsCloud {
            failures.append("[\(golden.id)] needsCloud: expected \(needsCloud), got \(parsed.needsCloudCompletion)")
        }

        // 时间解析必须成功（有时间词时）
        if golden.expected.dateExpression != nil {
            if DateResolver.resolve(expression: extraction.dateExpression, reference: reference, timeZone: timeZone) == nil {
                failures.append("[\(golden.id)] date: failed to resolve \(extraction.dateExpression ?? "nil")")
            }
        }

        return GoldenCaseResult(caseID: golden.id, failures: failures)
    }
}
