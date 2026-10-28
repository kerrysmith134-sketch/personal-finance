import XCTest
@testable import YuzhangProduct

/// Ask 证据面板的展示规则：长输出要截断、换行要合并，空参数不显示。
final class AgentToolDetailTests: XCTestCase {
    func testPreviewCollapsesNewlinesAndTruncates() {
        let long = String(repeating: "x", count: 300)
        let detail = AgentToolDetail(tool: "safe_to_spend", resultJSON: "{\n  \"a\":1\n}\n" + long)
        let preview = detail.resultPreview(limit: 50)
        XCTAssertFalse(preview.contains("\n"), "预览必须是单行")
        XCTAssertEqual(preview.count, 51, "截断后 = limit + 省略号")
        XCTAssertTrue(preview.hasSuffix("…"))
    }

    func testShortResultIsNotTruncated() {
        let detail = AgentToolDetail(tool: "get_budgets", resultJSON: "{\"a\":1}")
        XCTAssertEqual(detail.resultPreview(), "{\"a\":1}")
    }

    func testHasArguments() {
        XCTAssertFalse(AgentToolDetail(tool: "t", argumentsJSON: "{}", resultJSON: "").hasArguments)
        XCTAssertFalse(AgentToolDetail(tool: "t", argumentsJSON: "  ", resultJSON: "").hasArguments)
        XCTAssertTrue(AgentToolDetail(tool: "t", argumentsJSON: "{\"month\":\"10\"}", resultJSON: "").hasArguments)
    }
}
