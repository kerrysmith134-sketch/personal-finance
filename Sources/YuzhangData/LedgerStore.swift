import Foundation
import YuzhangDomain
import YuzhangShared

// LedgerStore：L0 Ledger Kernel 的存储实现（actor 串行化，docs/02 §9）。
// record() 实现冻结的 12 步事务契约（docs/02 §6），BEGIN IMMEDIATE 包裹，
// 任何一步失败 ROLLBACK；幂等由 transaction_operations.idempotency_key UNIQUE 兜底。

public actor LedgerStore {
    // internal：同模块的 LedgerStore+Ports.swift 扩展需要访问。
    let db: SQLiteDatabase

    // MARK: - 数据完整性（坏行隔离）

    /// 被识别为坏行而**隔离**（跳过并计数）的行数累计。
    ///
    /// 两个都不选的方案：
    ///   ✗ 直接 throw —— 一条坏行把整个账本读挂，用户只剩"接受损坏"或"清库"两条路；
    ///   ✗ 静默兜底 —— 旧实现的 `occurredAt ?? Date()` 会把坏时间戳变成"今天"，
    ///     本月支出随之一变，用户毫无察觉（外部审阅抓到的正是这个）。
    /// 折中：跳过 + 计数 + 可查询（`integrityReport()`），并打日志。
    /// Release Gate / 设置页可以断言它为 0；一旦非 0，说明这块库需要被看见。
    public struct IntegrityReport: Sendable, Equatable {
        public var skippedAccounts = 0
        public var skippedTransactions = 0
        public var skippedEvents = 0
        public var skippedEffects = 0
        /// 因**事件类型未知**被隔离的事件数。
        /// 单独计数：这类事件若被当成 `.adjustment` 会直接改余额，必须能一眼看出来。
        public var unknownEventTypes = 0
        /// 因**没有任何经济效应**被隔离的事件数（事件存在却不动余额 = 静默错账）。
        public var eventsWithoutEffects = 0
        /// 因**交易类型未知**被隔离的交易数。
        /// 单独计数：schema 的 type 已无 CHECK（019 为 adjustment 去掉），
        /// 静默当成 expense 会让支出虚高、方向全反（审计 C-47）。
        public var unknownTransactionTypes = 0
        /// 因**部分效应损坏**被整体隔离的事件数（审计 C-42）。
        public var eventsWithPartialEffects = 0
        public var total: Int {
            skippedAccounts + skippedTransactions + skippedEvents + skippedEffects
        }

        /// 转成 Domain 层的完整性摘要：Finance/Product 不能依赖 Data，
        /// 但都必须知道"这份数据有没有被隔离过坏行"（审计 P0-3 的传播契约）。
        public var summary: LedgerIntegritySummary {
            LedgerIntegritySummary(
                skippedAccounts: skippedAccounts, skippedTransactions: skippedTransactions,
                skippedEvents: skippedEvents, skippedEffects: skippedEffects,
                unknownEventTypes: unknownEventTypes, eventsWithoutEffects: eventsWithoutEffects,
                unknownTransactionTypes: unknownTransactionTypes,
                eventsWithPartialEffects: eventsWithPartialEffects
            )
        }
        public init(
            skippedAccounts: Int = 0, skippedTransactions: Int = 0,
            skippedEvents: Int = 0, skippedEffects: Int = 0,
            unknownEventTypes: Int = 0, eventsWithoutEffects: Int = 0,
            unknownTransactionTypes: Int = 0, eventsWithPartialEffects: Int = 0
        ) {
            self.skippedAccounts = skippedAccounts
            self.skippedTransactions = skippedTransactions
            self.skippedEvents = skippedEvents
            self.skippedEffects = skippedEffects
            self.unknownEventTypes = unknownEventTypes
            self.eventsWithoutEffects = eventsWithoutEffects
            self.unknownTransactionTypes = unknownTransactionTypes
            self.eventsWithPartialEffects = eventsWithPartialEffects
        }
    }

    private var integrity = IntegrityReport()

    /// 本 store 生命周内被隔离的坏行累计。非 0 = 这块库里有数据坏了，需要用户/运维知道。
    public func integrityReport() -> IntegrityReport { integrity }

    private func recordSkips(_ report: IntegrityReport) {
        guard report.total > 0 else { return }
        integrity.skippedAccounts += report.skippedAccounts
        integrity.skippedTransactions += report.skippedTransactions
        integrity.skippedEvents += report.skippedEvents
        integrity.skippedEffects += report.skippedEffects
        integrity.unknownEventTypes += report.unknownEventTypes
        integrity.eventsWithoutEffects += report.eventsWithoutEffects
        integrity.unknownTransactionTypes += report.unknownTransactionTypes
        integrity.eventsWithPartialEffects += report.eventsWithPartialEffects
        YuzhangLog.warning("数据完整性：隔离坏行 \(report.total) 条"
            + "（账户 \(report.skippedAccounts)/交易 \(report.skippedTransactions)"
            + "/事件 \(report.skippedEvents)/效应 \(report.skippedEffects)）")
    }

    /// 打开数据库 + 跑迁移是**同步阻塞**工作（实测首次安装 2.5s 量级）。
    /// 直接 `LedgerStore(path:)` 从 `@MainActor` 调用会卡在主线程上，
    /// 而冷启动的第一印象正是这条路径（docs/13 §15：store-open 301ms~2543ms）。
    ///
    /// **界面必须用这个 async 工厂**：它从 `@MainActor` 调用时会切到后台执行
    /// （Swift 6 的 nonisolated async 函数不继承调用方 actor），主线程可以继续出首帧。
    /// 打开（含建表与迁移）——**界面与扩展必须用它，不要用同步 `init`**。
    ///
    /// ## 为什么它是 `async` 就够（实测，不是推测）
    ///
    /// 它是 `actor` 的 **static** 成员 → `nonisolated`；而 `nonisolated async` 函数
    /// **不继承调用方的 actor**（本包语言模式 v6；改变该默认的 SE-0461 只在更后的模式默认开启）。
    /// 于是从 `@MainActor` 的 `bootstrap` 调用它时，函数体在**后台线程**执行，主线程可以继续出首帧。
    ///
    /// 这一点曾被我**误判**为"注释撒谎、其实阻塞主线程"（docs/18 D61），
    /// 后来用一个同形状的探针实测：
    /// `private actor Probe { static func whereDoIRun() async -> Bool { pthread_main_np() != 0 } }`
    /// 从 `@MainActor` 调用 → `ranOnMainThread = false`。**原注释是对的，误判已更正。**
    ///
    /// 真正的坑在**别处**：同名的同步 `init(path:)` 会**当场阻塞调用方线程**
    /// （实测首次安装 2.5s 量级）。Siri/快捷指令那条路径此前用的正是同步 init
    /// （`AppServices.pipeline` 的 lazy 属性），已改为走本工厂。
    ///
    /// 界面必须用这个 async 工厂：`docs/13 §15` 记录 store-open 301ms~2543ms。
    public static func open(path: String) async throws -> LedgerStore {
        do {
            return try LedgerStore(path: path)
        } catch {
            // 归类后抛出**公开**类型：App 层才能给用户一句能行动的话
            // （此前它只拿到一个 internal 错误的字符串描述，而且从未被显示）。
            throw LedgerOpenFailure.classify(String(describing: error))
        }
    }

    public init(path: String) throws {
        db = try SQLiteDatabase(path: path)
        try Migrations.apply(to: db)
    }

    public init(inMemory: Bool = true) throws {
        db = try SQLiteDatabase(path: ":memory:")
        try Migrations.apply(to: db)
    }

    // MARK: - Accounts

    public func createAccount(
        name: String,
        type: AccountType,
        currency: CurrencyCode,
        initialBalanceMinor: Int64 = 0,
        isDefault: Bool = false,
        clock: YuzhangClock = SystemClock()
    ) async throws -> Account {
        let account = Account(
            name: name,
            type: type,
            currency: currency,
            initialBalanceMinor: initialBalanceMinor,
            isDefault: isDefault,
            createdAt: clock.now(),
            updatedAt: clock.now()
        )
        let now = ISO8601.string(from: account.createdAt)
        try db.run(
            "INSERT INTO accounts (id,name,type,currency_code,initial_balance_minor,is_default,status,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?)",
            [
                .text(account.id.rawValue.uuidString), .text(name), .text(type.rawValue),
                .text(currency.rawValue), .int(initialBalanceMinor), .int(isDefault ? 1 : 0),
                .text(account.status.rawValue), .text(now), .text(now),
            ]
        )
        try insertAudit(.init(actorType: .user, actorID: nil, actionType: .createAccount, targetType: "account", targetID: account.id.rawValue.uuidString, result: "ok", createdAt: clock.now()))
        return account
    }

    public func fetchAccount(_ id: AccountID) async throws -> Account? {
        let rows = try db.rows("SELECT * FROM accounts WHERE id = ?", [.text(id.rawValue.uuidString)])
        guard let row = rows.first else { return nil }
        guard let account = Self.account(from: row) else {
            recordSkips(IntegrityReport(skippedAccounts: 1))
            return nil
        }
        return account
    }

    public func fetchAccounts() async throws -> [Account] {
        let rows = try db.rows("SELECT * FROM accounts ORDER BY created_at")
        let mapped = rows.compactMap(Self.account(from:))
        if mapped.count != rows.count {
            recordSkips(IntegrityReport(skippedAccounts: rows.count - mapped.count))
        }
        return mapped
    }

    /// LedgerPort：转账对方占位账户（同名单一账户）。
    @discardableResult
    public func ensureAccount(name: String, type: AccountType, currency: CurrencyCode) async throws -> Account {
        // **名字 + 币种**才算同一个账户（C-34）：只看名字时，
        // 「现金(CNY)」会被日元行复用 → 外币金额被记进人民币账户。
        if let existing = try await fetchAccounts().first(where: {
            $0.name == name && $0.currency == currency
        }) {
            return existing
        }
        return try await createAccount(name: name, type: type, currency: currency)
    }

    // MARK: - Record（12 步事务契约）

    /// LedgerPort 协议要求的精确签名。
    @discardableResult
    public func record(_ command: LedgerRecordCommand) async throws -> Transaction {
        try await record(command, clock: SystemClock())
    }

    /// 导入等批量场景：区分「新建」与「幂等命中」，调用方可统计真实新增数。
    public func recordIfNew(_ command: LedgerRecordCommand) async throws -> (transaction: Transaction, isNew: Bool) {
        try await recordIfNew(command, clock: SystemClock())
    }

    public func recordIfNew(_ command: LedgerRecordCommand, clock: YuzhangClock) async throws -> (transaction: Transaction, isNew: Bool) {
        try await recordDetailed(command, clock: clock)
    }

    @discardableResult
    public func record(_ command: LedgerRecordCommand, clock: YuzhangClock) async throws -> Transaction {
        try await recordDetailed(command, clock: clock).transaction
    }

    private func recordDetailed(_ command: LedgerRecordCommand, clock: YuzhangClock) async throws -> (transaction: Transaction, isNew: Bool) {
        try db.execute("BEGIN IMMEDIATE")
        do {
            // 0. 写入前置条件：调用方基于的版本必须仍然有效。
            // 否则"读→算→写"之间发生过的写入会让这笔基于过期状态（例如旧余额的校准差额）。
            if let expected = command.expectedLedgerVersion {
                let actual = try db.scalarInt(
                    "SELECT current_version AS v FROM ledger_metadata WHERE id = 1"
                ) ?? 0
                guard actual == expected else {
                    throw LedgerError.concurrentModification(
                        expectedVersion: expected, actualVersion: actual
                    )
                }
            }

            // 1. Idempotency check（返回第一次结果）
            if let existing = try existingTransaction(for: command.idempotencyKey) {
                // 同键**不同请求**不能被当成重试返回旧结果（会静默吞掉第二笔）。
                try assertSameRequest(existing, command)
                // **作废行不能当成功**：冲销/删除后用户拿同样的输入重记（同一幂等键），
                // 旧实现直接把已 reversed 的行返回 → 用户以为记上了，账本其实没动。
                guard existing.financialStatus == .active else {
                    throw LedgerError.idempotencyHitVoidedRecord(existingTransactionID: existing.id)
                }
                try db.execute("ROLLBACK")
                return (existing, false)
            }
            // 4-6. 校验账户 / 金额 / 币种（授权在 P0 由服务端 principal 占位，Phase 5 接 Permission 表）
            guard let account = try fetchAccountLocked(command.accountID) else {
                throw LedgerError.accountNotFound(command.accountID)
            }
            guard account.status == .active else { throw LedgerError.accountArchived(account.id) }
            var destination: Account?
            if let destID = command.destinationAccountID {
                guard let dest = try fetchAccountLocked(destID) else {
                    throw LedgerError.accountNotFound(destID)
                }
                destination = dest
            }
            // 7-9. Transaction + EconomicEvent + Effects（语义由 Domain 工厂裁决，这里存 Truth）
            let event = try EconomicEventFactory.makeEvent(for: command, account: account, destination: destination)
            let now = clock.now()
            let transaction = Transaction(
                id: command.id,
                accountID: command.accountID,
                destinationAccountID: command.destinationAccountID,
                type: command.type,
                amount: command.amount,
                occurredAt: command.occurredAt,
                merchantID: command.merchantID,
                categoryID: command.categoryID,
                note: command.note,
                rawInput: command.rawInput,
                receiptPath: command.receiptPath,
                source: command.source,
                fxRate: command.fxRate,
                effectAmountMinor: command.effectAmount?.minorUnits,
                effectCurrency: command.effectAmount?.currency,
                createdAt: now,
                updatedAt: now
            )
            // **写入前语义校验**（P0-2）：事件形状/方向/币种/账户必须成套。
            // 这是新数据的最后一道门：宁可这笔记不上，也不要写出一条"看起来正常"的坏事件。
            var accountFacts: [AccountID: Account] = [account.id: account]
            if let destination { accountFacts[destination.id] = destination }
            let eventIssues = EconomicEventValidator.writeIssues(
                for: event, transaction: transaction, accounts: accountFacts
            )
            guard eventIssues.isEmpty else {
                throw LedgerError.invariantViolation(
                    "事件语义校验失败：" + eventIssues.map(\.description).joined(separator: "；")
                )
            }
            try insertTransaction(transaction, idempotencyKey: command.idempotencyKey)
            try insertEvent(event, createdAt: now)
            // 10. LedgerVersion 原子递增（必须恰好推进 1 行，否则抛错回滚）
            let version = try advanceLedgerVersionLocked()
            // 11. Audit
            // 跨币种交易把**当时用的汇率**写进审计链：
            // 原币金额与账户币种金额分开存之后，没有汇率就无法回溯换算是怎么来的，
            // 而汇率是那一瞬间的事实（事后再查会变）。
            let auditResult: String = {
                guard let effect = command.effectAmount, let rate = command.fxRate else { return "ok" }
                return "ok fx=\(rate) \(command.amount.currency.rawValue)→\(effect.currency.rawValue) effect=\(effect.minorUnits)"
            }()
            try insertAudit(.init(actorType: .user, actorID: command.principal.rawValue, actionType: .recordTransaction, targetType: "transaction", targetID: command.id.rawValue.uuidString, result: auditResult, createdAt: now))
            // 11.5 **提交前不变量**：交易/事件/效应/版本必须成套存在
            try assertRecordInvariants(transaction, event: event, version: version)
            // 12. COMMIT
            try db.execute("COMMIT")
            return (transaction, true)
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    // MARK: - Reads

    /// 当前账本版本。
    ///
    /// **元数据行缺失不是"版本 0"**（C-51）：那会把"账本结构异常"伪装成"全新账本"，
    /// 上层会照常发布结论。缺失即抛错，由调用方按"读不到"处理（refresh 会标记失败）。
    public func currentLedgerVersion() async throws -> Int64 {
        guard let version = try db.scalarInt(
            "SELECT current_version AS v FROM ledger_metadata WHERE id = 1"
        ) else {
            throw LedgerError.invariantViolation("账本元数据行缺失，无法读取版本")
        }
        return version
    }

    public func fetchTransaction(_ id: TransactionID) async throws -> Transaction? {
        let rows = try db.rows("SELECT * FROM transactions WHERE id = ?", [.text(id.rawValue.uuidString)])
        guard let row = rows.first else { return nil }
        guard let parsed = Self.transaction(from: row) else {
            recordSkips(IntegrityReport(skippedTransactions: 1))
            return nil
        }
        if parsed.unknownType {
            recordSkips(IntegrityReport(skippedTransactions: 1, unknownTransactionTypes: 1))
            return nil
        }
        return parsed.value
    }

    public func fetchTransactions() async throws -> [Transaction] {
        let rows = try db.rows("SELECT * FROM transactions ORDER BY occurred_at")
        var unknownTypes = 0
        let mapped = rows.compactMap { row -> Transaction? in
            guard let parsed = Self.transaction(from: row) else { return nil }
            if parsed.unknownType { unknownTypes += 1; return nil }
            return parsed.value
        }
        if mapped.count != rows.count {
            recordSkips(IntegrityReport(
                skippedTransactions: rows.count - mapped.count,
                unknownTransactionTypes: unknownTypes
            ))
        }
        return mapped
    }

    public func fetchEvents() async throws -> [EconomicEvent] {
        try fetchEventsLocked()
    }

    /// 事件读取的**同步核心**：一致读事务内必须用它（不能在读事务里 `await` 另一个 actor 方法，
    /// 那会给重入留窗口——交易与事件就可能来自不同版本）。
    func fetchEventsLocked() throws -> [EconomicEvent] {
        // 批量读取（TDD 战役三：原 N+1 模式——每事件一次效应查询，10 万笔会变成 20 万次）。
        // 两条查询 + 内存分组：重放路径从 O(n) 次查询降为 2 次。
        let eventRows = try db.rows("SELECT * FROM economic_events ORDER BY occurred_at, created_at")
        let effectRows = try db.rows("SELECT * FROM economic_effects ORDER BY id")

        var skippedEffects = 0
        var skippedEvents = 0
        var unknownEventTypes = 0
        var eventsWithoutEffects = 0
        var eventsWithPartialEffects = 0
        // 有坏效应的那条事件：**整条隔离**，不能带着"少了一边"的效应参与重放
        // （审计 C-42：转账少一边会让两个账户余额同时错，而账本看起来完全正常）。
        var partialEffectEventIDs = Set<String>()
        defer {
            recordSkips(IntegrityReport(
                skippedEvents: skippedEvents, skippedEffects: skippedEffects,
                unknownEventTypes: unknownEventTypes, eventsWithoutEffects: eventsWithoutEffects,
                eventsWithPartialEffects: eventsWithPartialEffects
            ))
        }
        var effectsByEvent: [String: [EconomicEffect]] = [:]
        effectsByEvent.reserveCapacity(eventRows.count)
        for effectRow in effectRows {
            // 先把 event_id 拿出来：效应坏了要能定位到"哪条事件少了效应"。
            let owningEventID = effectRow["event_id"]?.text
            guard let effectIDText = effectRow["id"]?.text,
                  let effectID = UUID(uuidString: effectIDText),
                  let eventIDText = owningEventID,
                  let accountText = effectRow["account_id"]?.text,
                  let accountID = UUID(uuidString: accountText),
                  let directionText = effectRow["effect_direction"]?.text,
                  let direction = EffectDirection(rawValue: directionText),
                  let amountMinor = effectRow["amount_minor"]?.int,
                  let currencyText = effectRow["currency_code"]?.text else {
                skippedEffects += 1
                if let owningEventID { partialEffectEventIDs.insert(owningEventID) }
                continue
            }
            effectsByEvent[eventIDText, default: []].append(EconomicEffect(
                id: EconomicEffectID(effectID),
                accountID: AccountID(accountID),
                direction: direction,
                amount: Money(unchecked: amountMinor, currency: CurrencyCode(unchecked: currencyText))
            ))
        }

        var events: [EconomicEvent] = []
        events.reserveCapacity(eventRows.count)
        for row in eventRows {
            guard let eventIDText = row["id"]?.text,
                  let eventID = UUID(uuidString: eventIDText),
                  let txText = row["transaction_id"]?.text,
                  let txID = UUID(uuidString: txText),
                  let typeText = row["event_type"]?.text,
                  let occurredText = row["occurred_at"]?.text,
                  let occurred = ISO8601.date(from: occurredText) else {
                skippedEvents += 1
                continue
            }
            // **历史坏数据：隔离并分类上报，绝不静默改写成 `.adjustment`**
            // （那是"把读不懂的交易变成一笔改余额的校准"，账会静默变错）。
            // 与写入路径的严格拒绝分开：历史数据只能被识别，不能因为今天变严就读不出来。
            // 部分效应损坏 → 整条隔离（少一边的效应重放出来的余额是错的）
            let eventEffects = effectsByEvent[eventIDText] ?? []
            if partialEffectEventIDs.contains(eventIDText) {
                skippedEvents += 1
                eventsWithPartialEffects += 1
                continue
            }
            if let reason = EconomicEventValidator.readRejectionReason(
                rawType: typeText, hasEffects: !eventEffects.isEmpty,
                effectCount: eventEffects.count
            ) {
                skippedEvents += 1
                if EconomicEventType(rawValue: typeText) == nil {
                    unknownEventTypes += 1
                } else if eventEffects.isEmpty {
                    eventsWithoutEffects += 1
                } else {
                    // 形状不合法（例如转账只剩一边）——这是"部分损坏"，不是"没有效应"
                    eventsWithPartialEffects += 1
                }
                YuzhangLog.warning("隔离事件 \(eventIDText)：\(reason)")
                continue
            }
            events.append(EconomicEvent(
                id: EconomicEventID(eventID),
                transactionID: TransactionID(txID),
                type: EconomicEventType(rawValue: typeText)!,   // 上面已确认非 nil
                effects: eventEffects,
                occurredAt: occurred,
                isVoided: (row["voided"]?.int ?? 0) == 1
            ))
        }
        return events
    }

    // MARK: - Private（actor 内串行，锁由 SQLite busy_timeout + actor 保证）

    private func fetchAccountLocked(_ id: AccountID) throws -> Account? {
        let rows = try db.rows("SELECT * FROM accounts WHERE id = ?", [.text(id.rawValue.uuidString)])
        guard let row = rows.first else { return nil }
        guard let account = Self.account(from: row) else {
            recordSkips(IntegrityReport(skippedAccounts: 1))
            return nil
        }
        return account
    }

    func existingTransaction(for key: IdempotencyKey) throws -> Transaction? {
        let rows = try db.rows(
            "SELECT transaction_id FROM transaction_operations WHERE idempotency_key = ?",
            [.text(key.rawValue)]
        )
        guard let txText = rows.first?["transaction_id"]?.text,
              let txID = UUID(uuidString: txText) else { return nil }
        return try fetchTransactionLocked(TransactionID(txID))
    }

    // MARK: - 仅测试入口（internal，@testable 才能看见）

    /// **仅供测试**在账本连接上执行维护/故障注入 SQL（例如建一个必定失败的触发器，
    /// 验证"失败必须整笔回滚"）。生产代码不要调用：它会绕过所有业务约束。
    func executeForTesting(_ sql: String, _ binds: [SQLiteValue] = []) throws {
        try db.run(sql, binds)
    }

    /// **仅供测试**的只读查询（用来核对事务提交后的行数与字段）。
    func rowsForTesting(_ sql: String, _ binds: [SQLiteValue] = []) throws -> [[String: SQLiteValue]] {
        try db.rows(sql, binds)
    }

    // MARK: - 事务内不变量（阶段 A：账本原子性）

    /// **事务内唯一的版本推进点**：必须恰好影响 1 行。
    ///
    /// 为什么不能直接写 `UPDATE … + 1`：SQLite 在**影响 0 行时不报错**，
    /// 于是"版本没推进"会被静默当成成功提交——缓存、快照与 Widget 随后
    /// 就会拿旧版本当新版本用，而且没有任何日志能看出问题。
    @discardableResult
    func advanceLedgerVersionLocked() throws -> Int64 {
        // 上限检查（C-51）：Int64.max + 1 会回绕成负数，版本单调性被破坏。
        // 真实使用到不了，但"不可能"不该是唯一防线。
        if let current = try db.scalarInt("SELECT current_version AS v FROM ledger_metadata WHERE id = 1"),
           current >= Int64.max {
            throw LedgerError.invariantViolation("账本版本已达上限，拒绝继续推进")
        }
        try db.run("UPDATE ledger_metadata SET current_version = current_version + 1 WHERE id = 1")
        let affected = db.changes
        guard affected == 1 else {
            throw LedgerError.invariantViolation("账本版本未推进（affected=\(affected)）")
        }
        guard let version = try db.scalarInt("SELECT current_version AS v FROM ledger_metadata WHERE id = 1") else {
            throw LedgerError.invariantViolation("读不到账本版本")
        }
        return version
    }

    /// **分析版本**推进（A-12/A-22）：元数据（分类名/备注/报销状态/归属/账户名/默认账户）
    /// 变化时 +1。它不影响金融版本 `current_version`——那个只表示账目事实变化。
    ///
    /// 为什么要单独一个版本：以"版本"为键的缓存/报表在元数据变化后确实过期，
    /// 但让改一句备注去推进金融版本又会污染重放签名语义。两个版本各司其职。
    @discardableResult
    func advanceAnalysisVersionLocked() throws -> Int64 {
        try db.run("UPDATE ledger_metadata SET analysis_version = analysis_version + 1 WHERE id = 1")
        guard let version = try db.scalarInt(
            "SELECT analysis_version AS v FROM ledger_metadata WHERE id = 1"
        ) else {
            throw LedgerError.invariantViolation("读不到分析版本")
        }
        return version
    }

    /// 同一个幂等键必须对应**同一个请求**。
    ///
    /// 同键不同内容 = 用户改了金额/账户后又点了一次（或调用方复用了键）。
    /// 此时若按"重试"返回旧交易，第二次录入会被**静默吞掉**——账对不上，
    /// 而且用户以为自己记了两笔。宁可明确报冲突。
    func assertSameRequest(_ existing: Transaction, _ command: LedgerRecordCommand) throws {
        func sameInstant(_ a: Date, _ b: Date) -> Bool { abs(a.timeIntervalSince(b)) < 1 }
        let sameContent =
            existing.type == command.type
            && existing.amount.minorUnits == command.amount.minorUnits
            && existing.amount.currency == command.amount.currency
            && existing.accountID == command.accountID
            && existing.destinationAccountID == command.destinationAccountID
            && sameInstant(existing.occurredAt, command.occurredAt)
            && existing.merchantID == command.merchantID
            && existing.categoryID == command.categoryID
            && existing.note == command.note
            // **故意不比较 `source`**：它是"从哪个入口记的"（App/Siri/文字/语音/小票），
            // 不是财务内容。同一句话从两个入口进来必须去重（跨进程写入测试就是这条），
            // 把它算进指纹会让合法的重试变成"冲突"。
            // 但金额/币种/账户/时间/商户/分类/备注不同 = 不同请求，必须报冲突。
        guard sameContent else {
            throw LedgerError.idempotencyConflict(existingTransactionID: existing.id)
        }
    }

    /// 提交前的记账不变量：交易、事件、效应、版本必须**成套**存在。
    ///
    /// 这些检查之所以不冗余：每一行都是"不写也不会报错"的写入。
    /// 只要有一行悄悄没落库，账本就会以"看起来完整"的形态提交。
    func assertRecordInvariants(_ transaction: Transaction, event: EconomicEvent, version: Int64) throws {
        let id = transaction.id.rawValue.uuidString
        let txCount = try countLocked("SELECT COUNT(*) AS v FROM transactions WHERE id = ?", [.text(id)])
        guard txCount == 1 else {
            throw LedgerError.invariantViolation("交易行缺失（count=\(txCount)）")
        }
        let eventCount = try countLocked(
            "SELECT COUNT(*) AS v FROM economic_events WHERE transaction_id = ? AND voided = 0",
            [.text(id)]
        )
        guard eventCount == 1 else {
            throw LedgerError.invariantViolation("经济事件缺失（count=\(eventCount)）")
        }
        let effectCount = try countLocked(
            "SELECT COUNT(*) AS v FROM economic_effects WHERE event_id = ?",
            [.text(event.id.rawValue.uuidString)]
        )
        guard effectCount >= 1 else {
            throw LedgerError.invariantViolation("经济效应缺失")
        }
        if transaction.type == .transfer, effectCount != 2 {
            throw LedgerError.invariantViolation("转账应有 2 条效应（actual=\(effectCount)）")
        }
        let stored = try db.scalarInt("SELECT current_version AS v FROM ledger_metadata WHERE id = 1")
        guard stored == version else {
            throw LedgerError.invariantViolation("版本不一致（db=\(String(describing: stored)) expected=\(version)）")
        }
    }

    /// 事务内计数（只用于不变量断言）。
    func countLocked(_ sql: String, _ binds: [SQLiteValue]) throws -> Int {
        guard let row = try db.rows(sql, binds).first, case .int(let n)? = row["v"] else { return 0 }
        return Int(n)
    }

    func fetchTransactionLocked(_ id: TransactionID) throws -> Transaction? {
        let rows = try db.rows("SELECT * FROM transactions WHERE id = ?", [.text(id.rawValue.uuidString)])
        guard let row = rows.first else { return nil }
        guard let parsed = Self.transaction(from: row) else {
            recordSkips(IntegrityReport(skippedTransactions: 1))
            return nil
        }
        if parsed.unknownType {
            recordSkips(IntegrityReport(skippedTransactions: 1, unknownTransactionTypes: 1))
            return nil
        }
        return parsed.value
    }

    private func insertTransaction(_ t: Transaction, idempotencyKey: IdempotencyKey) throws {
        // 复用"唯一实现"：记账与恢复必须写同一组列（曾因两份拷贝而漂移）
        try Self.insertTransactionRow(db, t)
        try db.run(
            "INSERT INTO transaction_operations (id,idempotency_key,operation_type,transaction_id,created_at) VALUES (?,?,?,?,?)",
            [
                .text(UUID().uuidString),
                .text(idempotencyKey.rawValue),
                .text("record"),
                .text(t.id.rawValue.uuidString),
                .text(ISO8601.string(from: t.createdAt)),
            ]
        )
    }

    private func insertEvent(_ event: EconomicEvent, createdAt: Date) throws {
        try db.run(
            "INSERT INTO economic_events (id,transaction_id,event_type,occurred_at,created_at) VALUES (?,?,?,?,?)",
            [
                .text(event.id.rawValue.uuidString), .text(event.transactionID.rawValue.uuidString),
                .text(event.type.rawValue), .text(ISO8601.string(from: event.occurredAt)),
                .text(ISO8601.string(from: createdAt)),
            ]
        )
        for effect in event.effects {
            try db.run(
                "INSERT INTO economic_effects (id,event_id,account_id,effect_direction,amount_minor,currency_code) VALUES (?,?,?,?,?,?)",
                [
                    .text(effect.id.rawValue.uuidString), .text(event.id.rawValue.uuidString),
                    .text(effect.accountID.rawValue.uuidString), .text(effect.direction.rawValue),
                    .int(effect.amount.minorUnits), .text(effect.amount.currency.rawValue),
                ]
            )
        }
    }

    private func insertAudit(_ audit: AuditEvent) throws {
        try db.run(
            "INSERT INTO audit_events (id,actor_type,actor_id,action_type,target_type,target_id,result,created_at) VALUES (?,?,?,?,?,?,?,?)",
            [
                .text(audit.id.uuidString), .text(audit.actorType.rawValue),
                audit.actorID.map { .text($0) } ?? .null, .text(audit.actionType.rawValue),
                .text(audit.targetType), audit.targetID.map { .text($0) } ?? .null,
                .text(audit.result), .text(ISO8601.string(from: audit.createdAt)),
            ]
        )
    }

    // MARK: - Row mapping

    /// 行映射。**身份关键字段解不出来 → 返回 nil（坏行）**，由调用方隔离并计数；
    /// 其余字段保持宽松默认（枚举值读不出回落既有约定）——那属于可修复的旧数据，不是损坏。
    private static func account(from row: [String: SQLiteValue]) -> Account? {
        guard let idText = row["id"]?.text, let id = UUID(uuidString: idText) else { return nil }
        return Account(
            id: AccountID(id),
            name: row["name"]?.text ?? "",
            type: AccountType(rawValue: row["type"]?.text ?? "") ?? .cash,
            currency: CurrencyCode(unchecked: row["currency_code"]?.text ?? "CNY"),
            initialBalanceMinor: row["initial_balance_minor"]?.int ?? 0,
            isDefault: (row["is_default"]?.int ?? 0) == 1,
            status: AccountStatus(rawValue: row["status"]?.text ?? "") ?? .active,
            createdAt: ISO8601.date(from: row["created_at"]?.text ?? "") ?? Date(),
            updatedAt: ISO8601.date(from: row["updated_at"]?.text ?? "") ?? Date()
        )
    }

    /// 同上。`occurredAt` 是身份级字段：解不出来绝不能落成 `Date()`（今天）——
    /// 那会把一笔历史账悄悄挪进本月（外部审阅抓到的核心问题）。
    private static func transaction(from row: [String: SQLiteValue]) -> (value: Transaction?, unknownType: Bool)? {
        guard let idText = row["id"]?.text, let id = UUID(uuidString: idText),
              let accountText = row["account_id"]?.text, let accountID = UUID(uuidString: accountText),
              let occurredText = row["occurred_at"]?.text,
              let occurredAt = ISO8601.date(from: occurredText) else { return nil }
        // **未知类型不许静默当成 `.expense`**（审计 C-47）：schema 里 type 已无 CHECK
        // （019 为了 adjustment 去掉了），于是坏数据/未来枚举会以"支出"身份进入所有统计与重放——
        // 这是最难发现的一类错账（支出虚高、方向全反）。
        guard let typeText = row["type"]?.text,
              let type = TransactionType(rawValue: typeText) else {
            return (nil, true)
        }
        return (Transaction(
            id: TransactionID(id),
            accountID: AccountID(accountID),
            destinationAccountID: row["destination_account_id"]?.text
                .flatMap(UUID.init(uuidString:)).map(AccountID.init),
            type: type,
            amount: Money(
                unchecked: row["amount_minor"]?.int ?? 0,
                currency: CurrencyCode(unchecked: row["currency_code"]?.text ?? "CNY")
            ),
            occurredAt: occurredAt,
            merchantID: row["merchant_id"]?.text.flatMap(UUID.init(uuidString:)).map(MerchantID.init),
            categoryID: row["category_id"]?.text.flatMap(UUID.init(uuidString:)).map(CategoryID.init),
            note: row["note"]?.text,
            rawInput: row["raw_input"]?.text,
            receiptPath: row["receipt_path"]?.text,
            source: TransactionSource(rawValue: row["source"]?.text ?? "") ?? .manual,
            financialStatus: FinancialStatus(rawValue: row["financial_status"]?.text ?? "") ?? .active,
            workflowStatus: WorkflowStatus(rawValue: row["workflow_status"]?.text ?? "") ?? .confirmed,
            // 旧库/旧行没有这一列时按 notApplicable（迁移 013 已给 DEFAULT，这里是双保险）
            reimbursement: ReimbursementStatus(rawValue: row["reimbursement"]?.text ?? "") ?? .notApplicable,
            beneficiaryTagID: (row["beneficiary_tag_id"]?.text)
                .flatMap(UUID.init(uuidString:)).map(BeneficiaryTagID.init),
            fxRate: row["fx_rate"]?.real.map { Decimal($0) },
            effectAmountMinor: row["effect_amount_minor"]?.int,
            effectCurrency: row["effect_currency_code"]?.text.flatMap(CurrencyCode.init(rawValue:)),
            correctedEffectAmountMinor: row["corrected_effect_amount_minor"]?.int,
            createdAt: ISO8601.date(from: row["created_at"]?.text ?? "") ?? Date(),
            updatedAt: ISO8601.date(from: row["updated_at"]?.text ?? "") ?? Date()
        ), false)
    }
}

// ISO8601 固定格式（UTC + 毫秒）：字符串排序 == 时间排序，且时间可 Replay（INV-17）。
// ISO8601DateFormatter 非 Sendable，按调用创建（v1 量级足够；热路径优化延后）。
enum ISO8601 {
    private static func makeFormatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")!
        return f
    }

    static func string(from date: Date) -> String { makeFormatter().string(from: date) }
    static func date(from string: String) -> Date? { makeFormatter().date(from: string) }
}
