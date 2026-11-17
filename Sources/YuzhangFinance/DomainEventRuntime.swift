import Foundation
import YuzhangDomain

// YuZhang 2.0 / S6：**常驻事件运行时的消费侧**（纯逻辑，存储无关）。
//
// 为什么不在 App 里直接 `refresh()`：进程一崩，这次评估就永远丢了。
// 事件先落库（Data 层实现队列），再由运行时**幂等消费**：
//   · 同一 dedupeKey 只入队一次（重复 publish 不产生第二条）；
//   · 处理成功 → processed；失败 → failed + 错误 + 尝试次数；
//   · 达到上限不再取（不无限重试同一坏事件），但保留记录可查。

public struct DomainEventDrainReport: Equatable, Sendable {
    public let processed: Int
    public let failed: Int
    public let lastError: String?

    public init(processed: Int, failed: Int, lastError: String? = nil) {
        self.processed = processed
        self.failed = failed
        self.lastError = lastError
    }

    public var handled: Int { processed + failed }
    public var isEmpty: Bool { handled == 0 }
}

public struct DomainEventRuntime: Sendable {
    public let maxAttempts: Int
    private let queue: any DomainEventQueueing

    public init(queue: any DomainEventQueueing, maxAttempts: Int = 3) {
        self.queue = queue
        self.maxAttempts = maxAttempts
    }

    /// 发布事件。同 dedupeKey 已存在 → 返回 false（幂等，不重复处理）。
    @discardableResult
    public func publish(_ event: DomainEvent) async throws -> Bool {
        try await queue.enqueueDomainEvent(event)
    }

    /// 消费本轮待处理事件。`handler` 抛错 → 记失败并继续处理下一条。
    ///
    /// - 最多取 `limit` 条/轮；取空即结束（避免"处理时又产生事件"导致死循环，
    ///   每轮上限保证有界）。
    public func drain(
        limit: Int = 20,
        handler: @Sendable (DomainEvent) async throws -> Void
    ) async -> DomainEventDrainReport {
        var processed = 0
        var failed = 0
        var lastError: String?
        var rounds = 0
        // 同一次 drain 里失败的事件**不立即重试**：重试属于"下一次启动/回前台"，
        // 否则一次 drain 会把重试预算烧光，而且失败会被计成多条（语义脏）。
        var attempted: Set<DomainEventID> = []
        while rounds < 10 {
            rounds += 1
            let fetched: [QueuedDomainEvent]
            do {
                fetched = try await queue.fetchPendingDomainEvents(
                    limit: limit, maxAttempts: maxAttempts
                )
            } catch {
                return DomainEventDrainReport(
                    processed: processed, failed: failed,
                    lastError: "读取事件队列失败：\(error.localizedDescription)"
                )
            }
            let pending = fetched.filter { !attempted.contains($0.event.id) }
            if pending.isEmpty { break }
            for item in pending {
                attempted.insert(item.event.id)
                do {
                    try await handler(item.event)
                    try await queue.markDomainEventProcessed(
                        id: item.event.id, at: item.event.occurredAt
                    )
                    processed += 1
                } catch {
                    let message = error.localizedDescription
                    lastError = message
                    try? await queue.markDomainEventFailed(
                        id: item.event.id, error: message, at: item.event.occurredAt
                    )
                    failed += 1
                }
            }
        }
        return DomainEventDrainReport(processed: processed, failed: failed, lastError: lastError)
    }
}
