import XCTest
import YuzhangDomain
import YuzhangProduct

/// 第 71-73 轮：占位符契约的**回落率观测**（备忘录第 9 项的姊妹项）。
///
/// v2/v3 上线后最大的不可观测风险：模型写不好模板 → 静默退回本地结果。
/// 用户体感"AI 时灵时不灵"，而我们在「AI 运行记录」页没有任何汇总。
/// 这里把"近 N 条模板契约调用里，几条失败、几条是模板原因"算成一行可展示的摘要。
final class TemplateContractStatsTests: XCTestCase {

    private func run(
        _ promptVersion: String, status: AIRun.Status, error: String? = nil,
        startedAt: Date
    ) -> AIRun {
        AIRun(
            agent: "Test", model: "m", promptVersion: promptVersion, schemaVersion: "s",
            inputHash: "x", status: status, error: error, startedAt: startedAt
        )
    }

    // 第 71 轮：只统计模板契约家族（分类器走逐字防火墙，混进来只会污染读数）。
    func testOnlyCountsTemplateContractRuns() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let runs = [
            run("daily-insight-2", status: .completed, startedAt: now),
            run("smart-categorize-1", status: .failed, error: "httpFailure(status: 429)", startedAt: now),
            run("action-proposal-3", status: .failed, error: "fabricatedNumber(x)", startedAt: now),
        ]
        let stats = AIRunDiagnostics.templateContractStats(in: runs, now: now, windowDays: 7)
        XCTAssertEqual(stats.total, 2, "分类器的失败不算模板契约的账")
        XCTAssertEqual(stats.failed, 1)
    }

    // 第 72 轮：7 天窗口之外的调用不计入（老数据不该让今天的回落率失真）。
    func testWindowFiltersOldRuns() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let runs = [
            run("daily-insight-2", status: .completed, startedAt: now.addingTimeInterval(-8 * 86_400)),
            run("daily-insight-2", status: .failed, error: "unknownSlot(x)", startedAt: now),
        ]
        let stats = AIRunDiagnostics.templateContractStats(in: runs, now: now, windowDays: 7)
        XCTAssertEqual(stats.total, 1)
        XCTAssertEqual(stats.failed, 1)
    }

    // 第 73 轮：摘要文案——无数据不说"0% 成功"（那是在没有样本时假装有结论）；
    // 有失败时给出人话占比；全部成功时明确说"全部成功"。
    func testSummaryCopy() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        XCTAssertNil(
            AIRunDiagnostics.templateContractStats(in: [], now: now, windowDays: 7).summary,
            "空数据不给结论行"
        )
        let allGood = AIRunDiagnostics.templateContractStats(in: [
            run("daily-insight-2", status: .completed, startedAt: now),
            run("daily-insight-2", status: .completed, startedAt: now),
        ], now: now, windowDays: 7)
        XCTAssertTrue(allGood.summary?.contains("全部成功") == true, allGood.summary ?? "无摘要")

        let withFailure = AIRunDiagnostics.templateContractStats(in: [
            run("daily-insight-2", status: .completed, startedAt: now),
            run("action-proposal-3", status: .failed, error: "fabricatedNumber(x)", startedAt: now),
            run("action-proposal-3", status: .failed, error: "fabricatedNumber(x)", startedAt: now),
        ], now: now, windowDays: 7)
        XCTAssertTrue(withFailure.summary?.contains("2") == true, "失败次数要说清：\(withFailure.summary ?? "")")
    }
}
