import Foundation
import YuzhangDomain
import YuzhangShared

// S1 执行器（PRD v3 / docs/37 §四）：把"代理动作"变成**确定性、可验证、可撤销**的代码。
//
// 四段分离（推荐配 docs/36 §2.1 阅读）：
//   propose（上层建信封）→ authorize（授权门）→ **execute**（本文件的执行器）
//   → **verify**（读回校验）→ verified/failed；verified 可 **undo**。
//
// 纪律：
// - LLM 不参与这里（INV-02/03）：payload 是确定性构建器产出的结构；
// - 执行必须幂等（同一信封重复执行结果相同），且失败不留半成品；
// - undo 用**执行前快照**恢复，并再 verify 一次（INV-22）。
// - S1 三个动作都不动真钱（ActionCapability.movesMoney == false）。

/// 执行阶段的结论。`executed` 只代表"动作已发生"，**不代表已完成**（Execution ≠ Completion）；
/// 只有 `verify` 才能给出 `verified`。
public enum ActionExecutionStatus: String, Sendable, Equatable {
    case executed
    case verified
    case failed
}

public struct ActionExecutionOutcome: Sendable, Equatable {
    public let status: ActionExecutionStatus
    public let detail: String
    /// 撤销所需的反向数据（execute 成功时给出；由上层写入信封）。
    public let undoJSON: String?
    public let failureReason: String?

    public init(status: ActionExecutionStatus, detail: String, undoJSON: String?, failureReason: String?) {
        self.status = status
        self.detail = detail
        self.undoJSON = undoJSON
        self.failureReason = failureReason
    }

    public static func executed(detail: String, undoJSON: String) -> ActionExecutionOutcome {
        ActionExecutionOutcome(status: .executed, detail: detail, undoJSON: undoJSON, failureReason: nil)
    }

    public static func verified(detail: String) -> ActionExecutionOutcome {
        ActionExecutionOutcome(status: .verified, detail: detail, undoJSON: nil, failureReason: nil)
    }

    public static func failed(reason: String) -> ActionExecutionOutcome {
        ActionExecutionOutcome(status: .failed, detail: "", undoJSON: nil, failureReason: reason)
    }
}

public enum ActionExecutionError: Error, Equatable, Sendable {
    /// 载荷不是约定的结构（缺字段/非法 id/非法 JSON）。
    case invalidPayload(String)
    /// 执行前置条件不满足（目标对象不存在/币种不符等）——**执行前**失败，不能留半成品。
    case preconditionFailed(String)
    /// undo 时缺少恢复数据（信封里没存）→ 不能假装撤销成功。
    case missingUndoData(String)
    /// 撤销前置检查：目标在执行后被用户改过 → 撤销会覆盖用户的修改，**拒绝**（账本一字不改）。
    case undoConflict(String)
}

