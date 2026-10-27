import Foundation

// 两类"操作留痕"：导入批次（B-35）与余额校准（B-30）。
//
// 为什么它们必须持久化，而不是只放在返回值里：
//   · 导入：进程被杀后，用户无从知道"上次到底导进去多少、哪些失败"——只能整份重导，
//     而重导是否安全全靠幂等键（现在确实安全，但用户无法确认）；
//   · 校准：`adjustment` 之前只有一行 note 文本记录目标余额，冲突/失败完全不可查询。
// 这两类记录都是**审计事实**，不是缓存：它们描述"发生了什么操作"，不描述账目本身。

public struct ImportBatch: Hashable, Sendable, Codable, Identifiable {
    public enum Status: String, Hashable, Sendable, Codable {
        /// 已开始、尚未收尾（进程被杀就会停在这个状态）。
        case running
        case completed
        /// 收尾失败（整体异常，而不是个别行失败）。
        case failed
    }

    public let id: UUID
    public let sourceKind: String
    public let startedAt: Date
    public var finishedAt: Date?
    public var totalRows: Int
    public var imported: Int
    public var duplicatesSkipped: Int
    public var failedCount: Int
    public var categoriesCreated: Int
    public var accountsCreated: Int
    public var status: Status

    public init(
        id: UUID = UUID(),
        sourceKind: String,
        startedAt: Date,
        finishedAt: Date? = nil,
        totalRows: Int = 0,
        imported: Int = 0,
        duplicatesSkipped: Int = 0,
        failedCount: Int = 0,
        categoriesCreated: Int = 0,
        accountsCreated: Int = 0,
        status: Status = .running
    ) {
        self.id = id
        self.sourceKind = sourceKind
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.totalRows = totalRows
        self.imported = imported
        self.duplicatesSkipped = duplicatesSkipped
        self.failedCount = failedCount
        self.categoriesCreated = categoriesCreated
        self.accountsCreated = accountsCreated
        self.status = status
    }
}

/// 一次余额校准的留痕：**用户声明的目标余额、系统当时算出的余额、实际写入的差额**。
///
/// 三者都要存：只存目标余额的话，"当时系统算的是多少"事后无法复核，
/// 而校准出错（或用户在两个设备上各对一次账）恰恰最需要这个前值。
public struct CalibrationOperation: Hashable, Sendable, Codable, Identifiable {
    public let id: UUID
    public let accountID: AccountID
    /// 用户声明的实际余额。
    public let expectedMinor: Int64
    /// 校准前系统重放出来的余额。
    public let previousMinor: Int64
    /// 实际写入的差额（expected − previous）。
    public let deltaMinor: Int64
    public let adjustmentTransactionID: TransactionID
    /// 这次校准基于的账本版本（并发校验用的就是它）。
    public let ledgerVersion: Int64
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        accountID: AccountID,
        expectedMinor: Int64,
        previousMinor: Int64,
        deltaMinor: Int64,
        adjustmentTransactionID: TransactionID,
        ledgerVersion: Int64,
        createdAt: Date
    ) {
        self.id = id
        self.accountID = accountID
        self.expectedMinor = expectedMinor
        self.previousMinor = previousMinor
        self.deltaMinor = deltaMinor
        self.adjustmentTransactionID = adjustmentTransactionID
        self.ledgerVersion = ledgerVersion
        self.createdAt = createdAt
    }
}

/// 导入批次留痕（可选能力；`LedgerStore` 实现）。
public protocol ImportBatchDirectory: Sendable {
    /// 开始一批导入：先落一行 `running`，进程被杀时它能被启动流程收尾。
    func beginImportBatch(sourceKind: String, startedAt: Date) async throws -> ImportBatch
    /// 收尾：写入真实计数与状态。
    func finishImportBatch(_ batch: ImportBatch) async throws
    func fetchImportBatches(limit: Int) async throws -> [ImportBatch]
    /// 启动时把上次被杀进程留下的 `running` 批次标记为 failed（诚实收尾）。
    @discardableResult
    func abandonStaleImportBatches(olderThan seconds: TimeInterval, now: Date) async throws -> Int
}

/// 校准留痕（可选能力；`LedgerStore` 实现）。
public protocol CalibrationOperationDirectory: Sendable {
    func recordCalibrationOperation(_ operation: CalibrationOperation) async throws
    func fetchCalibrationOperations(limit: Int) async throws -> [CalibrationOperation]
}
