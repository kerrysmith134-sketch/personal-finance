import XCTest
import YuzhangDomain
import YuzhangProduct

/// 第 66-70 轮：AI 运行记录的**可诊断化**。
///
/// v2/v3 占位符契约上线后出现一类新失败：模型写不好模板（裸数字/坏槽位）。
/// 用户只会体感"AI 时灵时不灵"（每次静默回落确定性文案），而「AI 运行记录」页
/// 此前只显示模型名 + 状态——既分不清契约版本，也看不见失败原因。
/// 这组测试钉住展示层的中文映射：机器枚举名不许漏给用户（项目既有教训）。
final class AIRunDiagnosticsTests: XCTestCase {

    private func run(
        status: AIRun.Status, error: String? = nil,
        promptVersion: String = "daily-insight-2"
    ) -> AIRun {
        AIRun(
            agent: "BackgroundInsight", model: "openai-compatible/agnes-3.0-flash",
            promptVersion: promptVersion, schemaVersion: "daily-insight-2",
            inputHash: "sha256:x", status: status, error: error,
            startedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
    }

    // 第 66 轮：成功 = 绿色"成功"；不漏英文枚举。
    func testCompletedStatusLabel() {
        let label = AIRunDiagnostics.statusLabel(run(status: .completed))
        XCTAssertEqual(label.text, "成功")
        XCTAssertFalse(label.text.contains("completed"))
    }

    // 第 67 轮：失败 + 带状态码的错误 → 中文原因（401=Key 问题、429=限流）。
    func testFailureReasonsAreChineseAndActionable() {
        let unauthorized = AIRunDiagnostics.failureReason(
            run(status: .failed, error: #"httpFailure(status: 401)"#)
        )
        XCTAssertTrue(unauthorized.contains("Key"), "401 要指向 Key：\(unauthorized)")
        XCTAssertFalse(unauthorized.contains("httpFailure"), "不许漏枚举名：\(unauthorized)")

        let rateLimited = AIRunDiagnostics.failureReason(
            run(status: .failed, error: #"httpFailure(status: 429)"#)
        )
        XCTAssertTrue(rateLimited.contains("限流") || rateLimited.contains("额度"), "429 要指向额度：\(rateLimited)")
    }

    // 第 68 轮：模板契约失败（模板裸数字/坏槽位）→ 指向"模型没写好模板"，
    // 这是 v2 特有的失败类，用户/开发者要能一眼与网络问题区分。
    func testTemplateContractFailureIsRecognized() {
        let rawDigit = AIRunDiagnostics.failureReason(
            run(status: .failed, error: "fabricatedNumber(¥38.21)")
        )
        XCTAssertTrue(rawDigit.contains("模板") || rawDigit.contains("格式"), "要指向模板问题：\(rawDigit)")

        let badSlot = AIRunDiagnostics.failureReason(
            run(status: .failed, error: #"unknownSlot("S9")"#)
        )
        XCTAssertTrue(badSlot.contains("模板") || badSlot.contains("槽位") || badSlot.contains("格式"),
                      "要指向槽位/格式问题：\(badSlot)")
    }

    // 第 69 轮：无 error 字段的其他失败（如网关不可用）→ 通用中文话术，不猜原因。
    func testGenericFailureWithoutError() {
        let reason = AIRunDiagnostics.failureReason(
            run(status: .failed, error: #"providerUnavailable"#)
        )
        XCTAssertFalse(reason.isEmpty)
        XCTAssertFalse(reason.contains("providerUnavailable"), "不许漏枚举名：\(reason)")
    }

    // 第 70 轮：契约版本徽章——v2/v3 模板契约与 v1 旧契约在列表里必须可区分
    // （排查"回落率"时第一眼就要知道这条跑的是哪代提示词）。
    func testPromptVersionBadge() {
        XCTAssertEqual(
            AIRunDiagnostics.contractBadge(promptVersion: "daily-insight-2"),
            "模板契约"
        )
        XCTAssertEqual(
            AIRunDiagnostics.contractBadge(promptVersion: "action-proposal-3"),
            "模板契约"
        )
        XCTAssertEqual(
            AIRunDiagnostics.contractBadge(promptVersion: "agent-answer-v2"),
            "模板契约"
        )
        XCTAssertEqual(
            AIRunDiagnostics.contractBadge(promptVersion: "explain-v1"),
            "旧契约"
        )
        XCTAssertEqual(
            AIRunDiagnostics.contractBadge(promptVersion: "smart-categorize-1"),
            "", // 分类走选择题+逐字防火墙，不是模板契约——不给徽章，避免暗示它有回落路径
            "分类器不属于模板契约家族"
        )
    }
}
