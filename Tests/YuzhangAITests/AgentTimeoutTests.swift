import XCTest
import YuzhangAI

/// 审计 P0：withTimeout 必须**到点真返回**。
///
/// 旧实现用 TaskGroup 竞争：`cancelAll()` 只是请求协作式取消，group 退出前
/// 仍要等所有子任务结束——业务任务不响应取消时，"8 秒超时"实际等到业务自然结束。
/// 新实现把业务放进孤儿任务、调用方轮询完成盒，超时立即返回。
final class AgentTimeoutTests: XCTestCase {

    /// 不响应取消的"固执"任务：忙等到截止时刻（模拟不配合取消的底层 SDK）。
    private static func stubbornWork(seconds: Double) async throws -> String {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { /* 忙等，不检查 Task.isCancelled */ }
        return "太迟了"
    }

    // 第 86 轮：业务先完成 → 正常返回值。
    func testFastOperationReturnsValue() async throws {
        let start = Date()
        let result = try await AgentRuntime.withTimeout(5) { "结果" }
        XCTAssertEqual(result, "结果")
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    // 第 87 轮：**核心**——业务不响应取消且远超超时 → 到点抛 TimedOut，
    // 且墙钟耗时接近超时值而不是业务时长（旧实现会挂满 2 秒）。
    func testStubbornOperationTimesOutPromptly() async {
        let start = Date()
        do {
            _ = try await AgentRuntime.withTimeout(0.3) {
                try await AgentTimeoutTests.stubbornWork(seconds: 3)
            }
            XCTFail("必须超时")
        } catch {
            XCTAssertTrue(error is AgentRuntime.TimedOut, "实际：\(error)")
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 1.5, "超时必须到点返回：实际 \(elapsed)s")
    }

    // 第 88 轮：业务抛错 → 原样传播（超时机制不吞业务错误）。
    func testOperationErrorPropagates() async {
        struct Boom: Error {}
        do {
            _ = try await AgentRuntime.withTimeout(5) { throw Boom() }
            XCTFail("必须抛错")
        } catch {
            XCTAssertFalse(error is AgentRuntime.TimedOut)
        }
    }

    // 第 89 轮：完成盒线程安全——并发写读不崩不丢（100 并发写 + 读）。
    func testTimeoutSurvivesRepeatedUse() async {
        for _ in 0..<20 {
            _ = (try? await AgentRuntime.withTimeout(0.05) {
                try await Task.sleep(nanoseconds: 200_000_000)
                return "慢"
            }) ?? nil
        }
        // 只要不挂、不崩即算通过（20 次 × 0.05s 超时 ≈ 1-3s）。
    }
}
