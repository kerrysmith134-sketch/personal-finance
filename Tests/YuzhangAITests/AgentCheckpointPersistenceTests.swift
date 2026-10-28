import XCTest
import Foundation
@testable import YuzhangAI

/// P1-4：Agent 检查点必须有**持久化语义**。
///
/// 断点的全部意义是"进程被杀之后还能接着跑"。内存实现在进程死的那一刻把断点一起带走，
/// 于是"恢复"永远是从零开始——看起来很健壮，实际一条都没恢复过。
final class AgentCheckpointPersistenceTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-checkpoints-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func checkpoint(question: String = "这个月还能花多少") -> AgentCheckpoint {
        AgentCheckpoint(
            question: question,
            phase: .toolExecution,
            executedCalls: [ToolCall(tool: "safe_to_spend")]
        )
    }

    /// 进程重启（新实例、同目录）→ 断点还在。
    func testCheckpointSurvivesProcessRestart() async {
        let first = FileAgentCheckpointStore(directory: directory)
        await first.save(checkpoint(), forKey: "ask-1")

        // 模拟重启：全新实例读同一个目录
        let second = FileAgentCheckpointStore(directory: directory)
        let loaded = await second.load(forKey: "ask-1")
        XCTAssertEqual(loaded?.question, "这个月还能花多少")
        XCTAssertEqual(loaded?.phase, .toolExecution)
        XCTAssertEqual(loaded?.executedCalls.count, 1)
    }

    func testClearRemovesCheckpoint() async {
        let store = FileAgentCheckpointStore(directory: directory)
        await store.save(checkpoint(), forKey: "ask-2")
        await store.clear(forKey: "ask-2")
        let loaded = await store.load(forKey: "ask-2")
        XCTAssertNil(loaded)
    }

    /// 损坏文件 → 当作没有断点（不抛错、不反复重试同一个坏文件）。
    func testCorruptCheckpointIsTreatedAsAbsent() async throws {
        let store = FileAgentCheckpointStore(directory: directory)
        await store.save(checkpoint(), forKey: "ask-3")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let target = try XCTUnwrap(files.first { $0.pathExtension == "json" })
        try Data("{half written".utf8).write(to: target)

        let loaded = await store.load(forKey: "ask-3")
        XCTAssertNil(loaded)
        // 坏文件被清掉，不会一直留在目录里
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    /// 过期断点不能被恢复：它描述的是已过时的进度。
    func testExpiredCheckpointIsNotRestored() async {
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let writer = FileAgentCheckpointStore(directory: directory, ttlSeconds: 600, now: { t0 })
        await writer.save(checkpoint(), forKey: "ask-4")

        let later = FileAgentCheckpointStore(
            directory: directory, ttlSeconds: 600, now: { t0.addingTimeInterval(700) }
        )
        let loaded = await later.load(forKey: "ask-4")
        XCTAssertNil(loaded, "过期断点必须失效")

        later.purgeExpired()
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(files.filter { $0.pathExtension == "json" }.isEmpty)
    }

    /// 不同 key 互不干扰（同一问题在两次不同时间的问答里不能互相污染）。
    func testDifferentKeysAreIsolated() async {
        let store = FileAgentCheckpointStore(directory: directory)
        await store.save(checkpoint(question: "A"), forKey: "ask-a")
        await store.save(checkpoint(question: "B"), forKey: "ask-b")
        let a = await store.load(forKey: "ask-a")
        let b = await store.load(forKey: "ask-b")
        XCTAssertEqual(a?.question, "A")
        XCTAssertEqual(b?.question, "B")
    }
}

/// 隐私：清空本地数据时，问答断点（现在含工具输出金额）必须一并清掉。
final class AgentCheckpointClearAllTests: XCTestCase {
    func testClearAllRemovesEveryCheckpoint() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-cp-clear-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = FileAgentCheckpointStore(directory: directory)
        for key in ["a", "b", "c"] {
            await store.save(AgentCheckpoint(
                question: "q-\(key)", phase: .toolExecution, executedCalls: [],
                toolResults: [ToolResult(call: ToolCall(tool: "get_cashflow"), output: "{\"m\":1}", isError: false)]
            ), forKey: key)
        }
        let removed = store.clearAll()
        XCTAssertEqual(removed, 3)
        for key in ["a", "b", "c"] {
            let loaded = await store.load(forKey: key)
            XCTAssertNil(loaded, "清空后不应再读到断点（其中含金额）")
        }
        XCTAssertEqual(store.clearAll(), 0, "重复清空不报错、返回 0")
    }
}
