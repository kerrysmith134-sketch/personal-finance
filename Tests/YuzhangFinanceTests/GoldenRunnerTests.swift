import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// Golden Case 统一 Runner（docs/06 §2）：
/// 当前 33 条；配额目标 NL 记账 300–500 条（Phase 2 完成前）。
/// 失败时输出每条 case 的具体差异，一次跑完全部。
final class GoldenRunnerTests: XCTestCase {
    private var cases: [GoldenCase] = []

    override func setUpWithError() throws {
        let bundle = Bundle.module
        let url = try XCTUnwrap(bundle.url(forResource: "nl_record", withExtension: "json", subdirectory: "GoldenCases"))
        let data = try Data(contentsOf: url)
        cases = try NLGoldenRunner.decode(data)
        XCTAssertGreaterThanOrEqual(cases.count, 30, "Golden 用例不应减少（配额管理）")
    }

    func testAllGoldenCases() throws {
        let timeZone = TimeZone(identifier: "Asia/Shanghai")!
        var allFailures: [String] = []
        for golden in cases {
            let reference = try XCTUnwrap(
                ISO8601DateFormatter().date(from: golden.referenceDate),
                "\(golden.id) referenceDate 格式错误"
            )
            let result = NLGoldenRunner.run(golden, reference: reference, timeZone: timeZone)
            allFailures.append(contentsOf: result.failures)
        }
        XCTAssertTrue(allFailures.isEmpty, "\(allFailures.count) 条 Golden Case 失败:\n" + allFailures.joined(separator: "\n"))
    }

    /// 解析必须确定性：同输入同参考时间，两次结果一致（INV-17）。
    func testParsingIsDeterministic() {
        let inputs = cases.map(\.input)
        let reference = Date(timeIntervalSince1970: 1_760_000_000)
        for input in inputs {
            let first = ChineseRuleParser.parse(input)
            let second = ChineseRuleParser.parse(input)
            XCTAssertEqual(first.extraction, second.extraction, "非确定性解析: \(input)")
        }
    }
}
