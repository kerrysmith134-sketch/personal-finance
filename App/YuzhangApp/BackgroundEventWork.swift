import Foundation
import YuzhangDomain
import YuzhangFinance
import YuzhangData
import YuzhangShared

// B3（docs/40）：后台任务也要排空事件队列。
//
// 为什么必须做：事件队列的价值是"崩溃/杀进程后不丢评估"。如果只有前台 refresh 排空，
// 用户长期不打开 App 时，pending 事件会一直堆着、订阅验证也不会推进。
//
// 边界（诚实）：后台只能做**确定性、不依赖 UI 状态**的那部分——
// 订阅取消状态重算 + 过期信封清理；候选提议仍由前台 refresh 生成（需要完整体验上下文）。
enum BackgroundEventWork {
    /// 排空待处理事件；返回报告（失败保留在队列里，下次启动/后台继续）。
    @discardableResult
    static func drain(
        store: LedgerStore, now: Date
    ) async -> DomainEventDrainReport {
        let runtime = DomainEventRuntime(queue: store)
        var registry = DomainEventHandlerRegistry()
        registry.register(for: [.ledgerChanged, .subscriptionDetected]) { _ in
            try await Self.refreshSubscriptionVerifications(store: store, now: now)
            try await store.expireStaleActionEnvelopes(olderThan: 86_400, now: now)
        }
        return await runtime.drain(handler: registry.makeDrainHandler())
    }

    /// 与 AppModel.refreshSubscriptionVerifications 同一口径（Finance 的共用实现）。
    static func refreshSubscriptionVerifications(
        store: LedgerStore, now: Date
    ) async throws {
        let records = try await store.fetchSubscriptionCancellations()
        guard !records.isEmpty else { return }
        let snapshot = try await store.readLedgerSnapshot()
        let refresh = SubscriptionVerificationRefresh.run(
            records: records, transactions: snapshot.transactions, now: now
        )
        for updated in refresh.updatedRecords {
            try await store.updateSubscriptionCancellation(updated)
        }
    }
}
