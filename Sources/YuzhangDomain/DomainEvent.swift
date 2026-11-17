import Foundation

// YuZhang 2.0 工程计划 §4.4：**事件与持久化任务队列**。
//
// 现状（S2–S5）：评估由"写入后立刻 refresh()"触发；进程一崩，这次评估就永远丢了，
// 下次启动没人知道"上次的账本变化还没被评估过"。这里补上**可持久化、可恢复、幂等**的事件队列：
// 账本变化 → 入队一个事件（同版本去重）→ 常驻运行时批量消费 → 处理完标记 done；
// 失败保留错误与尝试次数，下次启动/回前台继续（崩溃恢复）。
//
// 纪律（INV-03/INV-15/INV-02）：事件只触发**评估与提议**，处理逻辑不得直接写账本，
// 不得让模型产出财务真值；事件的 payload 只承载标识与原因，不承载金额事实。

public struct DomainEventID: Hashable, Sendable, Codable {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
}

public enum DomainEventKind: String, Sendable, Codable, CaseIterable {
    /// 账本数据发生变化（新增/修正/冲销/导入）。载荷带 ledgerVersion 供去重。
    case ledgerChanged
    /// 目标变化（新建/编辑/删除）。
    case goalChanged
    /// 预算变化。
    case budgetChanged
    /// 发现新的订阅候选（事件驱动主动性入口之一）。
    case subscriptionDetected
}

public enum DomainEventStatus: String, Sendable, Codable {
    case pending
    case processing
    case processed
    case failed
}

public struct DomainEvent: Hashable, Sendable, Codable, Identifiable {
    public let id: DomainEventID
    public let kind: DomainEventKind
    public let occurredAt: Date
    /// 幂等键：同一件事重复入队只保留一条（如 `ledger:42`）。
    public let dedupeKey: String
    /// 载荷（JSON 字符串；只放标识/原因，不放财务事实）。
    public let payloadJSON: String

    public init(
        id: DomainEventID = DomainEventID(), kind: DomainEventKind,
        occurredAt: Date, dedupeKey: String, payloadJSON: String = "{}"
    ) {
        self.id = id
        self.kind = kind
        self.occurredAt = occurredAt
        self.dedupeKey = dedupeKey
        self.payloadJSON = payloadJSON
    }
}

/// 队列里的一条：事件 + 处理状态（失败重试次数上限由运行时决定）。
public struct QueuedDomainEvent: Hashable, Sendable {
    public let event: DomainEvent
    public let status: DomainEventStatus
    public let attempts: Int
    public let lastError: String?

    public init(
        event: DomainEvent, status: DomainEventStatus,
        attempts: Int, lastError: String? = nil
    ) {
        self.event = event
        self.status = status
        self.attempts = attempts
        self.lastError = lastError
    }
}

/// 事件队列端口（Data 实现（迁移 032），Finance 的运行时消费）。
/// 放在 Domain：Data 只依赖 Domain（INV-20），不能依赖 Finance。
public protocol DomainEventQueueing: Sendable {
    /// 入队（同 dedupeKey 幂等）。返回是否新插入。
    func enqueueDomainEvent(_ event: DomainEvent) async throws -> Bool
    /// 取待处理事件（含未达重试上限的 failed），按 occurredAt 升序。
    func fetchPendingDomainEvents(limit: Int, maxAttempts: Int) async throws -> [QueuedDomainEvent]
    func markDomainEventProcessed(id: DomainEventID, at: Date) async throws
    func markDomainEventFailed(id: DomainEventID, error: String, at: Date) async throws
}

public enum DomainEventError: Error, Equatable, Sendable {
    case payloadTooLarge
    case invalidKind(String)
}