public protocol ActionExecuting: Sendable {
    var capability: ActionCapability { get }
    /// 执行（幂等）。成功返回 `executed` + undoJSON；失败抛错或返回 failed。
    func execute(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome
    /// 读回校验：执行是否真的生效（不是"函数返回了"）。
    func verify(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome
    /// 撤销：用 undoJSON 恢复执行前状态，并读回确认。
    func undo(undoJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome
    /// 撤销前置检查（审计 D）：当前状态是否仍是"执行后"的样子——用户之后改过就拒绝，
    /// 否则撤销会把用户的修改静默覆盖掉。默认不检查（测试替身/无"可编辑面"的执行器）。
    /// 必须是协议**要求**而不是只放在扩展里：`any ActionExecuting` 上静态派发会绕过具体实现。
    func checkUndoPreconditions(undoJSON: String, envelopeID: ActionEnvelopeID) async throws
}

extension ActionExecuting {
    public func checkUndoPreconditions(undoJSON: String, envelopeID: ActionEnvelopeID) async throws {}
}

/// 能力 → 执行器。缺执行器时必须**明确失败**（未知能力不能静默当成功）。
public struct ActionExecutorRegistry: Sendable {
    private let byCapability: [ActionCapability: any ActionExecuting]

    public init(executors: [any ActionExecuting]) {
        var map: [ActionCapability: any ActionExecuting] = [:]
        for executor in executors { map[executor.capability] = executor }
        byCapability = map
    }

    public func executor(for capability: ActionCapability) -> (any ActionExecuting)? {
        byCapability[capability]
    }
}

// MARK: - 工具

private func decodePayload<T: Decodable>(_ type: T.Type, from json: String) throws -> T {
    guard let data = json.data(using: .utf8) else {
        throw ActionExecutionError.invalidPayload("载荷不是 UTF-8")
    }
    do {
        return try JSONDecoder().decode(T.self, from: data)
    } catch {
        // 诊断信息进错误串：排查时知道缺哪个字段，而不是只有"不符合约定"。
        throw ActionExecutionError.invalidPayload("载荷结构不符合约定（\(error)）")
    }
}

private func encodeJSON<T: Encodable>(_ value: T) throws -> String {
    let data = try JSONEncoder().encode(value)
    guard let text = String(data: data, encoding: .utf8) else {
        throw ActionExecutionError.invalidPayload("撤销数据编码失败")
    }
    return text
}

private func parseUUID(_ text: String) throws -> UUID {
    guard let uuid = UUID(uuidString: text) else {
        throw ActionExecutionError.invalidPayload("id 不是合法 UUID")
    }
    return uuid
}

// MARK: - 1. 改预算（budgetAdjust）

public struct BudgetAdjustExecutor: ActionExecuting {
    public let capability: ActionCapability = .budgetAdjust
    private let budgets: any BudgetDirectory
    private let categories: any CategoryDirectory

    public init(budgets: any BudgetDirectory, categories: any CategoryDirectory) {
        self.budgets = budgets
        self.categories = categories
    }

    private struct Payload: Decodable {
        let categoryID: String
        let monthlyMinor: Int64
    }

    private struct UndoData: Codable {
        let categoryID: String
        let previousMonthlyMinor: Int64?
        /// 执行后快照（撤销前置检查用）：撤销只在这一个值还在原样时才动手。
        /// 旧数据没有这个字段（nil）→ 无法比对 → 照旧撤销。
        var appliedMonthlyMinor: Int64? = nil
    }

    public func execute(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        let payload = try decodePayload(Payload.self, from: payloadJSON)
        let categoryID = CategoryID(try parseUUID(payload.categoryID))
        // 执行前校验目标分类存在（不存在 = 提议层数据错误；写一条看不见的预算等于制造幽灵数据）
        let allCategories = try await categories.fetchCategories()
        guard allCategories.contains(where: { $0.id == categoryID }) else {
            throw ActionExecutionError.preconditionFailed("目标分类不存在")
        }
        let existing = try await budgets.fetchCategoryBudgets()
        return try await applyAndRecord(categoryID: categoryID, monthlyMinor: payload.monthlyMinor, existing: existing)
    }

    private func applyAndRecord(
        categoryID: CategoryID, monthlyMinor: Int64, existing: [CategoryBudget]
    ) async throws -> ActionExecutionOutcome {
        let previous = existing.first { $0.categoryID == categoryID }?.monthlyMinor
        try await budgets.setCategoryBudget(categoryID: categoryID, monthlyMinor: monthlyMinor)
        let undo = try encodeJSON(UndoData(
            categoryID: categoryID.rawValue.uuidString, previousMonthlyMinor: previous,
            appliedMonthlyMinor: monthlyMinor
        ))
        return .executed(detail: "预算已写入：目标 \(monthlyMinor) 分", undoJSON: undo)
    }

    public func verify(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        let payload = try decodePayload(Payload.self, from: payloadJSON)
        let categoryID = CategoryID(try parseUUID(payload.categoryID))
        let budgets = try await budgets.fetchCategoryBudgets()
        guard let current = budgets.first(where: { $0.categoryID == categoryID })?.monthlyMinor,
              current == payload.monthlyMinor else {
            return .failed(reason: "读回校验不一致：预算不是目标值")
        }
        return .verified(detail: "预算读回一致（\(current) 分）")
    }

    public func checkUndoPreconditions(undoJSON: String, envelopeID: ActionEnvelopeID) async throws {
        let undo = try decodePayload(UndoData.self, from: undoJSON)
        guard let applied = undo.appliedMonthlyMinor else { return }
        let categoryID = CategoryID(try parseUUID(undo.categoryID))
        let current = try await budgets.fetchCategoryBudgets().first { $0.categoryID == categoryID }?.monthlyMinor
        guard current == applied else {
            throw ActionExecutionError.undoConflict(
                "「预算」在代理执行后被改过（当前 \(current.map { "\($0)" } ?? "未设置") 分），撤销会覆盖你的修改"
            )
        }
    }

    public func undo(undoJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        let undo = try decodePayload(UndoData.self, from: undoJSON)
        let categoryID = CategoryID(try parseUUID(undo.categoryID))
        try await budgets.setCategoryBudget(categoryID: categoryID, monthlyMinor: undo.previousMonthlyMinor)
        let budgets = try await budgets.fetchCategoryBudgets()
        let current = budgets.first { $0.categoryID == categoryID }?.monthlyMinor
        guard current == undo.previousMonthlyMinor else {
            return .failed(reason: "撤销后读回不一致：预算没有恢复到执行前的值")
        }
        return .verified(detail: "预算已恢复到执行前")
    }
}

// MARK: - 2. 批量改分类（categorizeBatch）

public struct BatchCategorizeExecutor: ActionExecuting {
    public let capability: ActionCapability = .categorizeBatch
    private let ledger: any LedgerPort
    private let metadata: any TransactionMetadataUpdating

    public init(ledger: any LedgerPort, metadata: any TransactionMetadataUpdating) {
        self.ledger = ledger
        self.metadata = metadata
    }

    private struct Payload: Decodable {
        let transactionIDs: [String]
        let categoryID: String
    }

    private struct UndoEntry: Codable {
        let transactionID: String
        let previousCategoryID: String?
        /// 执行后快照：这笔被改成了哪个分类（撤销前置检查用；旧数据为 nil）。
        var appliedCategoryID: String? = nil
    }

    private struct UndoData: Codable {
        let entries: [UndoEntry]
    }

    public func execute(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        let payload = try decodePayload(Payload.self, from: payloadJSON)
        guard !payload.transactionIDs.isEmpty else {
            throw ActionExecutionError.invalidPayload("批量改分类必须至少包含一笔")
        }
        let targetCategory = CategoryID(try parseUUID(payload.categoryID))
        // 先把所有交易读出来：任何一笔不存在 → **一笔都不改**（不能改一半）
        var resolved: [(Transaction, CategoryID?)] = []
        for idText in payload.transactionIDs {
            let id = TransactionID(try parseUUID(idText))
            guard let transaction = try await ledger.fetchTransaction(id) else {
                throw ActionExecutionError.preconditionFailed("有交易不存在：\(idText)")
            }
            guard transaction.financialStatus == .active else {
                throw ActionExecutionError.preconditionFailed("有交易已作废/删除，不能改分类")
            }
            resolved.append((transaction, transaction.categoryID))
        }
        // **审计 P0（原子性）**：单次批量端口调用（真实存储 = 单事务，全生效或全不动）。
        // 旧实现逐条调单条接口、失败后逐笔回滚——回滚传 note:nil 会**清空备注**，
        // 且回滚失败被 try? 吞掉（半成功 + 丢监督信号，双输）。
        // note 显式携带原值（nil = 清空，不是"不改"——端口契约写明）。
        let updates = resolved.map { transaction, _ in
            TransactionMetadataUpdate(
                id: transaction.id, categoryID: targetCategory, note: transaction.note
            )
        }
        try await metadata.updateTransactionMetadataBatch(updates)
        let entries: [UndoEntry] = resolved.map { transaction, previous in
            UndoEntry(
                transactionID: transaction.id.rawValue.uuidString,
                previousCategoryID: previous?.rawValue.uuidString,
                appliedCategoryID: targetCategory.rawValue.uuidString
            )
        }
        let undo = try encodeJSON(UndoData(entries: entries))
        return .executed(detail: "已改 \(entries.count) 笔的分类", undoJSON: undo)
    }

    public func verify(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        let payload = try decodePayload(Payload.self, from: payloadJSON)
        let targetCategory = CategoryID(try parseUUID(payload.categoryID))
        var mismatched = 0
        for idText in payload.transactionIDs {
            let id = TransactionID(try parseUUID(idText))
            let current = try await ledger.fetchTransaction(id)
            if current?.categoryID != targetCategory { mismatched += 1 }
        }
        guard mismatched == 0 else {
            return .failed(reason: "读回校验不一致：\(mismatched) 笔分类没生效")
        }
        return .verified(detail: "\(payload.transactionIDs.count) 笔分类读回一致")
    }

    /// 任一笔在执行后被改过分类 → 整体拒绝（撤销是原子的：要么全恢复，要么全不动）。
    public func checkUndoPreconditions(undoJSON: String, envelopeID: ActionEnvelopeID) async throws {
        let undo = try decodePayload(UndoData.self, from: undoJSON)
        var conflicts: [String] = []
        for entry in undo.entries {
            guard let appliedText = entry.appliedCategoryID else { continue }   // 旧数据：无法比对
            let id = TransactionID(try parseUUID(entry.transactionID))
            let applied = CategoryID(try parseUUID(appliedText))
            guard let transaction = try await ledger.fetchTransaction(id) else { continue }   // 已删除：没有可覆盖的
            if transaction.categoryID != applied { conflicts.append(entry.transactionID) }
        }
        guard conflicts.isEmpty else {
            let shown = conflicts.prefix(3).joined(separator: "、")
            throw ActionExecutionError.undoConflict(
                "有 \(conflicts.count) 笔交易在代理执行后被改过分类（\(shown)\(conflicts.count > 3 ? "…" : "")），撤销会覆盖你的修改"
            )
        }
    }

    public func undo(undoJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        let undo = try decodePayload(UndoData.self, from: undoJSON)
        guard !undo.entries.isEmpty else {
            throw ActionExecutionError.missingUndoData("撤销数据为空")
        }
        // **原子撤销**：与执行同口径，单次批量端口（单事务）。此前逐笔写——中途失败会留半恢复。
        // note 显式携带原值（nil = 清空，不是"不改"）。
        var updates: [TransactionMetadataUpdate] = []
        for entry in undo.entries {
            let id = TransactionID(try parseUUID(entry.transactionID))
            guard let transaction = try await ledger.fetchTransaction(id) else {
                throw ActionExecutionError.preconditionFailed("撤销时交易不存在：\(entry.transactionID)")
            }
            let previous = entry.previousCategoryID.flatMap { UUID(uuidString: $0) }.map(CategoryID.init)
            updates.append(TransactionMetadataUpdate(id: id, categoryID: previous, note: transaction.note))
        }
        try await metadata.updateTransactionMetadataBatch(updates)
        var mismatched = 0
        for entry in undo.entries {
            let id = TransactionID(try parseUUID(entry.transactionID))
            let previous = entry.previousCategoryID.flatMap { UUID(uuidString: $0) }.map(CategoryID.init)
            let current = try await ledger.fetchTransaction(id)
            if current?.categoryID != previous { mismatched += 1 }
        }
        guard mismatched == 0 else {
            return .failed(reason: "撤销后读回不一致：\(mismatched) 笔没恢复")
        }
        return .verified(detail: "\(undo.entries.count) 笔分类已恢复")
    }
}

// MARK: - 3. 建目标（goalCreate）

public struct GoalCreateExecutor: ActionExecuting {
    public let capability: ActionCapability = .goalCreate
    private let goals: any GoalsPort
    private let deleting: any GoalDeleting
    /// 时间走注入（Domain/Finance 纪律：业务代码不裸调 `Date()`，时间必须可 Replay / 可测）。
    private let clock: any YuzhangClock

    public init(
        goals: any GoalsPort, deleting: any GoalDeleting,
        clock: any YuzhangClock = SystemClock()
    ) {
        self.goals = goals
        self.deleting = deleting
        self.clock = clock
    }

    private struct Payload: Decodable {
        let name: String
        let targetMinor: Int64
        let currency: String
    }

    private struct UndoData: Codable {
        let goalID: String
        /// 执行后快照（撤销前置检查用；旧数据为 nil → 不比对）。
        var name: String? = nil
        var targetMinor: Int64? = nil
    }

    public func execute(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        let payload = try decodePayload(Payload.self, from: payloadJSON)
        let trimmed = payload.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ActionExecutionError.invalidPayload("目标名不能为空")
        }
        guard payload.targetMinor > 0 else {
            throw ActionExecutionError.invalidPayload("目标金额必须为正")
        }
        guard let currency = CurrencyCode(rawValue: payload.currency) else {
            throw ActionExecutionError.invalidPayload("币种非法")
        }
        let goal = try await goals.createGoal(GoalDefinition(
            name: trimmed, targetMinor: payload.targetMinor, currency: currency,
            deadline: nil, createdAt: clock.now()
        ))
        let undo = try encodeJSON(UndoData(
            goalID: goal.id.rawValue.uuidString, name: goal.name, targetMinor: goal.targetMinor
        ))
        return .executed(detail: "已创建目标「\(trimmed)」", undoJSON: undo)
    }

    public func verify(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        let payload = try decodePayload(Payload.self, from: payloadJSON)
        let all = try await goals.fetchGoals()
        guard all.contains(where: { $0.name == payload.name.trimmingCharacters(in: .whitespacesAndNewlines)
            && $0.targetMinor == payload.targetMinor }) else {
            return .failed(reason: "读回校验不一致：没找到目标")
        }
        return .verified(detail: "目标读回一致")
    }

    /// 撤销 = 删除目标。用户后来改过名字/金额 → 这个目标已经是"用户的"了，不能删。
    public func checkUndoPreconditions(undoJSON: String, envelopeID: ActionEnvelopeID) async throws {
        let undo = try decodePayload(UndoData.self, from: undoJSON)
        guard let snapName = undo.name, let snapTarget = undo.targetMinor else { return }   // 旧数据
        let goalID = GoalID(try parseUUID(undo.goalID))
        guard let current = try await goals.findGoal(id: goalID) else { return }             // 已不存在：没有可覆盖的
        guard current.name == snapName && current.targetMinor == snapTarget else {
            throw ActionExecutionError.undoConflict(
                "目标「\(current.name)」在代理创建后被改过（金额 \(current.targetMinor) 分），撤销会删掉你的修改"
            )
        }
    }

    public func undo(undoJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        let undo = try decodePayload(UndoData.self, from: undoJSON)
        let goalID = GoalID(try parseUUID(undo.goalID))
        try await deleting.deleteGoal(id: goalID)
        guard try await goals.findGoal(id: goalID) == nil else {
            return .failed(reason: "撤销后目标仍然存在")
        }
        return .verified(detail: "目标已删除，撤销完成")
    }
}

// MARK: - 4. 标记订阅已取消（subscriptionMarkCancelled，S2）

/// 记录"用户已取消订阅"，之后由引擎验证扣款是否真的消失。
///
/// 为什么这是本地动作：取消本身发生在 App 外（App Store/商户网站），代理能做的是
/// **把事实记下来并验证结果**——这正好是"结果导向"（D3）最诚实的一种形态。
/// 撤销 = 删除这条记录（回到"没有声明取消"）。
public struct SubscriptionMarkCancelledExecutor: ActionExecuting {
    public let capability: ActionCapability = .subscriptionMarkCancelled
    private let cancellations: any SubscriptionCancellationPort
    private let clock: any YuzhangClock

    public init(
        cancellations: any SubscriptionCancellationPort,
        clock: any YuzhangClock = SystemClock()
    ) {
        self.cancellations = cancellations
        self.clock = clock
    }

    private struct Payload: Codable {
        let cancellationID: String
        let merchantID: String
        let merchantName: String
        let amountMinor: Int64
        let currency: String
        let intervalDays: Int
        let cancelledAt: Date
        let expectedNextChargeAt: Date
    }

    private struct UndoData: Codable {
        let cancellationID: String
    }

    private func decode(_ payloadJSON: String) throws -> SubscriptionCancellation {
        let payload = try decodePayload(Payload.self, from: payloadJSON)
        guard let id = UUID(uuidString: payload.cancellationID),
              let merchantID = UUID(uuidString: payload.merchantID),
              let currency = CurrencyCode(rawValue: payload.currency),
              payload.amountMinor > 0, payload.intervalDays > 0 else {
            throw ActionExecutionError.invalidPayload("取消记录字段非法")
        }
        return SubscriptionCancellation(
            id: SubscriptionCancellationID(id),
            merchantID: MerchantID(merchantID),
            merchantName: payload.merchantName,
            amountMinor: payload.amountMinor,
            currency: currency,
            intervalDays: payload.intervalDays,
            cancelledAt: payload.cancelledAt,
            expectedNextChargeAt: payload.expectedNextChargeAt,
            createdAt: clock.now()
        )
    }

    public func execute(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        let record = try decode(payloadJSON)
        let existing = try await cancellations.fetchSubscriptionCancellations()
        // 幂等：同一笔取消重复执行不报错，也不产生第二条记录
        if !existing.contains(where: { $0.id == record.id }) {
            try await cancellations.saveSubscriptionCancellation(record)
        }
        let undo = try encodeJSON(UndoData(cancellationID: record.id.rawValue.uuidString))
        return .executed(detail: "已记录「\(record.merchantName)」取消，等待下个周期验证", undoJSON: undo)
    }

    public func verify(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        let record = try decode(payloadJSON)
        let all = try await cancellations.fetchSubscriptionCancellations()
        guard all.contains(where: { $0.id == record.id && $0.merchantID == record.merchantID }) else {
            return .failed(reason: "读回校验不一致：取消记录没落库")
        }
        return .verified(detail: "取消记录已落库，等待下个周期验证")
    }

    public func undo(undoJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        let undo = try decodePayload(UndoData.self, from: undoJSON)
        guard let id = UUID(uuidString: undo.cancellationID) else {
            throw ActionExecutionError.missingUndoData("撤销记录 id 非法")
        }
        try await cancellations.deleteSubscriptionCancellation(id: SubscriptionCancellationID(id))
        let all = try await cancellations.fetchSubscriptionCancellations()
        guard !all.contains(where: { $0.id == SubscriptionCancellationID(id) }) else {
            return .failed(reason: "撤销后记录仍然存在")
        }
        return .verified(detail: "取消记录已删除")
    }
}
