import Foundation
import YuzhangDomain
import YuzhangShared

// LedgerStore 对 Domain 端口协议的实现（依赖倒置，docs/01 §2）：
// Finance 层只看 LedgerPort / MerchantDirectory / CategoryDirectory，不知道 SQLite。

/// 代理动作（PRD v3 S1）的下游端口：方法本已存在，补上协议声明即可复用。
extension LedgerStore: TransactionMetadataUpdating, GoalDeleting {}

extension LedgerStore: GoalsPort {
    @discardableResult
    public func createGoal(_ goal: GoalDefinition) async throws -> GoalDefinition {
        let now = ISO8601.string(from: goal.createdAt)
        try db.run(
            "INSERT OR REPLACE INTO goals (id,name,target_minor,currency_code,deadline,priority,status,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?)",
            [
                .text(goal.id.rawValue.uuidString), .text(goal.name), .int(goal.targetMinor),
                .text(goal.currency.rawValue),
                goal.deadline.map { .text(ISO8601.string(from: $0)) } ?? .null,
                .int(5), .text("active"), .text(now), .text(now),
            ]
        )
        return goal
    }

    /// 修改目标（名称/金额/截止日）。
    ///
    /// 为什么必须有：目标此前**只能创建**——写错金额或改主意就永远卡在那里，
    /// 而错误的目标会一直参与决策硬门槛与"每月需存"的计算（错误的建议会一直跟着用户）。
    @discardableResult
    public func updateGoal(
        id: GoalID, name: String, targetMinor: Int64, deadline: Date?
    ) async throws -> GoalDefinition {
        guard targetMinor > 0 else { throw LedgerError.invalidAmount }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CategoryEditError.emptyName }
        guard let existing = try await findGoal(id: id) else {
            throw LedgerError.unknownTransaction(id.rawValue)
        }
        try db.run(
            """
            UPDATE goals SET name = ?, target_minor = ?, deadline = ?, updated_at = ?
            WHERE id = ?
            """,
            [
                .text(trimmed), .int(targetMinor),
                deadline.map { .text(ISO8601.string(from: $0)) } ?? .null,
                .text(ISO8601.string(from: Date())), .text(id.rawValue.uuidString),
            ]
        )
        return GoalDefinition(
            id: existing.id, name: trimmed, targetMinor: targetMinor,
            currency: existing.currency, deadline: deadline, createdAt: existing.createdAt
        )
    }

    /// 删除目标（用户建的，用户能删）。
    /// 只删目标本身：里程碑/评估都是按需派生的，不落库。
    public func deleteGoal(id: GoalID) async throws {
        try db.run("DELETE FROM goals WHERE id = ?", [.text(id.rawValue.uuidString)])
    }

    public func fetchGoals() async throws -> [GoalDefinition] {
        try db.rows("SELECT * FROM goals ORDER BY created_at").compactMap(Self.goal(from:))
    }

    public func findGoal(id: GoalID) async throws -> GoalDefinition? {
        let rows = try db.rows("SELECT * FROM goals WHERE id = ?", [.text(id.rawValue.uuidString)])
        return rows.first.flatMap(Self.goal(from:))
    }

    private static func goal(from row: [String: SQLiteValue]) -> GoalDefinition? {
        guard let idText = row["id"]?.text, let id = UUID(uuidString: idText),
              let name = row["name"]?.text,
              let target = row["target_minor"]?.int,
              let currencyText = row["currency_code"]?.text else { return nil }
        return GoalDefinition(
            id: GoalID(id), name: name, targetMinor: target,
            currency: CurrencyCode(unchecked: currencyText),
            deadline: row["deadline"]?.text.flatMap(ISO8601.date(from:)),
            createdAt: ISO8601.date(from: row["created_at"]?.text ?? "") ?? Date()
        )
    }
}

extension LedgerStore: AIRunRecordingPort {
    public func fetchRecentAIRuns(limit: Int) async throws -> [AIRun] {
        try db.rows("SELECT * FROM ai_runs ORDER BY started_at DESC LIMIT ?",
                    [.int(Int64(limit))]).compactMap { row in
            guard let idText = row["id"]?.text, let id = UUID(uuidString: idText),
                  let model = row["model"]?.text,
                  let promptVersion = row["prompt_version"]?.text,
                  let inputHash = row["input_hash"]?.text,
                  let statusRaw = row["status"]?.text,
                  let startedText = row["started_at"]?.text,
                  let started = ISO8601.date(from: startedText) else { return nil }
            return AIRun(
                id: id, agent: row["agent"]?.text ?? "",
                model: model, modelVersion: row["model_version"]?.text,
                promptVersion: promptVersion, schemaVersion: row["schema_version"]?.text ?? "",
                inputHash: inputHash, outputHash: row["output_hash"]?.text,
                status: AIRun.Status(rawValue: statusRaw) ?? .failed,
                error: row["error"]?.text,
                startedAt: started,
                completedAt: row["completed_at"]?.text.flatMap(ISO8601.date(from:))
            )
        }
    }

    public func recordAIRun(_ run: AIRun) async throws {
        try db.run(
            """
            INSERT OR REPLACE INTO ai_runs
              (id,agent,model,model_version,prompt_version,schema_version,
               input_hash,output_hash,status,error,started_at,completed_at,agent_run_id)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)
            """,
            [
                .text(run.id.uuidString), .text(run.agent), .text(run.model),
                run.modelVersion.map { .text($0) } ?? .null,
                .text(run.promptVersion), .text(run.schemaVersion),
                .text(run.inputHash), run.outputHash.map { .text($0) } ?? .null,
                .text(run.status.rawValue), run.error.map { .text($0) } ?? .null,
                .text(ISO8601.string(from: run.startedAt)),
                run.completedAt.map { .text(ISO8601.string(from: $0)) } ?? .null,
                run.agentRunID.map { .text($0.uuidString) } ?? .null,
            ]
        )
    }

    /// 某次 Agent 运行关联的模型调用（审计追溯用）。
    public func fetchAIRuns(agentRunID: UUID) async throws -> [AIRun] {
        try db.rows(
            "SELECT * FROM ai_runs WHERE agent_run_id = ? ORDER BY started_at",
            [.text(agentRunID.uuidString)]
        ).compactMap { row in
            guard let id = row["id"]?.text.flatMap(UUID.init(uuidString:)),
                  let agent = row["agent"]?.text,
                  let model = row["model"]?.text,
                  let prompt = row["prompt_version"]?.text,
                  let schema = row["schema_version"]?.text,
                  let inputHash = row["input_hash"]?.text,
                  let statusRaw = row["status"]?.text,
                  let status = AIRun.Status(rawValue: statusRaw),
                  let startedRaw = row["started_at"]?.text,
                  let started = ISO8601.date(from: startedRaw) else { return nil }
            return AIRun(
                id: id, agent: agent, model: model,
                modelVersion: row["model_version"]?.text,
                promptVersion: prompt, schemaVersion: schema,
                inputHash: inputHash,
                outputHash: row["output_hash"]?.text,
                status: status, error: row["error"]?.text,
                startedAt: started,
                completedAt: row["completed_at"]?.text.flatMap(ISO8601.date(from:)),
                agentRunID: row["agent_run_id"]?.text.flatMap(UUID.init(uuidString:))
            )
        }
    }
}

extension LedgerStore: BudgetSettingPort, MemoryWritingPort {
    /// 月度预算（updateBudget 动作承载；nil = 未设）。
    public func setMonthlyBudget(minor: Int64?) async throws {
        if let minor {
            try db.run(
                """
                INSERT INTO app_settings (key, value, updated_at) VALUES ('monthly_budget', ?, ?)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
                """,
                [.text(String(minor)), .text(ISO8601.string(from: Date()))]
            )
        } else {
            try db.run("DELETE FROM app_settings WHERE key = 'monthly_budget'")
        }
    }

    public func monthlyBudget() async throws -> Int64? {
        try db.rows("SELECT value FROM app_settings WHERE key = 'monthly_budget'")
            .first?["value"]?.text.flatMap(Int64.init)
    }

    /// updateMemory 动作的写入通道（是否放行由 ActionKernel 的 Learning Firewall 判定）。
    public func writeMemory(_ item: MemoryItem) async throws {
        _ = try await saveMemoryItem(item)
    }
}

extension LedgerStore: LedgerPort, MerchantDirectory, CategoryDirectory, BeneficiaryDirectory, LearningObserver {
    // MARK: - MerchantDirectory

    public func findMerchant(normalizedName: String) async throws -> MerchantRecord? {
        let rows = try db.rows(
            "SELECT m.id, m.name, m.normalized_name, m.default_category_id FROM merchants m WHERE m.normalized_name = ?",
            [.text(normalizedName)]
        )
        guard let row = rows.first,
              let idText = row["id"]?.text, let id = UUID(uuidString: idText),
              let name = row["name"]?.text else { return nil }
        let categoryID = row["default_category_id"]?.text.flatMap(UUID.init(uuidString:)).map(CategoryID.init)
        return MerchantRecord(
            id: MerchantID(id),
            name: name,
            normalizedName: row["normalized_name"]?.text ?? normalizedName,
            defaultCategoryID: categoryID
        )
    }

    /// 确认后学习 / 新商户建档。同一 normalized_name 只有一行，更新 default_category_id。
    @discardableResult
    public func upsertMerchant(name: String, categoryID: CategoryID?) async throws -> MerchantRecord {
        let normalized = MerchantNormalizer.normalize(name)
        if let existing = try await findMerchant(normalizedName: normalized) {
            if let categoryID {
                try db.run(
                    "UPDATE merchants SET default_category_id = ? WHERE id = ?",
                    [.text(categoryID.rawValue.uuidString), .text(existing.id.rawValue.uuidString)]
                )
            }
            return MerchantRecord(
                id: existing.id,
                name: existing.name,
                normalizedName: existing.normalizedName,
                defaultCategoryID: categoryID ?? existing.defaultCategoryID
            )
        }
        let record = MerchantRecord(name: name, normalizedName: normalized, defaultCategoryID: categoryID)
        try db.run(
            "INSERT INTO merchants (id, name, normalized_name, default_category_id) VALUES (?,?,?,?)",
            [
                .text(record.id.rawValue.uuidString), .text(name), .text(normalized),
                categoryID.map { .text($0.rawValue.uuidString) } ?? .null,
            ]
        )
        return record
    }

    // MARK: - CategoryDirectory

    public func findMerchant(id: MerchantID) async throws -> MerchantRecord? {
        let rows = try db.rows(
            "SELECT id, name, normalized_name, default_category_id FROM merchants WHERE id = ?",
            [.text(id.rawValue.uuidString)]
        )
        guard let row = rows.first, let name = row["name"]?.text else { return nil }
        return MerchantRecord(
            id: id,
            name: name,
            normalizedName: row["normalized_name"]?.text ?? "",
            defaultCategoryID: row["default_category_id"]?.text.flatMap(UUID.init(uuidString:)).map(CategoryID.init)
        )
    }

    /// 重命名分类（同名单向重名拒绝）。
    public func renameCategory(_ id: CategoryID, to newName: String) async throws {
        if let existing = try await findCategory(named: newName), existing.id != id {
            throw CategoryEditError.duplicateName(newName)
        }
        try db.run("UPDATE categories SET name = ? WHERE id = ?",
                   [.text(newName), .text(id.rawValue.uuidString)])
    }

    // MARK: - 关键词级学习（用户纠正 → 跨商户泛化）

    /// 全量读取学到的「词 → 分类」，按**关键词长度降序**（长的更具体，解析器同轮取最长）。
    ///
    /// 为什么全量读而不是按输入查库：词的数量级是几十~几百，冷启动一次读进内存即可；
    /// 而解析器需要"在候选里取最长命中"，逐条查库既慢又拿不到全局比较。
    public func fetchLearnedClassKeywords() async throws -> [(category: String, keyword: String)] {
        let rows = try db.rows("""
            SELECT k.keyword, c.name AS category_name
            FROM learned_category_keywords k
            JOIN categories c ON c.id = k.category_id
            ORDER BY LENGTH(k.keyword) DESC
            """)
        return rows.compactMap { row in
            guard let keyword = row["keyword"]?.text, let name = row["category_name"]?.text else { return nil }
            return (category: name, keyword: keyword)
        }
    }

    public func memorizeClass(
        keyword: String, categoryName: String, sourceMerchant: String?
    ) async throws {
        let normalized = MerchantNormalizer.normalize(keyword)
        guard !normalized.isEmpty else { return }
        // 分类不存在就建（与 ensureCategory 同口径：用户选了一个还没有的分类名）
        let category = try await ensureCategory(named: categoryName)
        try db.run("""
            INSERT INTO learned_category_keywords (keyword, category_id, source_merchant, learned_at, hit_count)
            VALUES (?,?,?,?,0)
            ON CONFLICT(keyword) DO UPDATE SET
                category_id = excluded.category_id,
                source_merchant = excluded.source_merchant,
                learned_at = excluded.learned_at
            """, [
                .text(normalized), .text(category.id.rawValue.uuidString),
                sourceMerchant.map { .text($0) } ?? .null,
                .text(ISO8601DateFormatter().string(from: Date())),
            ])
    }

    public func deleteLearnedClassKeyword(keyword: String) async throws {
        try db.run("DELETE FROM learned_category_keywords WHERE keyword = ?",
                   [.text(MerchantNormalizer.normalize(keyword))])
    }

    /// 删除分类的清理报告（界面据此如实告诉用户"顺带清掉了它的预算"）。
    public struct CategoryDeletionReport: Sendable, Equatable {
        public let transactionsMoved: Int
        public let budgetRemoved: Bool
    }

    /// 删除分类（PRD §7.3：该分类下交易移至「其他」）。
    ///
    /// 连带清理：**该分类的月度预算必须一起删掉**。
    /// `category_budgets.category_id` 在 schema 里没有外键（裸 TEXT 主键），
    /// 此前删分类会留下孤儿预算行——引擎照旧把那笔预算算进月度口径，
    /// 而界面上已没有这个分类可显示，等于"一笔看不见的预算在吃你的额度"。
    /// 预算不迁移到「其他」：那是用户对某个分类的意图，静默搬到别的分类是另一种失真。
    @discardableResult
    public func deleteCategory(_ id: CategoryID) async throws -> CategoryDeletionReport {
        guard let fallback = try await findCategory(named: CategoryFallback.name) else {
            // 此前这里复用 `accountNotFound(AccountID())` 并**现场造了一个随机账户 ID**——
            // 于是用户看到的是「删除分类失败：accountNotFound(386C2413-…)」：
            // 说的不是这件事，还带一串没人看得懂的 UUID。分类的问题就用分类的错误说。
            throw CategoryEditError.fallbackCategoryMissing
        }
        if fallback.id == id { return CategoryDeletionReport(transactionsMoved: 0, budgetRemoved: false) }
        // scalarInt 不支持绑定参数，这里用 rows 取计数
        let movedBefore = Int(try db.rows("SELECT COUNT(*) AS v FROM transactions WHERE category_id = ?",
                                          [.text(id.rawValue.uuidString)]).first?["v"]?.int ?? 0)
        let hadBudget = try !db.rows("SELECT 1 AS v FROM category_budgets WHERE category_id = ?",
                                     [.text(id.rawValue.uuidString)]).isEmpty
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.run("UPDATE transactions SET category_id = ? WHERE category_id = ?",
                       [.text(fallback.id.rawValue.uuidString), .text(id.rawValue.uuidString)])
            try db.run("UPDATE merchants SET default_category_id = ? WHERE default_category_id = ?",
                       [.text(fallback.id.rawValue.uuidString), .text(id.rawValue.uuidString)])
            // **拆分也要重指到「其他」**（第三季 R13）：`transaction_category_splits.category_id`
            // 是 NOT NULL 外键，不处理的话删分类直接 FOREIGN KEY 失败——用户根本删不掉
            // （带小票拆分的分类是最常见的情形）。重指口径与交易本身一致：那份并入「其他」；
            // 若该交易已有「其他」的一份，金额合并（PK 冲突用 UPSERT 消解），合计不变。
            try db.run("""
                INSERT INTO transaction_category_splits (transaction_id, category_id, amount_minor, item_names, created_at)
                SELECT transaction_id, ?, amount_minor, item_names, created_at
                FROM transaction_category_splits WHERE category_id = ?
                ON CONFLICT(transaction_id, category_id) DO UPDATE SET
                    amount_minor = amount_minor + excluded.amount_minor
                """, [.text(fallback.id.rawValue.uuidString), .text(id.rawValue.uuidString)])
            try db.run("DELETE FROM transaction_category_splits WHERE category_id = ?",
                       [.text(id.rawValue.uuidString)])
            // **学到的关键词删掉而不是迁到「其他」**：那条词是用户对"这个分类"的纠正，
            // 分类都删了，把它映射到「其他」会让以后所有含这个词的交易都被归进其他——
            // 静默的错误归类比"没学到"更糟。删掉，让系统重新学。
            try db.run("DELETE FROM learned_category_keywords WHERE category_id = ?",
                       [.text(id.rawValue.uuidString)])
            try db.run("DELETE FROM category_budgets WHERE category_id = ?",
                       [.text(id.rawValue.uuidString)])
            try db.run("DELETE FROM categories WHERE id = ?",
                       [.text(id.rawValue.uuidString)])
            // 分类删除会改写交易的 category_id → 内容变了，版本必须推进
            // （否则以版本为键的缓存/报表继续用旧判定；审计 A-12/A-22）。
            _ = try advanceLedgerVersionLocked()
            _ = try advanceAnalysisVersionLocked()
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
        return CategoryDeletionReport(transactionsMoved: movedBefore, budgetRemoved: hadBudget)
    }

    /// 设默认账户：先清空其他默认，再置位（唯一默认不变量）。
    public func setDefaultAccount(_ id: AccountID) async throws {
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.run("UPDATE accounts SET is_default = 0")
            try db.run("UPDATE accounts SET is_default = 1, updated_at = ? WHERE id = ?",
                       [.text(ISO8601.string(from: Date())), .text(id.rawValue.uuidString)])
            _ = try advanceLedgerVersionLocked()
            _ = try advanceAnalysisVersionLocked()
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    /// 重命名账户。
    public func renameAccount(_ id: AccountID, to newName: String) async throws {
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.run("UPDATE accounts SET name = ?, updated_at = ? WHERE id = ?",
                       [.text(newName), .text(ISO8601.string(from: Date())), .text(id.rawValue.uuidString)])
            if db.changes > 0 {
                _ = try advanceLedgerVersionLocked()
                _ = try advanceAnalysisVersionLocked()
            }
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    /// 期初余额（onboarding / 用户在「我的」里改期初）：更新 `initial_balance_minor`。
    /// **不产生经济事件**——期初是余额重放的起点（FinancialStateEngine 从它起算），
    /// 改它 = 改所有余额的基准；和 renameAccount 一样 bump ledger 版本触发下游重算。
    public func setInitialBalance(accountID: AccountID, minor: Int64) async throws {
        guard minor >= 0 else { throw LedgerError.invalidAmount }
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.run("UPDATE accounts SET initial_balance_minor = ?, updated_at = ? WHERE id = ?",
                       [.int(minor), .text(ISO8601.string(from: Date())), .text(accountID.rawValue.uuidString)])
            if db.changes > 0 {
                _ = try advanceLedgerVersionLocked()
                _ = try advanceAnalysisVersionLocked()
            }
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    /// 单笔交易元数据修正（分类/备注——金额与方向不可就地改：改金额 = 删除重记，
    /// 保持 Ledger 不变量；Correction 对象属 Sprint 97 缺环的后续实现）。
    /// **单事务**批量更新（审计 P0：批量操作不允许半成功）。
    /// 原先执行器逐条调单条接口、失败后手动回滚——回滚本身可能失败且被 try? 吞掉。
    /// 现在一个 BEGIN IMMEDIATE 里全部生效或全部不动；分析版本同样只推进一次。
    public func updateTransactionMetadataBatch(
        _ updates: [TransactionMetadataUpdate]
    ) async throws {
        guard !updates.isEmpty else { return }
        try db.execute("BEGIN IMMEDIATE")
        do {
            var changed = 0
            for update in updates {
                try db.run(
                    "UPDATE transactions SET category_id = ?, note = ?, updated_at = ? WHERE id = ?",
                    [
                        update.categoryID.map { .text($0.rawValue.uuidString) } ?? .null,
                        update.note.map { .text($0) } ?? .null,
                        .text(ISO8601.string(from: Date())),
                        .text(update.id.rawValue.uuidString),
                    ]
                )
                changed += db.changes
            }
            if changed > 0 { _ = try advanceAnalysisVersionLocked() }
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    public func updateTransactionMetadata(_ id: TransactionID, categoryID: CategoryID?, note: String?) async throws {
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.run(
                "UPDATE transactions SET category_id = ?, note = ?, updated_at = ? WHERE id = ?",
                [
                    categoryID.map { .text($0.rawValue.uuidString) } ?? .null,
                    note.map { .text($0) } ?? .null,
                    .text(ISO8601.string(from: Date())),
                    .text(id.rawValue.uuidString),
                ]
            )
            // **刻意不推进 Ledger 版本**：版本表示"金融事实"（金额/方向/账户），
            // 分类与备注是描述性元数据，不动余额也不动重放结果。
            // 既有契约（GapCloseTests.testR14）明确守卫了这一点；
            // 但"看的东西变了"要能让分析/缓存失效 → 推进**分析版本**（A-12/A-22）。
            if db.changes > 0 { _ = try advanceAnalysisVersionLocked() }
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    /// 改写一笔交易的**报销状态**（`.pending` → `.received` / `.writtenOff`）。
    ///
    /// 刻意**不**改金额、不产生事件：报销状态是这笔支出的属性，不是新的事实。
    public func setReimbursement(transactionID: TransactionID, status: ReimbursementStatus) async throws {
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.run(
                "UPDATE transactions SET reimbursement = ?, updated_at = ? WHERE id = ?",
                [
                    .text(status.rawValue),
                    .text(ISO8601.string(from: Date())),
                    .text(transactionID.rawValue.uuidString),
                ]
            )
            // 报销状态同样是**属性**（不产生事件、不动余额）→ 不推进金融版本，
            // 与 updateTransactionMetadata 同一契约；但分析版本要推进。
            if db.changes > 0 { _ = try advanceAnalysisVersionLocked() }
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    // MARK: - 单笔汇率校正（U5）

    /// 校正外币交易的效应金额（银行实际入账 ≠ 中间价折算时）。
    ///
    /// 同时更新三处，保持账本一致性（INV-01）：
    /// 1. `transactions.corrected_effect_amount_minor`（统计层用）
    /// 2. `economic_effects.amount_minor`（余额重放用——不改这里，余额与统计会分叉）
    /// 3. 推进金融版本（效应金额变了 = 账本事实变了）
    ///
    /// 审计链如实记录两套数字：中间价折算 vs 银行实际入账。
    public func correctEffectAmount(
        transactionID: TransactionID, correctedMinor: Int64
    ) async throws {
        guard correctedMinor > 0 else {
            throw LedgerError.invariantViolation("校正金额必须为正")
        }
        try db.execute("BEGIN IMMEDIATE")
        do {
            // 1. 更新交易行
            try db.run(
                "UPDATE transactions SET corrected_effect_amount_minor = ?, updated_at = ? WHERE id = ?",
                [.int(correctedMinor), .text(ISO8601.string(from: Date())), .text(transactionID.rawValue.uuidString)]
            )
            guard db.changes > 0 else {
                try db.execute("ROLLBACK")
                throw LedgerError.invariantViolation("找不到这笔交易：\(transactionID.rawValue.uuidString)")
            }
            // 2. 更新经济效应（余额重放的唯一来源）
            try db.run(
                """
                UPDATE economic_effects SET amount_minor = ?
                WHERE event_id IN (SELECT id FROM economic_events WHERE transaction_id = ?)
                  AND amount_minor > 0
                """,
                [.int(correctedMinor), .text(transactionID.rawValue.uuidString)]
            )
            // 3. 推进金融版本（效应金额变了 = 账本事实变了，余额要重放）
            _ = try advanceLedgerVersionLocked()
            // 审计
            try Self.insertAuditRow(db, .init(
                actorType: .user, actorID: nil, actionType: .correctEffectAmount,
                targetType: "transaction", targetID: transactionID.rawValue.uuidString,
                result: "fx_corrected effect=\(correctedMinor)", createdAt: Date()
            ))
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    /// **报销冲抵一条龙**：找出这笔报销最可能冲抵的待报销支出 → 把它标成已报销 → 记下关系链。
    ///
    /// 为什么合成一个入口：这三步是**一个语义动作**（"这笔钱回来了，是还我那笔垫款"）。
    /// 拆成三个端口方法会让调用方各自实现一遍匹配逻辑——那正是"同一件事多份实现"的老毛病。
    /// 匹配放在存储层是因为这里本来就要读全部交易，不必再多开一条端口。
    ///
    /// 返回被冲抵那笔的 ID；没有可冲抵的支出时返回 nil（那就只是一笔普通退款，不硬连）。
    @discardableResult
    public func linkReimbursement(
        refundTransactionID: TransactionID,
        amountMinor: Int64,
        currency: CurrencyCode,
        subjectKeywords: [String],
        reason: String?
    ) async throws -> TransactionID? {
        // **幂等**：这笔退款已经连过 → 返回原目标，绝不产生第二条关系链
        // （此前重试会再匹配一次、再写一条关系，同一笔支出被"冲抵两次"）。
        if let existing = try existingReimbursementLink(for: refundTransactionID) {
            return existing
        }

        let all = try await fetchTransactions()
        // 退款交易本身要有效（未作废），否则不该产生任何冲抵关系
        guard let refund = all.first(where: { $0.id == refundTransactionID }),
              refund.financialStatus == .active else { return nil }
        guard let target = ReimbursementMatcher.bestMatch(
            forReimbursementMinor: amountMinor, keywords: subjectKeywords,
            candidates: all, currency: currency
        ) else { return nil }

        try db.execute("BEGIN IMMEDIATE")
        do {
            // **事务内复核**：匹配发生在事务外，这中间目标可能被并发改掉（作废/已被别的退款冲抵）。
            // 拿旧匹配结果直接写，就是"连错一笔 → 两笔账都错"。
            guard let lockedTarget = try fetchTransactionLocked(target.id) else {
                try db.execute("ROLLBACK")
                return nil
            }
            let alreadyAllocated = lockedTarget.reimbursement == .received
                ? lockedTarget.amount.minorUnits : 0
            // 分配规则统一走 Domain（币种/超额/自连/非支出/已冲抵都拒绝）
            try RefundAllocationPolicy.validate(
                refundAmountMinor: amountMinor, refundCurrency: currency,
                refundTransactionID: refundTransactionID,
                original: lockedTarget, alreadyAllocatedMinor: alreadyAllocated
            )

            // 到账（哪怕只报了一部分）就不再是「还没报下来」——`.pending` 的语义是
            // "等着报"，差额属于自付部分，不是待报销。金额由关系链如实记录（见下）。
            try db.run(
                "UPDATE transactions SET reimbursement = ?, updated_at = ? WHERE id = ?",
                [.text(ReimbursementStatus.received.rawValue), .text(ISO8601.string(from: Date())),
                 .text(lockedTarget.id.rawValue.uuidString)]
            )
            let relation = TransactionRelation(
                fromTransactionID: refundTransactionID,
                toTransactionID: lockedTarget.id,
                type: .reimbursementLink,
                // 记下本次冲抵金额：一笔支出可能被多次部分冲抵，只有金额能还原"还差多少"
                reason: reason ?? "本次冲抵 \(amountMinor)",
                createdAt: Date()
            )
            try db.run(
                "INSERT INTO transaction_relations (id,from_transaction_id,to_transaction_id,relation_type,reason,created_at) VALUES (?,?,?,?,?,?)",
                [
                    .text(relation.id.uuidString),
                    .text(refundTransactionID.rawValue.uuidString),
                    .text(lockedTarget.id.rawValue.uuidString),
                    .text(TransactionRelationType.reimbursementLink.rawValue),
                    // 用关系对象上的 reason（已补上本次冲抵金额），而不是入参
                    relation.reason.map { .text($0) } ?? .null,
                    .text(ISO8601.string(from: relation.createdAt)),
                ]
            )
            // **内容变了，版本必须推进**（与 restore/记账同一规则）：
            // 否则以版本为键的缓存/快照/Widget 会继续用旧判定。
            _ = try advanceLedgerVersionLocked()
            try db.execute("COMMIT")
            return lockedTarget.id
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    // MARK: - 原子读快照（A-24）

    /// 一次**一致读**：账户 / 交易 / 分类 / 标签 / 版本来自同一个读事务。
    ///
    /// 为什么不能各读各的（审计 A-24）：此前 refresh 分五次读，**版本最后读**。
    /// 若期间有一次写入，就会出现"内容还是旧的、版本已经是新的"——
    /// 于是以版本为键的缓存/Widget 认为"数据已更新"，拿旧内容当新内容用。
    /// 反过来（先读版本）则会"版本旧、内容新"，同样错。
    ///
    /// 现在整体包在 `BEGIN DEFERRED` 里：WAL 模式下获得一个一致的读快照，
    /// 内容与版本必然对应同一次提交状态。
    public func readLedgerSnapshot() async throws -> LedgerReadSnapshot {
        try db.execute("BEGIN DEFERRED")
        do {
            let accounts = try await fetchAccounts()
            let transactions = try await fetchTransactions()
            let categories = try await fetchCategories()
            let tags = try await fetchBeneficiaryTags()
            let events = try fetchEventsLocked()   // 同步：同读事务内
            let version = try await currentLedgerVersion()
            let generation = try db.scalarInt(
                "SELECT ledger_generation AS v FROM ledger_metadata WHERE id = 1"
            ) ?? 0
            let analysisVersion = try db.scalarInt(
                "SELECT analysis_version AS v FROM ledger_metadata WHERE id = 1"
            ) ?? 0
            try db.execute("COMMIT")
            return LedgerReadSnapshot(
                accounts: accounts, transactions: transactions,
                categories: categories, beneficiaryTags: tags, events: events,
                ledgerVersion: version, ledgerGeneration: generation,
                analysisVersion: analysisVersion
            )
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    /// 这笔退款已连到哪笔支出（nil = 还没连）。
    private func existingReimbursementLink(for refundTransactionID: TransactionID) throws -> TransactionID? {
        let rows = try db.rows(
            "SELECT to_transaction_id AS v FROM transaction_relations WHERE from_transaction_id = ? AND relation_type = ? LIMIT 1",
            [.text(refundTransactionID.rawValue.uuidString),
             .text(TransactionRelationType.reimbursementLink.rawValue)]
        )
        guard let text = rows.first?["v"]?.text, let uuid = UUID(uuidString: text) else { return nil }
        return TransactionID(uuid)
    }

    /// 存一笔交易的**分类拆分**（购物小票：一笔支付 × 多个分类）。
    ///
    /// **强制合计约束**（这是本方法存在的全部意义）：splits 合计必须等于交易金额（容差 1 分），
    /// 否则抛 `LedgerError.splitTotalMismatch` 并且**不写**。
    ///
    /// 为什么宁可不写：明细合计与交易金额不等，分类报表与账本总额就成了两套对不上的数字。
    /// 用户终会发现对不上，然后不再信任何一边——那比"没拆分"严重得多。
    /// 调用方应把这种失败当成"退回单一分类"，而不是把错误抛给用户。
    public func saveCategorySplits(
        transactionID: TransactionID, splits: [CategorySplit]
    ) async throws {
        guard !splits.isEmpty else {
            // 空拆分 = 清空（例如用户改成单一分类）
            try db.run("DELETE FROM transaction_category_splits WHERE transaction_id = ?",
                       [.text(transactionID.rawValue.uuidString)])
            return
        }
        guard let transaction = try await fetchTransaction(transactionID) else {
            throw LedgerError.unknownTransaction(transactionID.rawValue)
        }
        // 尾差先吸收到最大的一份，再看是否满足硬规则
        let balanced = CategorySplitRule.balancingResidual(
            splits: splits, transactionTotalMinor: transaction.amount.minorUnits
        )
        guard CategorySplitRule.isConsistent(
            splits: balanced, transactionTotalMinor: transaction.amount.minorUnits
        ) else {
            let sum = balanced.reduce(0) { $0 + $1.amountMinor }
            throw LedgerError.splitTotalMismatch(expected: transaction.amount.minorUnits, actual: sum)
        }

        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.run("DELETE FROM transaction_category_splits WHERE transaction_id = ?",
                       [.text(transactionID.rawValue.uuidString)])
            for split in balanced {
                try db.run(
                    """
                    INSERT INTO transaction_category_splits
                      (transaction_id, category_id, amount_minor, item_names, created_at)
                    VALUES (?,?,?,?,?)
                    """,
                    [
                        .text(transactionID.rawValue.uuidString),
                        .text(split.categoryID.rawValue.uuidString),
                        .int(split.amountMinor),
                        split.itemNames.isEmpty ? .null : .text(split.itemNames.joined(separator: "|")),
                        .text(ISO8601.string(from: Date())),
                    ]
                )
            }
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    /// 读一笔交易的分类拆分（空 = 没拆，走 `category_id`）。
    public func fetchCategorySplits(transactionID: TransactionID) async throws -> [CategorySplit] {
        try db.rows(
            """
            SELECT category_id, amount_minor, item_names FROM transaction_category_splits
            WHERE transaction_id = ? ORDER BY amount_minor DESC
            """,
            [.text(transactionID.rawValue.uuidString)]
        ).compactMap { row in
            guard let raw = row["category_id"]?.text, let uuid = UUID(uuidString: raw) else { return nil }
            return CategorySplit(
                categoryID: CategoryID(uuid),
                amountMinor: row["amount_minor"]?.int ?? 0,
                itemNames: (row["item_names"]?.text ?? "").split(separator: "|").map(String.init)
            )
        }
    }

    // MARK: 学习观察（自学习/自进化的进料口）

    /// 记一条学习观察。
    ///
    /// **失败绝不能影响记账**：观察是旁路。所以调用方一律 `try?`，
    /// 而这里只负责"尽力写进去"。丢一条观察最多是学得慢一点，不会让任何账目出错。
    public func recordLearningEvent(_ event: LearningEvent) async throws {
        do {
            try insertLearningEventRow(event)
        } catch {
            // **写失败不能丢信号**（审计 P1-3）：先尽力落进 outbox 待重试，
            // 再把原错误抛给调用方（记账本身不受影响，但调用方应当知道学习没写进去）。
            do {
                try enqueueLearningOutbox(event, error: error)
            } catch {
                // 连 outbox 都写不进（磁盘满/库损坏）——这时只剩日志这一条线索。
                YuzhangLog.warning("学习事件与 outbox 均写入失败：\(error)")
            }
            throw error
        }
    }

    /// 实际写 `learning_events` 行（编码失败必须抛错，不能写成空 changes）。
    private func insertLearningEventRow(_ event: LearningEvent) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // 修前这里是 `(try? encoder.encode(...)) ?? Data("[]")`：
        // 编码失败会被写成"没有任何字段变化"的事件——看起来成功，实际什么都没学到。
        let changesData = try encoder.encode(event.changes)
        guard let changesJSON = String(data: changesData, encoding: .utf8) else {
            throw DatabaseError.executionFailed(sql: "learning_events", message: "changes 编码不是 UTF-8")
        }
        let (kind, value) = Self.subjectColumns(event.subject)
        try db.run(
            """
            INSERT OR REPLACE INTO learning_events
              (id, occurred_at, subject_kind, subject_value, changes_json, provenance, modality)
            VALUES (?,?,?,?,?,?,?)
            """,
            [
                .text(event.id.uuidString),
                .text(ISO8601.string(from: event.occurredAt)),
                .text(kind),
                value.map { .text($0) } ?? .null,
                .text(changesJSON),
                .text(event.provenance.rawValue),
                .text(event.modality.rawValue),
            ]
        )
    }

    // MARK: - 学习 Outbox（P1-3：失败可重试，不丢信号）

    /// 待重试的学习事件条数（0 = 没有积压）。
    public func pendingLearningOutboxCount() async throws -> Int {
        try db.scalarInt("SELECT COUNT(*) AS v FROM learning_outbox").map(Int.init) ?? 0
    }

    /// 把一条学习事件放进 outbox 待重试（同一 event id 只会有一行）。
    func enqueueLearningOutbox(_ event: LearningEvent, error: Error? = nil) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let payload = String(data: try encoder.encode(event), encoding: .utf8) ?? "{}"
        try db.run(
            """
            INSERT OR REPLACE INTO learning_outbox (id, payload, created_at, attempts, last_error)
            VALUES (?,?,?,?,?)
            """,
            [
                .text(event.id.uuidString),
                .text(payload),
                .text(ISO8601.string(from: Date())),
                .int(0),
                error.map { .text(String(describing: $0)) } ?? .null,
            ]
        )
    }

    /// 重试 outbox：成功写入的学习事件被移除；失败则累加 attempts 并留痕，**保留待下次重试**。
    /// - Returns: 本次成功写入的条数。
    @discardableResult
    public func drainLearningOutbox(limit: Int = 100) async throws -> Int {
        let rows = try db.rows(
            "SELECT id, payload FROM learning_outbox ORDER BY created_at LIMIT ?",
            [.int(Int64(limit))]
        )
        guard !rows.isEmpty else { return 0 }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var applied = 0
        for row in rows {
            guard let id = row["id"]?.text, let payload = row["payload"]?.text else { continue }
            do {
                guard let data = payload.data(using: .utf8) else {
                    throw DatabaseError.executionFailed(sql: "learning_outbox", message: "payload 不是 UTF-8")
                }
                let event = try decoder.decode(LearningEvent.self, from: data)
                try insertLearningEventRow(event)
                try db.run("DELETE FROM learning_outbox WHERE id = ?", [.text(id)])
                applied += 1
            } catch {
                try db.run(
                    "UPDATE learning_outbox SET attempts = attempts + 1, last_error = ? WHERE id = ?",
                    [.text(String(describing: error)), .text(id)]
                )
            }
        }
        return applied
    }

    private static func subjectColumns(_ subject: LearningEvent.Subject) -> (String, String?) {
        switch subject {
        case .transaction(let id): return ("transaction", id.uuidString)
        case .merchant(let name): return ("merchant", name)
        case .category(let name): return ("category", name)
        case .utterance: return ("utterance", nil)
        }
    }

    public func fetchLearningEvents(since: Date?, limit: Int = 5_000) async throws -> [LearningEvent] {
        let rows: [[String: SQLiteValue]]
        if let since {
            rows = try db.rows(
                """
                SELECT * FROM learning_events WHERE occurred_at >= ? ORDER BY occurred_at DESC LIMIT ?
                """,
                [.text(ISO8601.string(from: since)), .int(Int64(limit))]
            )
        } else {
            rows = try db.rows(
                "SELECT * FROM learning_events ORDER BY occurred_at DESC LIMIT ?", [.int(Int64(limit))]
            )
        }
        let decoder = JSONDecoder()
        return rows.compactMap { row in
            guard let idText = row["id"]?.text, let id = UUID(uuidString: idText),
                  let atText = row["occurred_at"]?.text, let at = ISO8601.date(from: atText),
                  let kind = row["subject_kind"]?.text,
                  let changesText = row["changes_json"]?.text,
                  let provenance = row["provenance"]?.text.flatMap(LearningEvent.Provenance.init(rawValue:)),
                  let modality = row["modality"]?.text.flatMap(LearningEvent.Modality.init(rawValue:))
            else { return nil }
            let subject: LearningEvent.Subject
            switch kind {
            case "transaction":
                guard let value = row["subject_value"]?.text, let uuid = UUID(uuidString: value) else { return nil }
                subject = .transaction(uuid)
            case "merchant": subject = .merchant(row["subject_value"]?.text ?? "")
            case "category": subject = .category(row["subject_value"]?.text ?? "")
            default: subject = .utterance
            }
            let changes = (try? decoder.decode([FieldChange].self, from: Data(changesText.utf8))) ?? []
            return LearningEvent(
                id: id, occurredAt: at, subject: subject, changes: changes,
                provenance: provenance, modality: modality
            )
        }
    }

    public func recordLearningApplication(_ application: LearningApplication) async throws {
        try db.run(
            """
            INSERT OR REPLACE INTO learning_applications
              (insight_id, applied_at, action_json, target, measured_field, measured_modality, reverted_at)
            VALUES (?,?,?,?,?,?,?)
            """,
            [
                .text(application.insightID),
                .text(ISO8601.string(from: application.appliedAt)),
                .text(application.actionJSON),
                .real(application.target),
                application.measuredField.map { .text($0) } ?? .null,
                application.measuredModality.map { .text($0.rawValue) } ?? .null,
                application.revertedAt.map { .text(ISO8601.string(from: $0)) } ?? .null,
            ]
        )
    }

    public func fetchLearningApplications() async throws -> [LearningApplication] {
        try db.rows("SELECT * FROM learning_applications ORDER BY applied_at DESC").compactMap { row -> LearningApplication? in
            guard let insightID = row["insight_id"]?.text,
                  let atText = row["applied_at"]?.text, let at = ISO8601.date(from: atText),
                  let actionJSON = row["action_json"]?.text else { return nil }
            let reverted = row["reverted_at"]?.text.flatMap(ISO8601.date(from:))
            return LearningApplication(
                insightID: insightID, appliedAt: at, actionJSON: actionJSON,
                target: row["target"]?.real ?? 0,
                measuredField: row["measured_field"]?.text,
                measuredModality: row["measured_modality"]?.text
                    .flatMap(LearningEvent.Modality.init(rawValue:)),
                revertedAt: reverted
            )
        }
    }

    /// 清空学习数据（观察 + 应用记录）。**不动账本任何一笔**——
    /// "让系统忘掉学到的"与"删掉记账"是两件事，必须分开。
    public func clearLearningData() async throws {
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.execute("DELETE FROM learning_events")
            try db.execute("DELETE FROM learning_applications")
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    public func markLearningApplicationReverted(insightID: String, at date: Date) async throws {
        try db.run(
            "UPDATE learning_applications SET reverted_at = ? WHERE insight_id = ?",
            [.text(ISO8601.string(from: date)), .text(insightID)]
        )
    }

    /// 身份标签：全量（按 sort_order）。
    public func fetchBeneficiaryTags() async throws -> [BeneficiaryTag] {
        try db.rows("SELECT id, name, sort_order FROM beneficiary_tags ORDER BY sort_order, name").compactMap { row in
            guard let raw = row["id"]?.text, let id = BeneficiaryTagID(string: raw),
                  let name = row["name"]?.text else { return nil }
            return BeneficiaryTag(id: id, name: name, sortOrder: Int(row["sort_order"]?.int ?? 0))
        }
    }

    /// 按名取，没有就建。同名靠 UNIQUE 约束兜底（并发下重复插入会失败，这里吞掉并重查）。
    @discardableResult
    public func ensureBeneficiaryTag(named: String) async throws -> BeneficiaryTag {
        let trimmed = named.trimmingCharacters(in: .whitespacesAndNewlines)
        // 空名必须在**入口**拒绝：它会在界面上显示成一个空白行，用户既看不懂也选不中。
        guard !trimmed.isEmpty else { throw BeneficiaryTagError.emptyName }
        if let existing = try await fetchBeneficiaryTags().first(where: { $0.name == trimmed }) {
            return existing
        }
        let nextOrder = Int64((try? await fetchBeneficiaryTags().count) ?? 0)
        let tag = BeneficiaryTag(name: trimmed, sortOrder: Int(nextOrder))
        do {
            try db.run(
                "INSERT INTO beneficiary_tags (id, name, sort_order) VALUES (?,?,?)",
                [.text(tag.id.rawValue.uuidString), .text(trimmed), .int(nextOrder)]
            )
        } catch {
            // 并发下另一个路径刚建过 → 重查即可，不算失败
            if let existing = try await fetchBeneficiaryTags().first(where: { $0.name == trimmed }) {
                return existing
            }
            throw error
        }
        return tag
    }

    /// 改名（同一个 ID，引用不变）。
    ///
    /// 拒绝改成**已存在**的名字：否则报表里会出现两行同名标签，用户无法分辨。
    /// 账目引用的是 ID，所以改名后历史账目自动跟着新名字——不需要回填。
    public func renameBeneficiaryTag(id: BeneficiaryTagID, to newName: String) async throws {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BeneficiaryTagError.emptyName }
        let all = try await fetchBeneficiaryTags()
        guard all.contains(where: { $0.id == id }) else { throw BeneficiaryTagError.notFound }
        if all.contains(where: { $0.id != id && $0.name == trimmed }) {
            throw BeneficiaryTagError.nameTaken(trimmed)
        }
        try db.run(
            "UPDATE beneficiary_tags SET name = ? WHERE id = ?",
            [.text(trimmed), .text(id.rawValue.uuidString)]
        )
    }

    /// 删除标签。**账目一笔都不能丢**——只是回到「未归属」。
    ///
    /// 这是"删标签"与"删账目"的分界线：标签只是归属，删它不该让任何支出消失。
    /// 返回是否真的删到了（不存在时返回 false，而不是静默成功）。
    @discardableResult
    public func deleteBeneficiaryTag(id: BeneficiaryTagID) async throws -> Bool {
        let before = try await fetchBeneficiaryTags().count
        try db.execute("BEGIN IMMEDIATE")
        do {
            // 先把引用清掉：SQLite 的外键在这里是 REFERENCES 而非级联，
            // 留着悬空 ID 会让报表把支出算进一个已经不存在的标签。
            try db.run("UPDATE transactions SET beneficiary_tag_id = NULL WHERE beneficiary_tag_id = ?",
                       [.text(id.rawValue.uuidString)])
            try db.run("DELETE FROM beneficiary_tags WHERE id = ?", [.text(id.rawValue.uuidString)])
            // 归属口径变了（这些交易的"给谁花的"从标签变成未归属）→ 版本必须推进，
            // 否则以版本为键的快照/派生视图继续把支出算进一个已不存在的标签
            // （与分类删除同一条纪律，第三季 R14 发现这里漏了）。
            _ = try advanceLedgerVersionLocked()
            _ = try advanceAnalysisVersionLocked()
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
        return before != (try? await fetchBeneficiaryTags().count)
    }

    /// 标签按**用量**排序（次数降序；没用过的排最后）。
    ///
    /// 为什么按用量：选择器里常用的排前面才顺手；而没用过的标签排在最后，
    /// 也不会被删掉（用户可能刚建好准备用）。
    public func beneficiaryTagsByUsage() async throws -> [BeneficiaryTag] {
        let counts = try db.rows("""
            SELECT beneficiary_tag_id, COUNT(*) AS n FROM transactions
            WHERE beneficiary_tag_id IS NOT NULL AND financial_status = 'active'
            GROUP BY beneficiary_tag_id
            """).reduce(into: [String: Int]()) { result, row in
            guard let id = row["beneficiary_tag_id"]?.text else { return }
            result[id] = Int(row["n"]?.int ?? 0)
        }
        return try await fetchBeneficiaryTags().sorted { lhs, rhs in
            let left = counts[lhs.id.rawValue.uuidString] ?? 0
            let right = counts[rhs.id.rawValue.uuidString] ?? 0
            // 次数相同回到 sort_order，保证顺序稳定（不稳定排序会让界面每次刷新都跳）
            return left == right ? lhs.sortOrder < rhs.sortOrder : left > right
        }
    }

    /// 改写一笔交易的归属。**不动金额、不产生事件**：归属是这笔的属性，不是新的事实。
    public func setBeneficiary(transactionID: TransactionID, tagID: BeneficiaryTagID?) async throws {
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.run(
                "UPDATE transactions SET beneficiary_tag_id = ?, updated_at = ? WHERE id = ?",
                [
                    tagID.map { .text($0.rawValue.uuidString) } ?? .null,
                    .text(ISO8601.string(from: Date())),
                    .text(transactionID.rawValue.uuidString),
                ]
            )
            // 归属是交易行上的内容：改了就要推进版本（与记账/恢复/冲抵同一规则），
            // 否则以版本为键的缓存/快照/Widget 会继续用旧判定。
            // 但 0 行受影响（交易不存在）不推进——不制造一次"内容变了"的假象。
            if db.changes > 0 {
                _ = try advanceLedgerVersionLocked()
                _ = try advanceAnalysisVersionLocked()
            }
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    /// 恢复个人化数据（事务内调用）。返回成功恢复的项数。
    ///
    /// 三类都按**名字**重连：备份里的分类/标签 ID 是旧设备的随机 UUID，本机不可能相同。
    /// 单条失败**不中断整体**（记进报告由调用方呈现），因为"恢复 2 个标签失败"
    /// 不该阻止"另外 20 条学到的词"回来。
    /// **同步**恢复个人化数据（A-16）：分类 ID 已由调用方在写事务**之前**解析好，
    /// 这里只做 SQL。写事务内一旦出现 `await`，同一连接上的其它写调用就可能落进未提交事务。
    private func restorePersonalizationLocked(
        _ payload: BackupPersonalization, categoryIDs: [String: CategoryID]
    ) throws -> Int {
        var restored = 0
        // 1) 标签在**调用方**已提前建好（必须早于交易插入，见 `restoreBackup`），这里只计数。
        restored += payload.beneficiaryTags.count
        // 2) 学到的词（分类 ID 已解析好）
        for keyword in payload.learnedKeywords {
            guard let categoryID = categoryIDs[keyword.categoryName] else { continue }
            try db.run(
                """
                INSERT INTO learned_category_keywords (keyword, category_id, source_merchant, learned_at, hit_count)
                VALUES (?,?,?,?,0)
                ON CONFLICT(keyword) DO UPDATE SET category_id = excluded.category_id
                """,
                [
                    .text(keyword.keyword), .text(categoryID.rawValue.uuidString),
                    keyword.sourceMerchant.map { .text($0) } ?? .null,
                    .text(ISO8601.string(from: Date())),
                ]
            )
            restored += 1
        }
        // 3) 小票拆分（用**幂等键**找交易：换机后交易 ID 变了，幂等键是内容派生的、稳定）
        for split in payload.categorySplits {
            // 拆分带的是**源设备的交易 UUID**。新库里那笔交易的 ID 就是它自己
            // （恢复时沿用备份里的 ID，见 restoreBackup 的交易插入），所以直接查即可。
            let transactionID = TransactionID(split.transactionID)
            guard !(try db.rows("SELECT 1 FROM transactions WHERE id = ?",
                                 [.text(transactionID.rawValue.uuidString)])).isEmpty,
                  let categoryID = categoryIDs[split.categoryName]
            else { continue }
            try db.run(
                """
                INSERT INTO transaction_category_splits
                  (transaction_id, category_id, amount_minor, item_names, created_at)
                VALUES (?,?,?,?,?)
                ON CONFLICT(transaction_id, category_id) DO UPDATE SET amount_minor = excluded.amount_minor
                """,
                [
                    .text(transactionID.rawValue.uuidString), .text(categoryID.rawValue.uuidString),
                    .int(split.amountMinor),
                    split.itemNames.isEmpty ? .null : .text(split.itemNames.joined(separator: "|")),
                    .text(ISO8601.string(from: Date())),
                ]
            )
            restored += 1
        }
        return restored
    }

    /// 组装**备份用的个人化数据**（标签 / 学到的词 / 小票拆分）。
    ///
    /// 全部按**名字**导出：分类、标签、交易都是随机 UUID，换机后新库不可能有同样的 ID。
    /// 拆分用**幂等键**关联交易——它是内容派生的、跨设备稳定（恢复时正是靠它去重）。
    public func personalizationPayload() async throws -> BackupPersonalization {
        let tags = try await fetchBeneficiaryTags().map {
            BackupBeneficiaryTag(id: $0.id.rawValue, name: $0.name, sortOrder: $0.sortOrder)
        }
        let keywords = try db.rows("""
            SELECT k.keyword, k.source_merchant, c.name AS category_name
            FROM learned_category_keywords k JOIN categories c ON k.category_id = c.id
            """).compactMap { row -> BackupLearnedKeyword? in
            guard let keyword = row["keyword"]?.text,
                  let categoryName = row["category_name"]?.text else { return nil }
            return BackupLearnedKeyword(
                keyword: keyword, categoryName: categoryName,
                sourceMerchant: row["source_merchant"]?.text
            )
        }
        let splits = try db.rows("""
            SELECT t.id AS transaction_id, c.name AS category_name, s.amount_minor, s.item_names
            FROM transaction_category_splits s
            JOIN transactions t ON t.id = s.transaction_id
            JOIN categories c ON c.id = s.category_id
            """).compactMap { row -> BackupCategorySplit? in
            guard let transactionID = row["transaction_id"]?.text.flatMap(UUID.init(uuidString:)),
                  let categoryName = row["category_name"]?.text else { return nil }
            return BackupCategorySplit(
                transactionID: transactionID, categoryName: categoryName,
                amountMinor: row["amount_minor"]?.int ?? 0,
                itemNames: (row["item_names"]?.text ?? "").split(separator: "|").map(String.init)
            )
        }
        return BackupPersonalization(
            beneficiaryTags: tags, learnedKeywords: keywords, categorySplits: splits
        )
    }

    /// 待报销支出。口径收敛到 `ReimbursementQuery`（**唯一实现**）——
    /// 此前 App 与 Data 各写了一份 filter，是漂移的温床。
    public func fetchOutstandingReimbursements() async throws -> [Transaction] {
        ReimbursementQuery.outstanding(in: try await fetchTransactions())
    }

    /// 「语账如何理解我」：已学习的商户→分类映射（可解释、可撤销）。
    public func fetchLearnedMappings() async throws -> [(merchant: String, category: String)] {
        try db.rows("""
            SELECT m.name AS merchant, c.name AS category
            FROM merchants m JOIN categories c ON m.default_category_id = c.id
            ORDER BY m.name
            """).compactMap { row in
            guard let merchant = row["merchant"]?.text, let category = row["category"]?.text else { return nil }
            return (merchant, category)
        }
    }

    /// 撤销一条学习（Trust 承诺：用户可撤销 AI 学习）。
    public func clearMerchantMapping(named merchantName: String) async throws {
        let normalized = MerchantNormalizer.normalize(merchantName)
        try db.run("UPDATE merchants SET default_category_id = NULL WHERE normalized_name = ?",
                   [.text(normalized)])
    }

    /// 商户名批量查表（财务画像的 Top 商户需要 id→name，避免逐条查询）。
    public func fetchMerchantNames() async throws -> [MerchantID: String] {
        var result: [MerchantID: String] = [:]
        for row in try db.rows("SELECT id, name FROM merchants") {
            guard let idText = row["id"]?.text, let id = UUID(uuidString: idText),
                  let name = row["name"]?.text else { continue }
            result[MerchantID(id)] = name
        }
        return result
    }

    public func findCategoryName(_ id: CategoryID) async throws -> String? {
        let rows = try db.rows("SELECT name FROM categories WHERE id = ?", [.text(id.rawValue.uuidString)])
        return rows.first?["name"]?.text
    }

    public func findCategory(named name: String) async throws -> CategoryRecord? {
        let rows = try db.rows("SELECT id, name, is_default, kind FROM categories WHERE name = ?", [.text(name)])
        guard let row = rows.first,
              let idText = row["id"]?.text, let id = UUID(uuidString: idText),
              let name_ = row["name"]?.text else { return nil }
        return CategoryRecord(
            id: CategoryID(id), name: name_, isDefault: (row["is_default"]?.int ?? 0) == 1,
            kind: CategoryKind(rawValue: row["kind"]?.text ?? "expense") ?? .expense
        )
    }

    /// 新建分类（用户显式创建：**必须带 kind**）。
    ///
    /// `ensureCategory` 是为"管道兜底"用的（只保证存在，kind 落成默认的 expense），
    /// 用户手动新建时收入分类会被错落成支出——所以这里单独一条写路径，并做两项校验：
    /// 名字非空、不与现有分类重名（重名会让"按名字反查分类"变得不确定）。
    @discardableResult
    public func createCategory(name: String, kind: CategoryKind) async throws -> CategoryRecord {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CategoryEditError.emptyName }
        if try await findCategory(named: trimmed) != nil { throw CategoryEditError.duplicateName(trimmed) }
        let record = CategoryRecord(name: trimmed, kind: kind)
        try db.run(
            "INSERT INTO categories (id, name, sort_order, is_default, kind) VALUES (?,?,?,0,?)",
            [.text(record.id.rawValue.uuidString), .text(trimmed),
             .int(Int64(recordSortOrder(for: kind))), .text(kind.rawValue)]
        )
        return record
    }

    /// 新分类排在同 kind 的末尾（不打断既有顺序）。
    private func recordSortOrder(for kind: CategoryKind) -> Int {
        let rows = try? db.rows("SELECT COALESCE(MAX(sort_order), 0) AS m FROM categories WHERE kind = ?", [.text(kind.rawValue)])
        return Int(rows?.first?["m"]?.int ?? 0) + 1
    }

    @discardableResult
    public func ensureCategory(named name: String) async throws -> CategoryRecord {
        if let existing = try await findCategory(named: name) { return existing }
        let record = CategoryRecord(name: name)
        try db.run(
            "INSERT INTO categories (id, name, sort_order, is_default) VALUES (?,?,0,0)",
            [.text(record.id.rawValue.uuidString), .text(name)]
        )
        return record
    }

    public func fetchCategories() async throws -> [CategoryRecord] {
        try db.rows("SELECT id, name, is_default, kind FROM categories ORDER BY sort_order").map { row in
            CategoryRecord(
                id: CategoryID(UUID(uuidString: row["id"]?.text ?? "") ?? UUID()),
                name: row["name"]?.text ?? "",
                isDefault: (row["is_default"]?.int ?? 0) == 1,
                kind: CategoryKind(rawValue: row["kind"]?.text ?? "expense") ?? .expense
            )
        }
    }

    /// 冷启动预置分类（PRD §7.1：首次启动预置，不要求用户确认）。
    public func seedDefaultCategories() async throws {
        let defaults = [
            "餐饮", "咖啡饮品", "外卖", "交通", "加油", "购物", "日用", "服饰", "数码",
            "娱乐", "旅行", "医疗", "教育", "住房", "通讯", "订阅", "人情", "宠物", "运动", "其他",
        ]
        // 单事务批处理（启动性能：原逐条提交在 synchronous=FULL 下每行一次 fsync）
        let existing = Set(try db.rows("SELECT name FROM categories").compactMap { $0["name"]?.text })
        let missing = defaults.enumerated().filter { !existing.contains($0.element) }
        guard !missing.isEmpty else { return }
        try db.execute("BEGIN IMMEDIATE")
        do {
            for (index, name) in missing {
                let record = CategoryRecord(name: name)
                try db.run(
                    "INSERT INTO categories (id, name, sort_order, is_default) VALUES (?,?,?,?)",
                    [.text(record.id.rawValue.uuidString), .text(name), .int(Int64(index)), .int(1)]
                )
            }
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }
}

// MARK: - Personal Financial Model 的记忆（迁移 004）

extension LedgerStore {
    /// 写入一条记忆（已存在同 key 的有效记忆则取代它，保留历史）。
    @discardableResult
    public func saveMemoryItem(_ item: MemoryItem) async throws -> MemoryItem {
        let previous = try await fetchMemoryItems().first { $0.key == item.key && $0.isActive }
        try db.run(
            """
            INSERT INTO memory_items
              (id, kind, key, value, source, confidence, evidence_count, scope_days, created_at, superseded_by, revoked)
            VALUES (?,?,?,?,?,?,?,?,?,?,0)
            """,
            [
                .text(item.id.rawValue.uuidString), .text(item.kind.rawValue), .text(item.key),
                .text(item.value), .text(item.source), .real(item.confidence),
                .int(Int64(item.evidenceCount)), .int(Int64(item.scopeDays)),
                .text(ISO8601.string(from: item.createdAt)), .null,
            ]
        )
        if let previous {
            try db.run("UPDATE memory_items SET superseded_by = ? WHERE id = ?",
                       [.text(item.id.rawValue.uuidString), .text(previous.id.rawValue.uuidString)])
        }
        return item
    }

    /// 全部记忆（含历史版本；UI 只看 isActive）。
    public func fetchMemoryItems() async throws -> [MemoryItem] {
        try db.rows("SELECT * FROM memory_items ORDER BY created_at DESC").compactMap { row in
            guard let idText = row["id"]?.text, let id = UUID(uuidString: idText),
                  let kindText = row["kind"]?.text, let kind = MemoryKind(rawValue: kindText),
                  let key = row["key"]?.text, let value = row["value"]?.text,
                  let source = row["source"]?.text, let createdText = row["created_at"]?.text,
                  let createdAt = ISO8601.date(from: createdText) else { return nil }
            let supersededBy = row["superseded_by"]?.text.flatMap(UUID.init(uuidString:)).map(MemoryID.init)
            return MemoryItem(
                id: MemoryID(id), kind: kind, key: key, value: value, source: source,
                confidence: row["confidence"]?.real ?? 0,
                evidenceCount: Int(row["evidence_count"]?.int ?? 1),
                scopeDays: Int(row["scope_days"]?.int ?? 90),
                createdAt: createdAt, supersededBy: supersededBy,
                isRevoked: (row["revoked"]?.int ?? 0) == 1
            )
        }
    }

    /// 用户撤销一条记忆（Trust 承诺：AI 学到的东西用户可收回）。
    /// 只标注 revoked，不物理删除：审计需要知道「曾学到过什么、何时被收回」。
    public func revokeMemoryItem(key: String) async throws {
        try db.run("UPDATE memory_items SET revoked = 1 WHERE key = ? AND superseded_by IS NULL",
                   [.text(key)])
    }

    /// 记录一次 Learning Firewall 判决（无论接受还是拒绝，都要可审计）。
    /// 参数保持 primitive：Data 层不依赖 Finance 的模型类型（依赖方向 Data→Domain）。
    public func logLearningVerdict(
        key: String, value: String, accepted: Bool,
        gates: [(gate: String, passed: Bool, reason: String)],
        confidence: Double, at date: Date
    ) async throws {
        let payload = gates.map { ["gate": $0.gate, "passed": String($0.passed), "reason": $0.reason] }
        let json = (try? JSONSerialization.data(withJSONObject: payload)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        try db.run(
            "INSERT INTO learning_log (id, key, value, accepted, gates_json, confidence, created_at) VALUES (?,?,?,?,?,?,?)",
            [
                .text(UUID().uuidString), .text(key), .text(value),
                .int(accepted ? 1 : 0), .text(json), .real(confidence),
                .text(ISO8601.string(from: date)),
            ]
        )
    }

    /// 学习日志（最近 N 条，UI「学习防火墙」区展示）。
    public func fetchLearningLog(limit: Int = 50) async throws -> [(key: String, value: String, accepted: Bool, reasons: [String])] {
        try db.rows("SELECT key, value, accepted, gates_json FROM learning_log ORDER BY created_at DESC LIMIT ?", [.int(Int64(limit))])
            .compactMap { row in
                guard let key = row["key"]?.text, let value = row["value"]?.text else { return nil }
                let accepted = (row["accepted"]?.int ?? 0) == 1
                var reasons: [String] = []
                if let json = row["gates_json"]?.text, let data = json.data(using: .utf8),
                   let array = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] {
                    reasons = array.filter { $0["passed"] == "false" }.map { $0["reason"] ?? "" }
                }
                return (key, value, accepted, reasons)
            }
    }

    /// 保存个人模型快照（可重放：带模型版本与账本版本）。同样只用 primitive 参数。
    public func savePersonalModelSnapshot(
        modelVersion: String, ledgerVersion: Int64,
        maturityStage: String, summaryJSON: String, at date: Date
    ) async throws {
        try db.run(
            "INSERT INTO personal_model_snapshots (id, model_version, ledger_version, maturity_stage, payload, created_at) VALUES (?,?,?,?,?,?)",
            [
                .text(UUID().uuidString), .text(modelVersion), .int(ledgerVersion),
                .text(maturityStage), .text(summaryJSON), .text(ISO8601.string(from: date)),
            ]
        )
    }

    /// 最新个人模型快照的元信息（无快照时 nil）。
    public func latestPersonalModelSnapshot() async throws -> (modelVersion: String, ledgerVersion: Int64, maturity: String, createdAt: Date)? {
        let rows = try db.rows("SELECT * FROM personal_model_snapshots ORDER BY created_at DESC LIMIT 1")
        guard let row = rows.first,
              let modelVersion = row["model_version"]?.text,
              let maturity = row["maturity_stage"]?.text,
              let createdText = row["created_at"]?.text, let created = ISO8601.date(from: createdText)
        else { return nil }
        return (modelVersion, row["ledger_version"]?.int ?? 0, maturity, created)
    }
}

// MARK: - WAL 维护（启动性能与稳定性）

extension LedgerStore {
    /// 把 WAL 内容合并回主库并截断（PRAGMA wal_checkpoint(TRUNCATE)）。
    /// 为什么需要：WAL 长期不 checkpoint 会持续增大，下次冷启动要重放整个 WAL
    /// （实测：2MB WAL → 启动时 store-open 达 2.5s）。在 App 退到后台时做一次，
    /// 既缩短下次启动，也让强杀/崩溃后的恢复成本可控。
    public func checkpoint() {
        db.executeLoggingFailure("PRAGMA wal_checkpoint(TRUNCATE)", what: "WAL 收缩")
    }

    /// 数据库文件与 WAL 的字节数（诊断用）。
    public func storageFootprint() -> (main: Int64, wal: Int64) {
        func size(_ path: String) -> Int64 {
            (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64).flatMap { $0 } ?? 0
        }
        guard db.path != ":memory:" else { return (0, 0) }
        return (size(db.path), size(db.path + "-wal"))
    }
}

// MARK: - Chief-of-Staff Runtime（迁移 005）

/// Episode 的存储表示（Data 层不依赖 Finance 的模型类型，用 primitive 承载）。
public struct EpisodeRecord: Hashable, Sendable {
    public let id: String
    public let key: String
    public let title: String
    public let state: String
    public let priority: String
    public let updates: Int
    public let openedAt: Date
    public let lastTransitionAt: Date

    public init(id: String, key: String, title: String, state: String, priority: String,
                updates: Int, openedAt: Date, lastTransitionAt: Date) {
        self.id = id; self.key = key; self.title = title; self.state = state
        self.priority = priority; self.updates = updates
        self.openedAt = openedAt; self.lastTransitionAt = lastTransitionAt
    }
}

/// 干预记录（含结果回流，用于度量 Intervention Precision）。
public struct InterventionRecord: Hashable, Sendable {
    public let id: String
    public let episodeKey: String
    public let title: String
    public let channel: String
    public let priority: String
    public let reason: String
    public let outcome: String?
    public let createdAt: Date
}

extension LedgerStore {
    /// 写入/更新 Episode。**同一话题按 key 合并**（迁移 027 的 UNIQUE 索引）——
    /// 去重键的语义本来就是 key，调用方不必自己查重：传新 id 进来，同一个 key 仍是同一行。
    ///
    /// 状态不回退：新记录的 state 只在比库里那一行"走得更远"时才覆盖。
    /// 重新浮现的话题传的是初始态（detected），若直接覆盖会把状态机倒回去，
    /// 用户就得重新收一遍已经处理过的提醒。
    public func upsertEpisode(_ record: EpisodeRecord) async throws {
        try db.run(
            """
            INSERT INTO financial_episodes
              (id, key, title, state, priority, updates, opened_at, last_transition_at)
            VALUES (?,?,?,?,?,?,?,?)
            ON CONFLICT(key) DO UPDATE SET
              title = excluded.title,
              priority = excluded.priority,
              updates = MAX(updates, excluded.updates),
              last_transition_at = MAX(last_transition_at, excluded.last_transition_at),
              state = CASE WHEN ? > (SELECT rn FROM (SELECT CASE state
                  WHEN 'detected' THEN 0 WHEN 'evaluating' THEN 1 WHEN 'material' THEN 2
                  WHEN 'surfaced' THEN 3 WHEN 'acknowledged' THEN 4 WHEN 'monitoring' THEN 5
                  WHEN 'resolved' THEN 6 WHEN 'dismissed' THEN 6 WHEN 'expired' THEN 6
                  WHEN 'escalated' THEN 7 WHEN 'reopened' THEN 8 ELSE 0 END AS rn
                  FROM financial_episodes WHERE key = excluded.key))
                  THEN excluded.state ELSE state END
            """,
            [
                .text(record.id), .text(record.key), .text(record.title), .text(record.state),
                .text(record.priority), .int(Int64(record.updates)),
                .text(ISO8601.string(from: record.openedAt)),
                .text(ISO8601.string(from: record.lastTransitionAt)),
                .int(Int64(Self.episodeStateRank[record.state] ?? 0)),
            ]
        )
    }

    /// EpisodeState 的声明序（与 Finance 层 `EpisodeState` 同步）。
    /// 「走得更远」只看这张表，避免状态字面量散落在多处 SQL 里。
    private static let episodeStateRank: [String: Int] = [
        "detected": 0, "evaluating": 1, "material": 2, "surfaced": 3,
        "acknowledged": 4, "monitoring": 5,
        "resolved": 6, "dismissed": 6, "expired": 6,
        "escalated": 7, "reopened": 8,
    ]

    public func fetchEpisodes(limit: Int = 50) async throws -> [EpisodeRecord] {
        try db.rows("SELECT * FROM financial_episodes ORDER BY last_transition_at DESC LIMIT ?",
                    [.int(Int64(limit))]).compactMap { row in
            guard let id = row["id"]?.text, let key = row["key"]?.text, let title = row["title"]?.text,
                  let state = row["state"]?.text, let priority = row["priority"]?.text,
                  let opened = row["opened_at"]?.text.flatMap(ISO8601.date(from:)),
                  let last = row["last_transition_at"]?.text.flatMap(ISO8601.date(from:))
            else { return nil }
            return EpisodeRecord(id: id, key: key, title: title, state: state, priority: priority,
                                 updates: Int(row["updates"]?.int ?? 0), openedAt: opened, lastTransitionAt: last)
        }
    }

    /// 记录一次优先级判决（可审计：为什么选它、与多少候选比较）。
    public func recordPriorityDecision(
        candidateID: String, episodeKey: String, rank: Int, score: Double,
        competingCount: Int, reason: String, policyVersion: String, at date: Date
    ) async throws {
        try db.run(
            """
            INSERT INTO priority_decisions
              (id, candidate_id, episode_key, rank, score, competing_count, selected_reason, policy_version, created_at)
            VALUES (?,?,?,?,?,?,?,?,?)
            """,
            [
                .text(UUID().uuidString), .text(candidateID), .text(episodeKey), .int(Int64(rank)),
                .real(score), .int(Int64(competingCount)), .text(reason), .text(policyVersion),
                .text(ISO8601.string(from: date)),
            ]
        )
    }

    /// 优先级判决记录（「为什么这次提醒它」的可解释依据；审计界面复用）。
    public func fetchPriorityDecisions(limit: Int = 50) async throws -> [(candidateID: String, episodeKey: String, rank: Int, score: Double, competing: Int, reason: String, at: Date)] {
        try db.rows("SELECT * FROM priority_decisions ORDER BY created_at DESC LIMIT ?", [.int(Int64(limit))]).compactMap { row in
            guard let candidateID = row["candidate_id"]?.text, let episodeKey = row["episode_key"]?.text,
                  let reason = row["selected_reason"]?.text,
                  let at = row["created_at"]?.text.flatMap(ISO8601.date(from:)) else { return nil }
            return (candidateID, episodeKey, Int(row["rank"]?.int ?? 0),
                    row["score"]?.real ?? 0, Int(row["competing_count"]?.int ?? 0), reason, at)
        }
    }

    /// 记录一次干预（Silent 也记录：留档不等于打扰）。
    @discardableResult
    public func recordIntervention(
        episodeKey: String, title: String, channel: String, priority: String,
        reason: String, at date: Date
    ) async throws -> String {
        let id = UUID().uuidString
        try db.run(
            """
            INSERT INTO interventions
              (id, episode_key, title, channel, priority, reason, outcome, created_at, resolved_at)
            VALUES (?,?,?,?,?,?,NULL,?,NULL)
            """,
            [
                .text(id), .text(episodeKey), .text(title), .text(channel),
                .text(priority), .text(reason), .text(ISO8601.string(from: date)),
            ]
        )
        return id
    }

    /// 回填干预结果（acted/dismissed/snoozed/…）：Intervention Precision 的度量基础。
    public func recordInterventionOutcome(id: String, outcome: String, at date: Date) async throws {
        try db.run("UPDATE interventions SET outcome = ?, resolved_at = ? WHERE id = ?",
                   [.text(outcome), .text(ISO8601.string(from: date)), .text(id)])
    }

    /// 近期干预（用于去重与结果回流）。
    public func fetchInterventions(limit: Int = 50) async throws -> [InterventionRecord] {
        try db.rows("SELECT * FROM interventions ORDER BY created_at DESC LIMIT ?",
                    [.int(Int64(limit))]).compactMap { row in
            guard let id = row["id"]?.text, let episodeKey = row["episode_key"]?.text,
                  let title = row["title"]?.text, let channel = row["channel"]?.text,
                  let priority = row["priority"]?.text, let reason = row["reason"]?.text,
                  let created = row["created_at"]?.text.flatMap(ISO8601.date(from:))
            else { return nil }
            return InterventionRecord(
                id: id, episodeKey: episodeKey, title: title, channel: channel,
                priority: priority, reason: reason, outcome: row["outcome"]?.text, createdAt: created
            )
        }
    }

    /// 干预精确度：被采纳或被明确认为有用的 / 已回流结果的。
    public func interventionPrecision() async throws -> Double {
        let resolved = try await fetchInterventions(limit: 200).filter { $0.outcome != nil }
        guard !resolved.isEmpty else { return 1 }
        let good = resolved.filter { $0.outcome == "acted" || $0.outcome == "explicitlyHelpful" }
        return Double(good.count) / Double(resolved.count)
    }
}

// MARK: - 备份恢复（换手机 / 重装不丢数据）

/// 恢复结果。诚实计数：新增 / 已存在 / 跳过，不谎报"全部恢复"。
extension LedgerStore {
    /// 一致读 + 完整性检查 → 已验证账本视图；账本不干净时返回 nil。
    ///
    /// 发布数字的入口应该拿这个（账户/交易/事件天然同版本），而不是各自分别读。
    public func verifiedLedgerView() async throws -> VerifiedLedgerView? {
        let snapshot = try await readLedgerSnapshot()
        let integrity = integrityReport().summary
        return VerifiedLedgerView(
            accounts: snapshot.accounts, transactions: snapshot.transactions,
            events: snapshot.events, categories: snapshot.categories,
            beneficiaryTags: snapshot.beneficiaryTags,
            ledgerVersion: snapshot.ledgerVersion,
            ledgerGeneration: snapshot.ledgerGeneration,
            analysisVersion: snapshot.analysisVersion,
            integrity: integrity
        )
    }
}

/// 一次一致读的结果（内容与版本必然对应同一次提交）。
public struct LedgerReadSnapshot: Sendable {
    public let accounts: [Account]
    public let transactions: [Transaction]
    public let categories: [CategoryRecord]
    public let beneficiaryTags: [BeneficiaryTag]
    /// 事件表（**与上面几项来自同一个读事务**）。此前 refresh 在快照之后另读一次，
    /// 两次读取之间若有写入，"交易与事件"就会来自不同版本。
    public let events: [EconomicEvent]
    public let ledgerVersion: Int64
    /// 账本世代（擦除时 +1）。快照/证据用它与版本共同判断"是否还是同一段账本"。
    public let ledgerGeneration: Int64
    /// 分析版本（元数据变化时 +1）。缓存键要同时包含它与金融版本。
    public let analysisVersion: Int64

    public init(
        accounts: [Account], transactions: [Transaction],
        categories: [CategoryRecord], beneficiaryTags: [BeneficiaryTag],
        events: [EconomicEvent] = [],
        ledgerVersion: Int64, ledgerGeneration: Int64 = 0,
        analysisVersion: Int64 = 0
    ) {
        self.accounts = accounts
        self.transactions = transactions
        self.categories = categories
        self.beneficiaryTags = beneficiaryTags
        self.events = events
        self.ledgerVersion = ledgerVersion
        self.ledgerGeneration = ledgerGeneration
        self.analysisVersion = analysisVersion
    }
}

public struct RestoreReport: Hashable, Sendable {
    public var accountsInserted = 0
    public var accountsExisting = 0
    public var transactionsInserted = 0
    public var transactionsExisting = 0
    public var eventsInserted = 0
    public var eventsExisting = 0
    /// 账本一致性问题（恢复后重放校验发现的不一致，按 ID 记录）。
    public var inconsistencies: [String] = []
    /// 恢复了多少项**个人化数据**（标签 / 学到的词 / 小票拆分）。
    ///
    /// 必须**报出来**：这些丢了不会影响任何金额，所以没有任何别的机制会提醒用户。
    /// "学到的东西回来了多少"是他有权知道的。
    public var personalizationRestored = 0
    /// 恢复了多少笔账，但它们的分类在本机不存在（v1 备份没带分类名，无法重连）。
    /// 必须**报出来**：否则用户看到的是"分类突然全变成未分类"，却不知道是迁移不完整。
    public var danglingCategoryReferences = 0
    /// 按备份里的分类名在本机新建的分类数（v2 备份会带上名字以重连引用）。
    public var categoriesCreated = 0
    /// 按名字匹配到本机已有分类、直接复用（没有重复创建）的数量。
    public var categoriesReused = 0
    /// 商户同理（v2 备份带商户名；否则只能清空该列并计数）。
    public var merchantsCreated = 0
    public var merchantsReused = 0
    public var danglingMerchantReferences = 0

    /// 恢复时作废的旧留痕条数（Agent 运行 + 工具结果 + 导入批次）。
    ///
    /// 必须**报出来**：用户可能刚看到过"上次回答的证据"，恢复后它消失了——
    /// 如果他不知道为什么，会以为程序丢数据；说清"这是恢复的语义"才是诚实的。
    public var staleTracesCleared = 0

    /// 恢复后的账本版本。
    ///
    /// 为什么必须报出来：恢复是"账本内容整体变化"，若版本不变，
    /// 所有以版本为键的缓存/快照/Widget 会继续按旧版本判定（认为数据没变）。
    public var resultingLedgerVersion: Int64 = 0
    /// 本次恢复是否真的推进了版本（= 确实有新增数据）。
    public var advancedLedgerVersion = false

    public var insertedTotal: Int { accountsInserted + transactionsInserted + eventsInserted }
    public var skippedTotal: Int { accountsExisting + transactionsExisting + eventsExisting }

    /// 这次恢复是否**部分**成功（有记录被跳过/回滚）。
    /// 界面必须据此改文案：不能说"恢复完成"，那会让用户以为账目齐全了（C-06/C-32）。
    public var isPartial: Bool { !inconsistencies.isEmpty }
}

extension LedgerStore {
    /// 从备份恢复：按主键「不存在才插入」（INSERT OR IGNORE），因此可重复执行、
    /// 也可对已有数据的设备做增量补齐（换手机时把旧机备份导入新机）。
    /// 不做覆盖：已存在的记录不被修改（账本真值不可被备份悄悄改写，INV-15/20）。
    @discardableResult
    public func restoreBackup(
        accounts: [Account],
        transactions: [Transaction],
        events: [EconomicEvent],
        categoryNames: [String: String] = [:],
        merchantNames: [String: String] = [:],
        personalization: BackupPersonalization? = nil
    ) async throws -> RestoreReport {
        var report = RestoreReport()

        // **A-16：所有需要 await 的准备都在写事务之前完成。**
        // 写事务内一旦出现 `await`（即便只是同一个 actor 上的其它方法），写锁会被跨挂起点
        // 长时间占用，而同一连接上的其它写调用可能落进这个**尚未提交**的事务。
        // 代价：若主事务随后失败，预建的分类/商户/标签会留下——它们是不被账本引用的元数据行，
        // 无害且下次恢复会复用；这比"写事务里挂起"安全得多。
        var beneficiaryRemap: [String: String] = [:]
        if let personalization {
            for tag in personalization.beneficiaryTags {
                if let created = try? await ensureBeneficiaryTag(named: tag.name) {
                    beneficiaryRemap[tag.id.uuidString] = created.id.rawValue.uuidString
                }
            }
        }
        var localCategoryIDs = Set(
            try db.rows("SELECT id FROM categories").compactMap { $0["id"]?.text }
        )
        var remap: [String: CategoryID] = [:]
        for (oldID, name) in categoryNames where !localCategoryIDs.contains(oldID) {
            if let existing = try? await findCategory(named: name) {
                remap[oldID] = existing.id
                report.categoriesReused += 1
            } else if let created = try? await createCategory(name: name, kind: .expense) {
                remap[oldID] = created.id
                localCategoryIDs.insert(created.id.rawValue.uuidString)
                report.categoriesCreated += 1
            }
        }
        var localMerchantIDs = Set(
            try db.rows("SELECT id FROM merchants").compactMap { $0["id"]?.text }
        )
        var merchantRemap: [String: MerchantID] = [:]
        for (oldID, name) in merchantNames where !localMerchantIDs.contains(oldID) {
            if let existing = try? await findMerchant(normalizedName: MerchantNormalizer.normalize(name)) {
                merchantRemap[oldID] = existing.id
                report.merchantsReused += 1
            } else if let created = try? await upsertMerchant(name: name, categoryID: nil) {
                merchantRemap[oldID] = created.id
                localMerchantIDs.insert(created.id.rawValue.uuidString)
                report.merchantsCreated += 1
            }
        }
        // 个人化数据（学习关键词 / 小票拆分）按分类名引用 → 事务前先解析成 ID
        var personalizationCategoryIDs: [String: CategoryID] = [:]
        if let personalization {
            var names = Set(personalization.learnedKeywords.map(\.categoryName))
            names.formUnion(personalization.categorySplits.map(\.categoryName))
            for name in names {
                if let category = try? await ensureCategory(named: name) {
                    personalizationCategoryIDs[name] = category.id
                }
            }
        }

        try db.execute("BEGIN IMMEDIATE")
        do {
            // 标签已在事务前建好（见上方 A-16 说明），这里直接用映射。
            for account in accounts {
                let before = try db.rows("SELECT 1 FROM accounts WHERE id = ?", [.text(account.id.rawValue.uuidString)])
                if before.isEmpty {
                    try db.run(
                        """
                        INSERT INTO accounts (id,name,type,currency_code,initial_balance_minor,is_default,status,created_at,updated_at)
                        VALUES (?,?,?,?,?,?,?,?,?)
                        """,
                        [
                            .text(account.id.rawValue.uuidString), .text(account.name), .text(account.type.rawValue),
                            .text(account.currency.rawValue), .int(account.initialBalanceMinor),
                            .int(account.isDefault ? 1 : 0), .text(account.status.rawValue),
                            .text(ISO8601.string(from: account.createdAt)), .text(ISO8601.string(from: account.updatedAt)),
                        ]
                    )
                    report.accountsInserted += 1
                } else {
                    report.accountsExisting += 1
                }
            }
            // 分类重连映射已在上方（事务前）算好：
            // 备份里的分类 ID 是旧设备的随机 UUID，名字是唯一能跨设备对齐的键。
            // 商户映射同样已在事务前算好（否则外键会直接拒绝整批插入）。

            /// 本次恢复真正插入的交易 ID（事件失败时要连带回滚，见下方"幽灵账"处理）。
            var insertedTransactionIDs: [String] = []
            for t in transactions {
                // 旧 ID → 本机 ID；既不在本机、又没有名字可对（v1 备份）时**清空该列**：
                // 留悬空值会被外键拒绝（整批恢复失败），留 0 值同样是坏数据。
                // 账本真值必须先完整落库，缺失的关联由报告如实说明。
                var categoryResolution: ReferenceResolution = .keep
                if let categoryID = t.categoryID {
                    let key = categoryID.rawValue.uuidString
                    if !localCategoryIDs.contains(key) {
                        if let mapped = remap[key] {
                            categoryResolution = .use(mapped.rawValue.uuidString)
                        } else {
                            categoryResolution = .use(nil)
                            report.danglingCategoryReferences += 1
                        }
                    }
                }
                var merchantResolution: ReferenceResolution = .keep
                if let merchantID = t.merchantID {
                    let key = merchantID.rawValue.uuidString
                    if !localMerchantIDs.contains(key) {
                        if let mapped = merchantRemap[key] {
                            merchantResolution = .use(mapped.rawValue.uuidString)
                        } else {
                            merchantResolution = .use(nil)
                            report.danglingMerchantReferences += 1
                        }
                    }
                }
                let before = try db.rows("SELECT 1 FROM transactions WHERE id = ?", [.text(t.id.rawValue.uuidString)])
                if before.isEmpty {
                    // 归属重连：源设备的标签 ID → 本机重建的同名标签 ID。
                    // 映射不到就**清空**（不是静默留一个悬空值——那会被外键拒绝并拖垮整次恢复）。
                    var restored = t
                    if let oldTag = t.beneficiaryTagID?.rawValue.uuidString {
                        restored.beneficiaryTagID = beneficiaryRemap[oldTag]
                            .flatMap(UUID.init(uuidString:)).map(BeneficiaryTagID.init)
                    }
                    try Self.insertTransactionRow(db, restored, category: categoryResolution, merchant: merchantResolution)
                    report.transactionsInserted += 1
                    insertedTransactionIDs.append(t.id.rawValue.uuidString)
                } else {
                    report.transactionsExisting += 1
                }
            }
            for event in events {
                let before = try db.rows("SELECT 1 FROM economic_events WHERE id = ?", [.text(event.id.rawValue.uuidString)])
                if before.isEmpty {
                    // 单条失败（例如事件引用了本备份里没有的交易 → 外键拒绝）不阻断整次恢复：
                    // 跳过并记录，其余可恢复的部分照常写入。宁可部分恢复 + 明确报告，
                    // 也不要因为一条坏记录让用户「什么都恢复不了」。
                    do {
                        try Self.insertEventRow(db, event, createdAt: event.occurredAt)
                        report.eventsInserted += 1
                    } catch {
                        report.inconsistencies.append(
                            "事件 \(event.id.rawValue.uuidString) 无法恢复（\(error)）"
                        )
                    }
                } else {
                    report.eventsExisting += 1
                }
            }
            // **幽灵账清理（A-17）**：交易插进去了、但它的事件没能恢复（外键拒绝/坏记录），
            // 这笔账就**永远无法参与余额重放**——界面上看得见，余额里没有。
            // 事件失败可以容忍（坏记录不该毁掉整次恢复），但**不能留下半笔账**：
            // 把没有事件的交易回滚掉，并在报告里说明。
            for transactionID in insertedTransactionIDs {
                // 判定"可用"的标准是**有事件且有效应**：
                // 只有事件行、没有效应，重放时这笔钱依然不会动（同样是幽灵账）。
                let usable = try db.rows(
                    """
                    SELECT COUNT(*) AS v FROM economic_events e
                    JOIN economic_effects f ON f.event_id = e.id
                    WHERE e.transaction_id = ? AND e.voided = 0
                    """,
                    [.text(transactionID)]
                ).first?["v"]?.int ?? 0
                guard usable == 0 else { continue }
                // 连可能残留的半写事件一起清掉（事件行插进去了、效应插失败的情况）
                try db.run("DELETE FROM economic_events WHERE transaction_id = ?", [.text(transactionID)])
                try db.run("DELETE FROM transactions WHERE id = ?", [.text(transactionID)])
                report.transactionsInserted = max(0, report.transactionsInserted - 1)
                report.inconsistencies.append(
                    "交易 \(transactionID) 的事件无法恢复，已跳过该笔（不留下无法参与余额的幽灵账）"
                )
            }

            // **个人化数据**（标签 / 学到的词 / 小票拆分）：必须在同一事务里恢复。
            // 它们是"账本之外的个人化内容"，丢了不会有任何金额报警——
            // 所以要么一起成功，要么一起回滚，不能半途而废。
            if let personalization {
                report.personalizationRestored += try restorePersonalizationLocked(
                    personalization, categoryIDs: personalizationCategoryIDs
                )
            }
            // **恢复的真实内容变了，版本就必须推进**（A-15）。
            // 此前恢复全程不更新 `current_version`：恢复成功但版本不变，
            // 于是缓存/Widget/快照继续认为"数据没变"，拿旧结论当新结论用。
            // 重复导入同一份备份（无新增）则不推进——版本单调性不能被无变化的操作打破。
            // **旧留痕随账本一起作废**（恢复语义：回到备份那一刻）。
            //
            // · agent_runs / agent_tool_results 里有**工具输出（金额）**，且指向恢复前的那版账本：
            //   留着会让证据面板展示"已经不存在的钱"。
            // · import_batches 是"进行中的导入"上下文，恢复后必然失效。
            // · 代理动作信封/审计、订阅验证结论、事件队列、派生判断（干预/优先级/财务片段）
            //   都建立在**恢复前的那份账本**上：留着会让卡片点进去空、事件按旧版本消费、
            //   "已验证节省"引用已不存在的扣款——一律随账本作废。
            // · ai_runs **不清**：它只有哈希与模型标识（不含金额），属于审计链，恢复不该删审计。
            for table in [
                "agent_tool_results", "agent_runs", "import_batches",
                "action_audit", "action_envelopes",          // 代理动作引用旧账本交易/分类 → 作废
                "subscription_cancellations",                // 验证结论依赖旧账本扣款历史 → 作废
                "domain_events",                             // 旧版本事件在恢复后无意义 → 作废
                "interventions", "priority_decisions", "financial_episodes", // 派生判断 → 作废
                "learning_applications",                     // 学习应用记录引用旧交易 → 作废
            ] {
                let before = try db.scalarInt("SELECT COUNT(*) AS v FROM \(table)") ?? 0
                try db.execute("DELETE FROM \(table)")
                report.staleTracesCleared += Int(before)
            }
            if report.insertedTotal > 0 || report.personalizationRestored > 0 {
                let version = try advanceLedgerVersionLocked()
                report.resultingLedgerVersion = version
                report.advancedLedgerVersion = true
            } else {
                report.resultingLedgerVersion = try db.scalarInt(
                    "SELECT current_version AS v FROM ledger_metadata WHERE id = 1"
                ) ?? 0
            }
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }

        // 恢复后自检：**以库里的实际内容为准**（A-17）。
        // 用入参做自检会骗人：被跳过/回滚的行不在库里，但入参里还在——检查"通过"了却没意义。
        let dbTransactionIDs = Set(
            try db.rows("SELECT id FROM transactions").compactMap { $0["id"]?.text }
        )
        let dbAccountIDs = Set(
            try db.rows("SELECT id FROM accounts").compactMap { $0["id"]?.text }
        )
        let dbEvents = try db.rows("SELECT id, transaction_id FROM economic_events")
        for row in dbEvents {
            if let transactionID = row["transaction_id"]?.text,
               !dbTransactionIDs.contains(transactionID) {
                report.inconsistencies.append("事件 \(row["id"]?.text ?? "?") 指向不存在的交易")
            }
        }
        let dbEffects = try db.rows("SELECT event_id, account_id FROM economic_effects")
        for row in dbEffects {
            if let accountID = row["account_id"]?.text, !dbAccountIDs.contains(accountID) {
                report.inconsistencies.append("事件 \(row["event_id"]?.text ?? "?") 引用了不存在的账户")
            }
        }
        // 库里存活的交易必须有事件（否则是幽灵账）
        for transactionID in dbTransactionIDs where report.transactionsInserted > 0 {
            let hasEvent = try db.rows(
                "SELECT 1 AS v FROM economic_events WHERE transaction_id = ? AND voided = 0 LIMIT 1",
                [.text(transactionID)]
            )
            if hasEvent.isEmpty {
                report.inconsistencies.append("交易 \(transactionID) 没有任何有效事件（无法参与余额重放）")
            }
        }
        // 分类悬空提示（备份只含账本，换机后分类设置不会跟过来）
        if report.danglingCategoryReferences > 0 {
            report.inconsistencies.append(
                "\(report.danglingCategoryReferences) 笔账目的分类没能带过来（旧备份不含分类信息），已按未分类保存"
            )
        }
        // 商户悬空提示（同分类：旧备份不含商户名，商户列会被清空）。
        // 此前只计数、不上报——用户只看到"商户莫名其妙没了"，报告里什么都没有。
        // 分类/商户是同一类事实（外键关联没带过来），上报口径必须一致。
        if report.danglingMerchantReferences > 0 {
            report.inconsistencies.append(
                "\(report.danglingMerchantReferences) 笔账目的商户没能带过来（旧备份不含商户信息），已清空商户列"
            )
        }
        // **恢复后终局自检**（C-06）：跨行不一致（幽灵账/悬空关系/形状非法）如果存在，
        // 必须计入报告并让 `isPartial` 为真——否则界面仍会说"恢复完成"。
        if let integrity = try? await checkIntegrity() {
            report.resultingLedgerVersion = max(report.resultingLedgerVersion, integrity.ledgerVersion)
            if !integrity.isClean {
                report.inconsistencies.append("恢复后自检发现：" + (integrity.summary ?? "账本存在不一致"))
            }
        }
        // 去重（同一事件可能因多个原因被记两次）
        report.inconsistencies = Array(Set(report.inconsistencies)).sorted()
        return report
    }

    /// 交易行插入（与 record() 的列一致，供恢复复用）。
    /// 交易行插入（**唯一实现**）。
    ///
    /// 记账与"备份恢复"都走这里。此前是两份拷贝——加字段时只改了记账那份，
    /// 结果**恢复备份会静默丢掉新字段**（原始输入、小票图），换机后追溯能力就没了。
    /// 同一件事有两份实现，迟早会漂移；合成一份是根治。
    /// 恢复备份时对外键列的处理。
    ///
    /// 为什么需要：备份只含 `accounts/transactions/events`，而 `transactions` 对
    /// `categories`、`merchants` 都有外键（`PRAGMA foreign_keys=ON`）。
    /// 直接按旧 ID 插入会 **FOREIGN KEY constraint failed → 整个恢复回滚**——
    /// 也就是说带分类或商户的账目**根本恢复不了**（真实用户的备份必然如此）。
    /// 处理方式：能在本机按名字找到/重建就连过去；确实没有就**清空该列**（NULL），
    /// 让账本（真值）先完整落库，再由报告如实说明"这部分关联没带过来"。
    enum ReferenceResolution: Equatable {
        case keep
        case use(String?)
    }

    /// `category` / `merchant`：恢复备份时用来把旧设备的 ID 换成本机重建后的 ID，或清空。
    /// 只做替换、不另开一份 SQL —— "交易的插入路径只有一条"这条约束不能破。
    static func insertTransactionRow(
        _ db: SQLiteDatabase, _ t: Transaction,
        category: ReferenceResolution = .keep,
        merchant: ReferenceResolution = .keep
    ) throws {
        let params: [SQLiteValue] = [
            .text(t.id.rawValue.uuidString), .text(t.accountID.rawValue.uuidString),
            t.destinationAccountID.map { .text($0.rawValue.uuidString) } ?? .null,
            .text(t.type.rawValue), .int(t.amount.minorUnits), .text(t.amount.currency.rawValue),
            .text(ISO8601.string(from: t.occurredAt)),
            Self.bindID(merchant, fallback: t.merchantID?.rawValue.uuidString),
            Self.bindID(category, fallback: t.categoryID?.rawValue.uuidString),
            t.note.map { .text($0) } ?? .null,
            t.rawInput.map { .text($0) } ?? .null,
            t.receiptPath.map { .text($0) } ?? .null,
            .text(t.source.rawValue), .text(t.financialStatus.rawValue), .text(t.workflowStatus.rawValue),
            .text(t.reimbursement.rawValue),
            t.beneficiaryTagID.map { .text($0.rawValue.uuidString) } ?? .null,
            t.fxRate.map { .real(NSDecimalNumber(decimal: $0).doubleValue) } ?? .null,
            t.effectAmountMinor.map { .int($0) } ?? .null,
            t.effectCurrency.map { .text($0.rawValue) } ?? .null,
            t.correctedEffectAmountMinor.map { .int($0) } ?? .null,
            .text(ISO8601.string(from: t.createdAt)), .text(ISO8601.string(from: t.updatedAt)),
        ]
        try db.run(
            """
            INSERT INTO transactions
            (id,account_id,destination_account_id,type,amount_minor,currency_code,occurred_at,
             merchant_id,category_id,note,raw_input,receipt_path,
             source,financial_status,workflow_status,reimbursement,beneficiary_tag_id,
             fx_rate,effect_amount_minor,effect_currency_code,corrected_effect_amount_minor,
             created_at,updated_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """,
            params
        )
    }

    /// 解析外键绑定的实际取值。
    private static func bindID(_ resolution: ReferenceResolution, fallback: String?) -> SQLiteValue {
        switch resolution {
        case .keep: return fallback.map { .text($0) } ?? .null
        case .use(let value): return value.map { .text($0) } ?? .null
        }
    }

    /// 经济事件 + 效应插入（供恢复复用）。
    static func insertEventRow(_ db: SQLiteDatabase, _ event: EconomicEvent, createdAt: Date) throws {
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
}

// MARK: - 分类预算（迁移 008）

extension LedgerStore: BudgetDirectory {
    public func fetchCategoryBudgets() async throws -> [CategoryBudget] {
        try db.rows("SELECT category_id, monthly_minor FROM category_budgets").compactMap { row in
            guard let idText = row["category_id"]?.text, let id = UUID(uuidString: idText),
                  let amount = row["monthly_minor"]?.int, amount > 0 else { return nil }
            return CategoryBudget(categoryID: CategoryID(id), monthlyMinor: amount)
        }
    }

    public func setCategoryBudget(categoryID: CategoryID, monthlyMinor: Int64?) async throws {
        if let monthlyMinor {
            guard monthlyMinor > 0 else { throw LedgerError.invalidAmount }
            // 先确认分类存在：此前可以给**不存在的分类**写预算，
            // 直接造出孤儿行（引擎算它、界面没处显示）。删除路径已清理历史孤儿，
            // 这里堵住新的入口。
            guard try await findCategoryName(categoryID) != nil else {
                throw CategoryEditError.unknownCategory
            }
            try db.run(
                """
                INSERT INTO category_budgets (category_id, monthly_minor, updated_at) VALUES (?,?,?)
                ON CONFLICT(category_id) DO UPDATE SET monthly_minor = excluded.monthly_minor,
                                                       updated_at = excluded.updated_at
                """,
                [.text(categoryID.rawValue.uuidString), .int(monthlyMinor), .text(ISO8601.string(from: Date()))]
            )
        } else {
            try db.run("DELETE FROM category_budgets WHERE category_id = ?", [.text(categoryID.rawValue.uuidString)])
        }
    }
}

// MARK: - 更正（Delete ≠ Reverse，迁移 009）

extension LedgerStore {
    public struct CorrectionOutcome: Hashable, Sendable {
        public let mode: CorrectionMode
        public let transactionID: TransactionID
        public let relation: TransactionRelation?
        public let newLedgerVersion: Int64
    }

    /// 更正一笔记录。语义（不可混用）：
    /// - `.delete`：误记 → 状态 deleted
    /// - `.reverse`：记错了 → 状态 reversed + 写冲销关系（用户随后重新记正确的）
    /// 两者都会作废该记录的经济事件（派生状态不再包含它），但**事件行与关系都保留**。
    @discardableResult
    public func correct(
        transactionID: TransactionID,
        mode: CorrectionMode,
        reason: String?,
        clock: YuzhangClock = SystemClock()
    ) async throws -> CorrectionOutcome {
        let now = clock.now()

        try db.execute("BEGIN IMMEDIATE")
        do {
            // 状态必须**在事务内**重新确认：事务外的预检查只能当快速失败，
            // 它与 BEGIN 之间可能被另一次并发操作改掉（并发冲销会写出两条关系链）。
            guard let transaction = try fetchTransactionLocked(transactionID) else {
                throw LedgerError.unknownTransaction(transactionID.rawValue)
            }
            guard transaction.financialStatus == .active else {
                throw LedgerError.correctionNotAllowed(status: transaction.financialStatus.rawValue)
            }

            try db.run(
                "UPDATE transactions SET financial_status = ?, updated_at = ? WHERE id = ?",
                [
                    .text(mode == .delete ? FinancialStatus.deleted.rawValue : FinancialStatus.reversed.rawValue),
                    .text(ISO8601.string(from: now)),
                    .text(transactionID.rawValue.uuidString),
                ]
            )
            // 作废经济事件：派生状态排除，但行保留（历史不重写）
            try db.run(
                "UPDATE economic_events SET voided = 1 WHERE transaction_id = ?",
                [.text(transactionID.rawValue.uuidString)]
            )
            // **清掉分类拆分**：它是按交易 ID 直查的，没有 `countsTowardTotals` 那层保护。
            // 留着它，分类报表会把已经删掉/冲销的钱继续算进去——
            // 而账目总额又是对的，于是出现"分项加起来不等于总额"这种最难查的不一致。
            try db.run(
                "DELETE FROM transaction_category_splits WHERE transaction_id = ?",
                [.text(transactionID.rawValue.uuidString)]
            )
            // 审计链（谁在什么时候因为什么改了哪笔）
            try db.run(
                "INSERT INTO audit_events (id,actor_type,actor_id,action_type,target_type,target_id,result,created_at) VALUES (?,?,?,?,?,?,?,?)",
                [
                    .text(UUID().uuidString), .text("user"), .null,
                    .text(mode == .delete ? "transaction_deleted" : "transaction_reversed"),
                    .text("transaction"), .text(transactionID.rawValue.uuidString),
                    .text(reason ?? ""), .text(ISO8601.string(from: now)),
                ]
            )

            // **作废退款 → 垫款回到"待报销"**（第三季 R9/R10 发现）：
            // 退款是"钱回来了"的唯一支撑事实。它被冲销/删除后，原支出若还挂着
            // `.received`，用户会以为钱已经回来了（而账本里那笔退款已作废）。
            // 只在该垫款**再无任何有效冲抵**时才回退；部分冲抵/多笔退款的情况按实际剩余判定。
            if transaction.type == .refund {
                try revertReimbursedTargetsLocked(ofVoidedRefund: transactionID, now: now)
            }

            // 冲销关系链**写在事务内**：此前它在 COMMIT 之后插入，
            // 插入失败就会留下"已冲销、但没有关系链"的半成品——而且不会回滚。
            var relation: TransactionRelation?
            if mode == .reverse {
                let record = TransactionRelation(
                    fromTransactionID: transactionID,
                    toTransactionID: transactionID,   // 自关联：本条被冲销，等待用户重记
                    type: .reversal,
                    reason: reason,
                    createdAt: now
                )
                try db.run(
                    "INSERT INTO transaction_relations (id,from_transaction_id,to_transaction_id,relation_type,reason,created_at) VALUES (?,?,?,?,?,?)",
                    [
                        .text(record.id.uuidString), .text(transactionID.rawValue.uuidString),
                        .text(transactionID.rawValue.uuidString), .text(TransactionRelationType.reversal.rawValue),
                        reason.map { .text($0) } ?? .null, .text(ISO8601.string(from: now)),
                    ]
                )
                relation = record
            }

            let version = try advanceLedgerVersionLocked()
            try assertCorrectionInvariants(transactionID: transactionID, mode: mode, version: version)
            try db.execute("COMMIT")
            return CorrectionOutcome(
                mode: mode, transactionID: transactionID, relation: relation, newLedgerVersion: version
            )
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    /// 作废一笔退款后，回退它所冲抵的垫款状态（仅在再无有效冲抵时）。
    ///
    /// 关系表里存的 from = 退款、to = 垫款（`reimbursementLink`）。
    /// 有效冲抵 = 关系存在且**退款记录仍是 active**（已冲销/删除的不算）。
    func revertReimbursedTargetsLocked(ofVoidedRefund refundID: TransactionID, now: Date) throws {
        let rows = try db.rows(
            "SELECT to_transaction_id AS v FROM transaction_relations WHERE from_transaction_id = ? AND relation_type = ?",
            [.text(refundID.rawValue.uuidString), .text(TransactionRelationType.reimbursementLink.rawValue)]
        )
        for row in rows {
            guard let targetText = row["v"]?.text, let targetUUID = UUID(uuidString: targetText),
                  let target = try fetchTransactionLocked(TransactionID(targetUUID)) else { continue }
            // 目标已不是"已收到"就没什么可回退的
            guard target.reimbursement == .received else { continue }
            // 数"还剩多少有效冲抵"：关系行的来源退款仍是 active（当前这笔已作废，会被排除）
            let activeRows = try db.rows(
                "SELECT r.from_transaction_id AS id FROM transaction_relations r WHERE r.to_transaction_id = ? AND r.relation_type = ?",
                [.text(targetText), .text(TransactionRelationType.reimbursementLink.rawValue)]
            )
            var remainingActive = 0
            for activeRow in activeRows {
                guard let sourceText = activeRow["id"]?.text,
                      let sourceUUID = UUID(uuidString: sourceText),
                      sourceText != refundID.rawValue.uuidString,
                      let source = try fetchTransactionLocked(TransactionID(sourceUUID)) else { continue }
                if source.financialStatus == .active { remainingActive += 1 }
            }
            guard remainingActive == 0 else { continue }
            try db.run(
                "UPDATE transactions SET reimbursement = ?, updated_at = ? WHERE id = ?",
                [.text(ReimbursementStatus.pending.rawValue), .text(ISO8601.string(from: now)), .text(targetText)]
            )
        }
    }

    /// 编辑退款：把冲抵关系继承到替换记录上（旧关系留作审计历史）。
    func carryReimbursementLinksLocked(
        fromVoided refundID: TransactionID, toReplacement replacementID: TransactionID,
        amountMinor: Int64, now: Date
    ) throws {
        let rows = try db.rows(
            "SELECT to_transaction_id AS v FROM transaction_relations WHERE from_transaction_id = ? AND relation_type = ?",
            [.text(refundID.rawValue.uuidString), .text(TransactionRelationType.reimbursementLink.rawValue)]
        )
        for row in rows {
            guard let targetText = row["v"]?.text else { continue }
            try db.run(
                "INSERT INTO transaction_relations (id,from_transaction_id,to_transaction_id,relation_type,reason,created_at) VALUES (?,?,?,?,?,?)",
                [
                    .text(UUID().uuidString), .text(replacementID.rawValue.uuidString),
                    .text(targetText), .text(TransactionRelationType.reimbursementLink.rawValue),
                    .text("本次冲抵 \(amountMinor)"), .text(ISO8601.string(from: now)),
                ]
            )
        }
    }

    /// 冲销/删除提交前的不变量：状态、事件作废、关系链、版本必须一致。
    func assertCorrectionInvariants(transactionID: TransactionID, mode: CorrectionMode, version: Int64) throws {
        let id = transactionID.rawValue.uuidString
        let expected = mode == .delete ? FinancialStatus.deleted.rawValue : FinancialStatus.reversed.rawValue
        guard let status = try db.rows("SELECT financial_status AS v FROM transactions WHERE id = ?", [.text(id)])
            .first?["v"]?.text, status == expected else {
            throw LedgerError.invariantViolation("更正后状态不对（期望 \(expected)）")
        }
        let liveEvents = try countLocked(
            "SELECT COUNT(*) AS v FROM economic_events WHERE transaction_id = ? AND voided = 0", [.text(id)]
        )
        guard liveEvents == 0 else {
            throw LedgerError.invariantViolation("更正后仍有未作废的事件（count=\(liveEvents)）")
        }
        if mode == .reverse {
            let relations = try countLocked(
                "SELECT COUNT(*) AS v FROM transaction_relations WHERE from_transaction_id = ? AND relation_type = ?",
                [.text(id), .text(TransactionRelationType.reversal.rawValue)]
            )
            guard relations == 1 else {
                throw LedgerError.invariantViolation("冲销关系链缺失或重复（count=\(relations)）")
            }
        }
        guard try db.scalarInt("SELECT current_version AS v FROM ledger_metadata WHERE id = 1") == version else {
            throw LedgerError.invariantViolation("版本未随之推进")
        }
    }

    /// 清理孤儿的 AI 运行记录：进程被杀会留下永久 `running` 的行，
    /// 让审计链看起来"有调用没结果"。启动时把它们标为进程中断的失败（诚实收尾）。
    @discardableResult
    public func abandonStaleAIRuns(olderThan seconds: TimeInterval = 120, now: Date = Date()) async throws -> Int {
        let rows = try db.rows(
            "SELECT id, started_at FROM ai_runs WHERE status = 'running'"
        )
        var abandoned = 0
        for row in rows {
            guard let id = row["id"]?.text,
                  let startedText = row["started_at"]?.text,
                  let started = ISO8601.date(from: startedText),
                  now.timeIntervalSince(started) > seconds else { continue }
            try db.run(
                "UPDATE ai_runs SET status = 'failed', error = ?, completed_at = ? WHERE id = ?",
                [.text("进程中断，未完成（启动时收尾）"), .text(ISO8601.string(from: now)), .text(id)]
            )
            abandoned += 1
        }
        return abandoned
    }

    /// 审计事件（诊断与测试用；正式审计界面后续接入）。
    public func debugAuditRows() async throws -> [String] {
        try db.rows("SELECT action_type, result FROM audit_events ORDER BY created_at")
            .compactMap { row in
                guard let action = row["action_type"]?.text else { return nil }
                return action + "|" + (row["result"]?.text ?? "")
            }
    }

    /// 某笔记录的冲销关系（UI 展示"为什么它被冲销了"）。
    public func fetchRelations(for transactionID: TransactionID) async throws -> [TransactionRelation] {
        try db.rows(
            "SELECT * FROM transaction_relations WHERE from_transaction_id = ? OR to_transaction_id = ? ORDER BY created_at",
            [.text(transactionID.rawValue.uuidString), .text(transactionID.rawValue.uuidString)]
        ).compactMap { row in
            guard let idText = row["id"]?.text, let id = UUID(uuidString: idText),
                  let fromText = row["from_transaction_id"]?.text, let from = UUID(uuidString: fromText),
                  let toText = row["to_transaction_id"]?.text, let to = UUID(uuidString: toText),
                  let typeText = row["relation_type"]?.text,
                  let type = TransactionRelationType(rawValue: typeText),
                  let createdText = row["created_at"]?.text,
                  let created = ISO8601.date(from: createdText) else { return nil }
            return TransactionRelation(
                id: id, fromTransactionID: TransactionID(from), toTransactionID: TransactionID(to),
                type: type, reason: row["reason"]?.text, createdAt: created
            )
        }
    }
}

// MARK: - 编辑已录入的交易（原子：冲销原记录 + 按新值重记）

extension LedgerStore {
    /// 编辑一笔交易。**一个事务内**完成：原记录标记冲销 + 作废其经济事件 +
    /// 插入按新值的新交易与其事件 + 写冲销关系 + 审计 + 账本版本推进。
    ///
    /// 为什么不是"原地改写"：账本历史不可重写（INV-05/INV-16），
    /// 但用户需要的只是"能改"——把冲销+重记合成一次原子操作，
    /// 两边都满足：用户看到一次编辑，审计看到冲销链。
    @discardableResult
    public func amend(
        transactionID: TransactionID,
        to amendment: TransactionAmendment,
        reason: String?,
        clock: YuzhangClock = SystemClock()
    ) async throws -> Transaction {
        guard amendment.amountMinor > 0 else { throw LedgerError.invalidAmount }
        let now = clock.now()

        // **事务之前**读完所需数据：此前 `amend()` 在 `BEGIN IMMEDIATE` 之后
        // 调用 `await fetchAccounts()` —— 写锁会被一次 actor 跳转拖住，
        // 与"事务内不挂起"的契约冲突，也给并发写入留下了交错窗口。
        guard let original = try await fetchTransaction(transactionID) else {
            throw LedgerError.unknownTransaction(transactionID.rawValue)
        }

        // **幂等查找必须早于状态检查**：重试时原记录已经是 reversed，
        // 若先检查状态就会被 `correctionNotAllowed` 挡掉——于是"重试"变成报错，
        // 调用方只能看到失败，而实际上第一次已经成功了。
        let amendKey = amendIdempotencyKey(transactionID: transactionID, amendment: amendment)
        if let existing = try existingTransaction(for: amendKey) {
            try assertSameAmendment(existing, amendment)
            return existing
        }

        guard original.financialStatus == .active else {
            throw LedgerError.correctionNotAllowed(status: original.financialStatus.rawValue)
        }
        let allAccounts = try await fetchAccounts()
        guard let account = allAccounts.first(where: { $0.id == amendment.accountID }) else {
            throw LedgerError.accountNotFound(amendment.accountID)
        }
        guard account.status == .active else { throw LedgerError.accountArchived(account.id) }
        var destination: Account?
        if let destID = amendment.destinationAccountID {
            guard let dest = allAccounts.first(where: { $0.id == destID }) else {
                throw LedgerError.accountNotFound(destID)
            }
            destination = dest
        }

        // 提交之后要拿它去做学习记录；块内局部变量在块外不可见，所以在这里先声明。
        var replacementForLearning: Transaction?

        try db.execute("BEGIN IMMEDIATE")
        do {
            // 事务内复核：预检查到 BEGIN 之间可能已被并发的第二次编辑改掉。
            guard let lockedOriginal = try fetchTransactionLocked(transactionID) else {
                throw LedgerError.unknownTransaction(transactionID.rawValue)
            }
            guard lockedOriginal.financialStatus == .active else {
                throw LedgerError.correctionNotAllowed(status: lockedOriginal.financialStatus.rawValue)
            }

            // 新交易（新 ID；金额按账户币种同币种处理，差额由用户重新录入承担）
            let newID = TransactionID()
            // **商户不传就保留原值**：`TransactionAmendment.merchantID` 默认 nil，
            // 于是"只想改金额"的调用方会**静默清掉商户**。
            let resolvedMerchantID = amendment.merchantID ?? original.merchantID

            // 效应金额解析：同币种 → 缺省（效应=原额）；外币 → **沿用写入时的快照汇率**。
            // 此前这里不传效应，外币交易一编辑就被校验拒绝（expected CNY, actual JPY）——
            // 多币种记账上线后，"改个分类"直接保存失败；若放行则会把 12000 分当
            // 12000 元记进人民币账户（差 100 倍）。凭空造汇率同样是错（第二个真相）→ 明确拒绝。
            let effectMoney: Money?
            let resolvedFxRate: Decimal?
            var carriedCorrection: Int64?
            if amendment.currency == account.currency {
                effectMoney = nil
                resolvedFxRate = nil
            } else {
                guard original.amount.currency == amendment.currency,
                      let rate = original.fxRate else {
                    throw LedgerError.fxRateRequired(currency: amendment.currency)
                }
                guard let effectMinor = FXConversion.effectMinor(
                    amountMinor: amendment.amountMinor, rate: rate,
                    from: amendment.currency, to: account.currency
                ) else {
                    throw LedgerError.fxRateRequired(currency: amendment.currency)
                }
                effectMoney = Money(minorUnits: effectMinor, currency: account.currency)
                resolvedFxRate = rate
                // U5 校正（银行实际入账）：原币金额与币种都没变时，校正继续生效；
                // 金额变了则旧校正失效（它对应的是旧金额的银行扣款）。
                if original.amount.minorUnits == amendment.amountMinor {
                    carriedCorrection = original.correctedEffectAmountMinor
                }
            }
            // 经济事件（余额重放的唯一来源）用**校正后**的金额；交易行同时留快照与校正列。
            let eventEffect = carriedCorrection.map { Money(minorUnits: $0, currency: account.currency) }
                ?? effectMoney

            let command = LedgerRecordCommand(
                id: newID,
                idempotencyKey: amendKey,
                type: amendment.type,
                amount: Money(unchecked: amendment.amountMinor, currency: amendment.currency),
                effectAmount: eventEffect,
                fxRate: resolvedFxRate,
                accountID: amendment.accountID,
                destinationAccountID: amendment.destinationAccountID,
                occurredAt: amendment.occurredAt,
                merchantID: resolvedMerchantID,
                categoryID: amendment.categoryID,
                note: amendment.note,
                rawInput: original.rawInput,
                receiptPath: original.receiptPath,
                source: original.source
            )
            let event = try EconomicEventFactory.makeEvent(for: command, account: account, destination: destination)
            let replacement = Transaction(
                id: newID, accountID: amendment.accountID,
                destinationAccountID: amendment.destinationAccountID, type: amendment.type,
                amount: command.amount, occurredAt: amendment.occurredAt,
                merchantID: resolvedMerchantID, categoryID: amendment.categoryID,
                note: amendment.note,
                // **可追溯字段跟着走**：用户改的是金额/分类/备注，不是"这笔账从哪来"。
                // 此前 rawInput/receiptPath 没传 → 编辑一笔小票账后，详情页的原始输入与
                // 小票图**静默消失**（项目修过同一类：备份恢复丢这两个字段）。
                rawInput: original.rawInput,
                receiptPath: original.receiptPath,
                // 来源同样保留：小票账编辑后仍应显示"来自小票"，而不是变成"手动"。
                source: original.source,
                // **只在仍是支出时继承报销状态**：把一笔"待报销的支出"改成退款/收入后，
                // 它还挂着 `.pending` 就会出现在「待报销」里——而那是"钱要回来"的记录，
                // 不是"等着报的垫款"。用户会以为还有钱没报。
                reimbursement: amendment.type == .expense ? original.reimbursement : .notApplicable,
                beneficiaryTagID: original.beneficiaryTagID,
                // 外币：快照（effect 列）+ 用户校正（corrected 列）都要带上，
                // 否则编辑后统计口径会从"银行实际入账"退回"中间价折算"。
                fxRate: resolvedFxRate,
                effectAmountMinor: effectMoney?.minorUnits,
                effectCurrency: effectMoney?.currency,
                correctedEffectAmountMinor: carriedCorrection,
                createdAt: now, updatedAt: now
            )

            // 与记账同一道语义校验（编辑产生的也是**新事件**，不能绕过）
            var accountFacts: [AccountID: Account] = [account.id: account]
            if let destination { accountFacts[destination.id] = destination }
            let eventIssues = EconomicEventValidator.writeIssues(
                for: event, transaction: replacement, accounts: accountFacts
            )
            guard eventIssues.isEmpty else {
                throw LedgerError.invariantViolation(
                    "编辑事件语义校验失败：" + eventIssues.map(\.description).joined(separator: "；")
                )
            }

            // 原记录 → 冲销 + 作废事件（历史保留）
            try db.run(
                "UPDATE transactions SET financial_status = ?, updated_at = ? WHERE id = ?",
                [.text(FinancialStatus.reversed.rawValue), .text(ISO8601.string(from: now)),
                 .text(transactionID.rawValue.uuidString)]
            )
            try db.run("UPDATE economic_events SET voided = 1 WHERE transaction_id = ?",
                       [.text(transactionID.rawValue.uuidString)])
            // 编辑前的分类拆分：只在"金额/币种/主分类都没变"时继承给新记录。
            // 拆分是**本笔的金额分配**（小票：零食 60 / 日用 40），只改备注/日期/商户
            // 时它依然成立；旧行为一律 DELETE 不重建 → 编辑后报表静默退回单一分类。
            // 金额变了则不能继承：拆分合计必须等于交易金额（硬规则），否则就是两套数字。
            let carriedSplits: [(categoryID: String, amountMinor: Int64, itemNames: String?)] = {
                guard amendment.amountMinor == original.amount.minorUnits,
                      amendment.currency == original.amount.currency,
                      amendment.categoryID == original.categoryID else { return [] }
                let rows = (try? db.rows(
                    "SELECT category_id, amount_minor, item_names FROM transaction_category_splits WHERE transaction_id = ?",
                    [.text(transactionID.rawValue.uuidString)]
                )) ?? []
                return rows.compactMap { row in
                    guard let categoryID = row["category_id"]?.text else { return nil }
                    return (categoryID, row["amount_minor"]?.int ?? 0, row["item_names"]?.text)
                }
            }()

            // 原记录的**分类拆分**要清掉：它是按交易 ID 直查的，没有 `countsTowardTotals`
            // 那层保护。留着就会把已作废的金额重复算进分类报表。
            try db.run("DELETE FROM transaction_category_splits WHERE transaction_id = ?",
                       [.text(transactionID.rawValue.uuidString)])

            // 新记录 + 事件 + 幂等记录 + 关系链
            try Self.insertTransactionRow(db, replacement)
            // 继承的分类拆分（条件见上）：拆分是用户看得见的明细，不能因编辑而消失
            for split in carriedSplits {
                try db.run(
                    """
                    INSERT INTO transaction_category_splits
                      (transaction_id, category_id, amount_minor, item_names, created_at)
                    VALUES (?,?,?,?,?)
                    """,
                    [
                        .text(newID.rawValue.uuidString),
                        .text(split.categoryID),
                        .int(split.amountMinor),
                        split.itemNames.map { .text($0) } ?? .null,
                        .text(ISO8601.string(from: now)),
                    ]
                )
            }
            try Self.insertEventRow(db, event, createdAt: now)
            try db.run(
                "INSERT INTO transaction_operations (id,idempotency_key,operation_type,transaction_id,created_at) VALUES (?,?,?,?,?)",
                [
                    .text(UUID().uuidString), .text(amendKey.rawValue), .text("amend"),
                    .text(newID.rawValue.uuidString), .text(ISO8601.string(from: now)),
                ]
            )
            try db.run(
                "INSERT INTO transaction_relations (id,from_transaction_id,to_transaction_id,relation_type,reason,created_at) VALUES (?,?,?,?,?,?)",
                [
                    .text(UUID().uuidString), .text(transactionID.rawValue.uuidString),
                    .text(newID.rawValue.uuidString), .text(TransactionRelationType.reversal.rawValue),
                    .text(reason ?? "编辑更正"), .text(ISO8601.string(from: now)),
                ]
            )
            // **编辑退款要把冲抵关系带到新记录**（第三季 R11）：旧记录已作废，
            // 关系链若还只挂在旧行上，账本里"钱回来了"这一事实就没有有效支撑了。
            // 旧关系保留（审计历史），新关系指向替换记录（金额随编辑后的退款金额更新）。
            if replacement.type == .refund {
                try carryReimbursementLinksLocked(
                    fromVoided: transactionID, toReplacement: newID,
                    amountMinor: amendment.amountMinor, now: now
                )
            }
            let version = try advanceLedgerVersionLocked()
            try Self.insertAuditRow(db, AuditEvent(
                actorType: .user, actorID: nil, actionType: .amendTransaction,
                targetType: "transaction", targetID: newID.rawValue.uuidString,
                result: reason ?? "编辑更正", createdAt: now
            ))
            try assertAmendInvariants(
                originalID: transactionID, replacementID: newID, event: event, version: version
            )
            replacementForLearning = replacement
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
        // **事后纠正也要学**（事务提交之后做，失败不影响账目）。
        if let replacementForLearning {
            await learnFromAmendment(original: original, replacement: replacementForLearning)
            return replacementForLearning
        }
        throw LedgerError.unknownTransaction(transactionID.rawValue)
    }

    /// 编辑更正的幂等键：由**内容**决定（不是时间戳）。
    ///
    /// 约束：同样的交易 + 同样的编辑内容 → 同样的键 → 重试回到同一笔；
    /// 不同内容 → 不同的键 → 不会把两次不同编辑错误合并。
    func amendIdempotencyKey(transactionID: TransactionID, amendment: TransactionAmendment) -> IdempotencyKey {
        let fields = [
            transactionID.rawValue.uuidString,
            amendment.type.rawValue,
            String(amendment.amountMinor),
            amendment.currency.rawValue,
            amendment.accountID.rawValue.uuidString,
            amendment.destinationAccountID?.rawValue.uuidString ?? "-",
            ISO8601.string(from: amendment.occurredAt),
            amendment.merchantID?.rawValue.uuidString ?? "-",
            amendment.categoryID?.rawValue.uuidString ?? "-",
            amendment.note ?? "-",
        ]
        return IdempotencyKey("amend-" + fields.joined(separator: "|"))
    }

    /// 同键的编辑必须同内容（否则是冲突，不是重试）。
    func assertSameAmendment(_ existing: Transaction, _ amendment: TransactionAmendment) throws {
        func sameInstant(_ a: Date, _ b: Date) -> Bool { abs(a.timeIntervalSince(b)) < 1 }
        let same =
            existing.type == amendment.type
            && existing.amount.minorUnits == amendment.amountMinor
            && existing.amount.currency == amendment.currency
            && existing.accountID == amendment.accountID
            && existing.destinationAccountID == amendment.destinationAccountID
            && sameInstant(existing.occurredAt, amendment.occurredAt)
            && existing.note == amendment.note
            && (amendment.merchantID == nil || existing.merchantID == amendment.merchantID)
            && existing.categoryID == amendment.categoryID
        guard same else {
            throw LedgerError.idempotencyConflict(existingTransactionID: existing.id)
        }
    }

    /// 编辑更正提交前的不变量：原记录已冲销、新记录与事件成套、关系链唯一、版本已推进。
    func assertAmendInvariants(
        originalID: TransactionID, replacementID: TransactionID, event: EconomicEvent, version: Int64
    ) throws {
        let original = originalID.rawValue.uuidString
        let replacement = replacementID.rawValue.uuidString
        guard try db.rows("SELECT financial_status AS v FROM transactions WHERE id = ?", [.text(original)])
            .first?["v"]?.text == FinancialStatus.reversed.rawValue else {
            throw LedgerError.invariantViolation("编辑后原记录未冲销")
        }
        let liveOriginalEvents = try countLocked(
            "SELECT COUNT(*) AS v FROM economic_events WHERE transaction_id = ? AND voided = 0", [.text(original)]
        )
        guard liveOriginalEvents == 0 else {
            throw LedgerError.invariantViolation("原记录仍有未作废事件（count=\(liveOriginalEvents)）")
        }
        guard try countLocked("SELECT COUNT(*) AS v FROM transactions WHERE id = ?", [.text(replacement)]) == 1 else {
            throw LedgerError.invariantViolation("替代交易缺失")
        }
        guard try countLocked(
            "SELECT COUNT(*) AS v FROM economic_effects WHERE event_id = ?", [.text(event.id.rawValue.uuidString)]
        ) >= 1 else {
            throw LedgerError.invariantViolation("替代交易的效应缺失")
        }
        guard try countLocked(
            "SELECT COUNT(*) AS v FROM transaction_relations WHERE from_transaction_id = ? AND to_transaction_id = ?",
            [.text(original), .text(replacement)]
        ) == 1 else {
            throw LedgerError.invariantViolation("编辑关系链缺失或重复")
        }
        guard try db.scalarInt("SELECT current_version AS v FROM ledger_metadata WHERE id = 1") == version else {
            throw LedgerError.invariantViolation("版本未随之推进")
        }
    }

    /// 把一次事后纠正变成学习信号。
    ///
    /// 三件事与 `RecordPipeline.confirm` 对齐（同一套口径，不另立一套）：
    ///   1. 记一条**观察**（AI 猜的 vs 用户改成的），供挖矿与回测；
    ///   2. 学到新的**关键词 → 分类**映射；
    ///   3. 商户级映射交给已有的 `upsertMerchant` 路径（此处只做关键词级，避免两套学习逻辑）。
    ///
    /// 全部 `try?`：学习是旁路，绝不能因为学习失败让一次成功的编辑变成失败。
    private func learnFromAmendment(original: Transaction, replacement: Transaction) async {
        let oldAmount = original.amount.minorUnits
        let newAmount = replacement.amount.minorUnits
        let oldCategory = original.categoryID.flatMap { try? categoryName(for: $0) } ?? nil
        let newCategory = replacement.categoryID.flatMap { try? categoryName(for: $0) } ?? nil
        let merchantText = replacement.merchantID.flatMap { merchantName(for: $0) } ?? ""

        var changes: [FieldChange] = []
        // `origin` 用 `.aiPrediction`：**与确认路径同口径**。
        // 这里记录的是"系统原先给的值被用户改掉了"，与"AI 猜错"在**学习上等价**——
        // 两者都表示"这个字段的当前判读不对"。若改成 `.user`，`correctedFields`
        // 与挖矿层就看不见它，等于这条观察白记（实测踩到）。
        if oldAmount != newAmount {
            changes.append(FieldChange(
                field: "amount", before: String(oldAmount), after: String(newAmount), origin: .aiPrediction
            ))
        }
        if oldCategory != newCategory {
            changes.append(FieldChange(
                field: "category", before: oldCategory, after: newCategory, origin: .aiPrediction
            ))
        }
        guard !changes.isEmpty else { return }
        // 学习写入失败**不阻断**记账（账本是事实、学习是派生），但必须留痕：
        // recordLearningEvent 内部会把失败事件放进 outbox 待重试，这里再记一条日志。
        do {
            try await recordLearningEvent(LearningEvent(
                occurredAt: Date(), subject: .transaction(replacement.id.rawValue),
                changes: changes, provenance: .observation, modality: .manual
            ))
        } catch {
            YuzhangLog.warning("编辑更正的学习事件写入失败（已进 outbox 待重试）：\(error)")
        }

        // 学到的词：只有确实改了分类、且商户文本够长时才沉淀（与确认路径同源）。
        guard oldCategory != newCategory, let newCategory, merchantText.count >= 2 else { return }
        for keyword in LearnedKeywordExtractor.candidates(from: merchantText) {
            do {
                try await memorizeClass(
                    keyword: keyword, categoryName: newCategory, sourceMerchant: merchantText
                )
            } catch {
                YuzhangLog.warning("关键词「\(keyword)」学习写入失败：\(error)")
            }
        }
    }

    /// 分类名（事后纠正要记"从哪一类改到哪一类"）。
    private func categoryName(for id: CategoryID) throws -> String? {
        try db.rows("SELECT name FROM categories WHERE id = ?", [.text(id.rawValue.uuidString)])
            .first?["name"]?.text
    }

    /// 商户名（学到的词的来源文本）。
    private func merchantName(for id: MerchantID) -> String? {
        (try? db.rows("SELECT name FROM merchants WHERE id = ?", [.text(id.rawValue.uuidString)]))
            .flatMap { $0.first?["name"]?.text }
    }

    /// 某笔交易被编辑后的替代者（UI 展示"已改为 …"）。
    public func replacement(for transactionID: TransactionID) async throws -> TransactionID? {
        try db.rows(
            "SELECT to_transaction_id FROM transaction_relations WHERE from_transaction_id = ? AND relation_type = 'reversal'",
            [.text(transactionID.rawValue.uuidString)]
        ).first?["to_transaction_id"]?.text.flatMap(UUID.init(uuidString:)).map(TransactionID.init)
    }
}

extension LedgerStore {
    /// 审计写入（供本文件的编辑/更正路径复用；与其他写入同一事务）。
    static func insertAuditRow(_ db: SQLiteDatabase, _ audit: AuditEvent) throws {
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
}

// MARK: - 重复记账计划（用户声明）

public protocol RecurringPlanPort: Sendable {
    func upsertRecurringPlan(_ plan: RecurringPlan) async throws
    func fetchRecurringPlans() async throws -> [RecurringPlan]
    func deleteRecurringPlan(id: RecurringPlanID) async throws
    func setRecurringPlanPaused(id: RecurringPlanID, paused: Bool) async throws
    /// 已生成过的期次键（幂等去重）。
    func generatedPeriodKeys() async throws -> Set<String>
    /// 记录一期已生成；同时把计划推进到 nextDueAt。
    /// **必须在同一个事务里**：否则"生成草稿成功、推进失败"会导致下次重复记账。
    func recordRecurringOccurrence(_ occurrence: RecurringOccurrence, planNextDueAt: Date, generatedCount: Int) async throws
}

extension LedgerStore: RecurringPlanPort {
    public func upsertRecurringPlan(_ plan: RecurringPlan) async throws {
        let cadence = plan.cadence
        var kind = "monthly", day: Int64?, month: Int64?, weekday: Int64?, every: Int64?
        switch cadence {
        case .daily(let e): kind = "daily"; every = Int64(e)
        case .weekly(let w): kind = "weekly"; weekday = w.map(Int64.init)
        case .monthly(let d): kind = "monthly"; day = Int64(d)
        case .quarterly(let d): kind = "quarterly"; day = Int64(d)
        case .yearly(let m, let d): kind = "yearly"; month = Int64(m); day = Int64(d)
        }
        try db.run(
            """
            INSERT OR REPLACE INTO recurring_plans
            (id,name,amount_minor,currency_code,category_id,account_id,cadence_kind,cadence_day,
             cadence_month,cadence_weekday,cadence_every,next_due_at,is_paused,note,created_at,generated_count,
             beneficiary_tag_id)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """,
            [
                .text(plan.id.rawValue), .text(plan.name), .int(plan.amountMinor),
                .text(plan.currency.rawValue),
                plan.categoryID.map { .text($0.rawValue.uuidString) } ?? .null,
                plan.accountID.map { .text($0.rawValue.uuidString) } ?? .null,
                .text(kind),
                day.map { .int($0) } ?? .null,
                month.map { .int($0) } ?? .null,
                weekday.map { .int($0) } ?? .null,
                every.map { .int($0) } ?? .null,
                .text(ISO8601.string(from: plan.nextDueAt)),
                .int(plan.isPaused ? 1 : 0),
                plan.note.map { .text($0) } ?? .null,
                .text(ISO8601.string(from: plan.createdAt)),
                .int(Int64(plan.generatedCount)),
                plan.beneficiaryTagID.map { .text($0.rawValue.uuidString) } ?? .null,
            ]
        )
    }

    public func fetchRecurringPlans() async throws -> [RecurringPlan] {
        try db.rows("SELECT * FROM recurring_plans ORDER BY created_at").compactMap(Self.recurringPlan(from:))
    }

    public func deleteRecurringPlan(id: RecurringPlanID) async throws {
        try db.run("DELETE FROM recurring_plans WHERE id = ?", [.text(id.rawValue)])
    }

    public func setRecurringPlanPaused(id: RecurringPlanID, paused: Bool) async throws {
        try db.run("UPDATE recurring_plans SET is_paused = ? WHERE id = ?", [.int(paused ? 1 : 0), .text(id.rawValue)])
    }

    public func generatedPeriodKeys() async throws -> Set<String> {
        Set(try db.rows("SELECT period_key FROM recurring_occurrences").compactMap { $0["period_key"]?.text })
    }

    public func recordRecurringOccurrence(
        _ occurrence: RecurringOccurrence, planNextDueAt: Date, generatedCount: Int
    ) async throws {
        // 单事务：插期次 + 推进计划，避免"草稿生成了但计划没推进"造成重复记账
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.run(
                "INSERT OR IGNORE INTO recurring_occurrences (period_key,plan_id,due_date,generated_at) VALUES (?,?,?,?)",
                [
                    .text(occurrence.periodKey), .text(occurrence.planID.rawValue),
                    .text(ISO8601.string(from: occurrence.dueDate)),
                    .text(ISO8601.string(from: Date())),
                ]
            )
            try db.run(
                "UPDATE recurring_plans SET next_due_at = ?, generated_count = ? WHERE id = ?",
                [.text(ISO8601.string(from: planNextDueAt)), .int(Int64(generatedCount)), .text(occurrence.planID.rawValue)]
            )
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    static func recurringPlan(from row: [String: SQLiteValue]) -> RecurringPlan? {
        guard let idText = row["id"]?.text,
              let name = row["name"]?.text,
              let amount = row["amount_minor"]?.int,
              let currencyText = row["currency_code"]?.text,
              let kind = row["cadence_kind"]?.text,
              let nextText = row["next_due_at"]?.text,
              let nextDue = ISO8601.date(from: nextText),
              let createdText = row["created_at"]?.text,
              let createdAt = ISO8601.date(from: createdText) else { return nil }

        let cadence: RecurrenceCadence?
        switch kind {
        case "daily": cadence = .daily(every: Int(row["cadence_every"]?.int ?? 1))
        case "weekly": cadence = .weekly(weekday: row["cadence_weekday"]?.int.map(Int.init))
        case "monthly": cadence = row["cadence_day"]?.int.map { .monthly(day: Int($0)) }
        case "quarterly": cadence = row["cadence_day"]?.int.map { .quarterly(day: Int($0)) }
        case "yearly":
            cadence = (row["cadence_month"]?.int).flatMap { month in
                row["cadence_day"]?.int.map { .yearly(month: Int(month), day: Int($0)) }
            }
        default: cadence = nil
        }
        guard let cadence else { return nil }

        return RecurringPlan(
            id: RecurringPlanID(rawValue: idText),
            name: name,
            amountMinor: amount,
            currency: CurrencyCode(unchecked: currencyText),
            categoryID: row["category_id"]?.text.flatMap(UUID.init(uuidString:)).map { CategoryID($0) },
            accountID: row["account_id"]?.text.flatMap(UUID.init(uuidString:)).map { AccountID($0) },
            cadence: cadence,
            nextDueAt: nextDue,
            isPaused: (row["is_paused"]?.int ?? 0) != 0,
            note: row["note"]?.text,
            createdAt: createdAt,
            generatedCount: Int(row["generated_count"]?.int ?? 0),
            beneficiaryTagID: row["beneficiary_tag_id"]?.text
                .flatMap(UUID.init(uuidString:)).map(BeneficiaryTagID.init)
        )
    }
}

// MARK: - 清空数据（隐私政策必须能兑现的能力）

public struct WipeReport: Sendable {
    public let deletedRows: [String: Int]
    /// 擦除后的账本世代（C-05）。清空前的快照/证据世代号更小 → 可据此判定"不是当前账本"。
    public let ledgerGeneration: Int64
    public var total: Int { deletedRows.values.reduce(0, +) }

    public init(deletedRows: [String: Int], ledgerGeneration: Int64 = 0) {
        self.deletedRows = deletedRows
        self.ledgerGeneration = ledgerGeneration
    }
}

public protocol DataWipingPort: Sendable {
    /// 清空**全部**本地账本数据。返回各表删除行数（供界面如实复述「删了什么」）。
    func wipeAllData() async throws -> WipeReport
}

extension LedgerStore: DataWipingPort {
    /// 清空所有用户数据（保留 schema 与迁移版本）。
    ///
    /// 设计取舍：**删行而不是删库文件**。
    /// 删文件需要先关闭当前连接（App 里 store 是单例，正在被各引擎使用），
    /// 处理不当会留下半开的连接或重启后读到旧文件；删行在一个事务里完成，
    /// 连接保持有效、失败可整回滚，清空后 App 立刻可用。
    ///
    /// 顺序按外键依赖从叶子到根，避免外键拒绝。
    /// 当前分析版本（元数据变化时 +1，金融版本不变）。
    public func currentAnalysisVersion() async throws -> Int64 {
        try db.scalarInt("SELECT analysis_version AS v FROM ledger_metadata WHERE id = 1") ?? 0
    }

    /// 当前账本世代（擦除时 +1）。版本在擦除后归 0，世代保证两段历史不混淆。
    public func ledgerGeneration() async throws -> Int64 {
        try db.scalarInt("SELECT ledger_generation AS v FROM ledger_metadata WHERE id = 1") ?? 0
    }

    public func wipeAllData() async throws -> WipeReport {
        // **每一张用户数据表都必须在这里**——包括 Agent 留痕（工具输出里有金额）、
        // 导入批次（有账户名）、学习记录（有行为画像）、收款人标签（有人名）。
        // `SourceHygieneTests.testWipeCoversEveryUserDataTable` 会对比 schema 自动检查漏项。
        let tables = [
            "economic_effects", "economic_events",          // 事件与效应（余额重放的来源）
            "transaction_category_splits",                  // 先删子表再删交易
            "transaction_relations", "transaction_operations", "transactions",
            "recurring_occurrences", "recurring_plans",
            "category_budgets", "interventions", "priority_decisions", "financial_episodes",
            "learning_outbox", "learning_events", "learning_applications",
            "learned_category_keywords", "learning_log",
            "memory_items", "personal_model_snapshots",
            "action_audit", "action_envelopes",             // 代理动作信封 + 审计（PRD v3 INV-21）
            "subscription_cancellations",                   // 订阅取消验证记录（S2）
            "domain_events",                                // 领域事件队列（S6；载荷不含财务事实，但仍是用户数据）
            "liability_accounts",                           // 负债条款（C12-B；额度/利率/账单日属用户数据）
            "liability_statements",                         // 负债账单留档（C12-B v3；派生摘要）
            "forecast_records",                             // 预测留痕（审计 P1-10；区间里有金额）
            "action_executions", "actions", "goals",
            "agent_tool_results", "agent_runs",             // 先删子表（外键）
            "ai_runs", "import_batches", "calibration_operations",
            "audit_events", "app_settings", "beneficiary_tags",
            "merchants", "categories", "accounts",
        ]
        var report: WipeReport
        try db.execute("BEGIN IMMEDIATE")
        do {
            var deleted: [String: Int] = [:]
            for table in tables {
                // 注意 scalarInt 默认取名为 "v" 的列——别名不匹配会静默返回 0
                let before = try db.scalarInt("SELECT COUNT(*) AS v FROM \(table)") ?? 0
                try db.execute("DELETE FROM \(table)")
                if before > 0 { deleted[table] = Int(before) }
            }
            // 账本版本归零 + **世代 +1**（C-05）：
            // 只归零会让"擦除后的新账本"与"从未用过的账本"版本完全相同，
            // 于是清空前的快照/缓存/证据可能被当成当前账本复用。世代号让两段历史永不混淆。
            try db.execute(
                "UPDATE ledger_metadata SET current_version = 0, ledger_generation = ledger_generation + 1 WHERE id = 1"
            )
            let generation = try db.scalarInt(
                "SELECT ledger_generation AS v FROM ledger_metadata WHERE id = 1"
            ) ?? 0
            try db.execute("COMMIT")
            report = WipeReport(deletedRows: deleted, ledgerGeneration: generation)
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
        // WAL 收缩：清空后让文件也真正变小（否则磁盘占用不变，用户会觉得"没删掉"）
        db.executeLoggingFailure("PRAGMA wal_checkpoint(TRUNCATE)", what: "WAL 收缩")
        db.executeLoggingFailure("VACUUM", what: "清空后压缩数据库文件")
        return report
    }
}

// MARK: - 操作留痕（B-35 导入批次 / B-30 余额校准）

extension LedgerStore: ImportBatchDirectory {
    public func beginImportBatch(sourceKind: String, startedAt: Date) async throws -> ImportBatch {
        let batch = ImportBatch(sourceKind: sourceKind, startedAt: startedAt)
        try db.run(
            """
            INSERT INTO import_batches
              (id, source_kind, started_at, status)
            VALUES (?,?,?,?)
            """,
            [
                .text(batch.id.uuidString), .text(sourceKind),
                .text(ISO8601.string(from: startedAt)), .text(ImportBatch.Status.running.rawValue),
            ]
        )
        return batch
    }

    public func finishImportBatch(_ batch: ImportBatch) async throws {
        try db.run(
            """
            UPDATE import_batches SET
              finished_at = ?, total_rows = ?, imported = ?, duplicates_skipped = ?,
              failed_count = ?, categories_created = ?, accounts_created = ?, status = ?
            WHERE id = ?
            """,
            [
                .text(ISO8601.string(from: batch.finishedAt ?? Date())),
                .int(Int64(batch.totalRows)), .int(Int64(batch.imported)),
                .int(Int64(batch.duplicatesSkipped)), .int(Int64(batch.failedCount)),
                .int(Int64(batch.categoriesCreated)), .int(Int64(batch.accountsCreated)),
                .text(batch.status.rawValue), .text(batch.id.uuidString),
            ]
        )
    }

    public func fetchImportBatches(limit: Int = 20) async throws -> [ImportBatch] {
        try db.rows("SELECT * FROM import_batches ORDER BY started_at DESC LIMIT ?", [.int(Int64(limit))])
            .compactMap { row in
                guard let id = row["id"]?.text.flatMap(UUID.init(uuidString:)),
                      let source = row["source_kind"]?.text,
                      let started = row["started_at"]?.text.flatMap(ISO8601.date(from:)),
                      let statusText = row["status"]?.text,
                      let status = ImportBatch.Status(rawValue: statusText) else { return nil }
                return ImportBatch(
                    id: id, sourceKind: source, startedAt: started,
                    finishedAt: row["finished_at"]?.text.flatMap(ISO8601.date(from:)),
                    totalRows: Int(row["total_rows"]?.int ?? 0),
                    imported: Int(row["imported"]?.int ?? 0),
                    duplicatesSkipped: Int(row["duplicates_skipped"]?.int ?? 0),
                    failedCount: Int(row["failed_count"]?.int ?? 0),
                    categoriesCreated: Int(row["categories_created"]?.int ?? 0),
                    accountsCreated: Int(row["accounts_created"]?.int ?? 0),
                    status: status
                )
            }
    }

    /// 进程被杀会留下永久 `running` 的批次，让"上次导入"看起来永远没结束。
    /// 启动时诚实收尾为 failed（与 AI 运行孤儿同一处理原则）。
    @discardableResult
    public func abandonStaleImportBatches(olderThan seconds: TimeInterval = 300, now: Date = Date()) async throws -> Int {
        let rows = try db.rows(
            "SELECT id, started_at FROM import_batches WHERE status = 'running'"
        )
        var abandoned = 0
        for row in rows {
            guard let id = row["id"]?.text,
                  let started = row["started_at"]?.text.flatMap(ISO8601.date(from:)),
                  now.timeIntervalSince(started) > seconds else { continue }
            try db.run(
                "UPDATE import_batches SET status = 'failed', finished_at = ? WHERE id = ?",
                [.text(ISO8601.string(from: now)), .text(id)]
            )
            abandoned += 1
        }
        return abandoned
    }
}

extension LedgerStore: CalibrationOperationDirectory {
    public func recordCalibrationOperation(_ operation: CalibrationOperation) async throws {
        try db.run(
            """
            INSERT OR REPLACE INTO calibration_operations
              (id, account_id, expected_minor, previous_minor, delta_minor,
               adjustment_transaction_id, ledger_version, created_at)
            VALUES (?,?,?,?,?,?,?,?)
            """,
            [
                .text(operation.id.uuidString), .text(operation.accountID.rawValue.uuidString),
                .int(operation.expectedMinor), .int(operation.previousMinor),
                .int(operation.deltaMinor),
                .text(operation.adjustmentTransactionID.rawValue.uuidString),
                .int(operation.ledgerVersion),
                .text(ISO8601.string(from: operation.createdAt)),
            ]
        )
    }

    public func fetchCalibrationOperations(limit: Int = 20) async throws -> [CalibrationOperation] {
        try db.rows("SELECT * FROM calibration_operations ORDER BY created_at DESC LIMIT ?", [.int(Int64(limit))])
            .compactMap { row in
                guard let id = row["id"]?.text.flatMap(UUID.init(uuidString:)),
                      let account = row["account_id"]?.text.flatMap(UUID.init(uuidString:)),
                      let transaction = row["adjustment_transaction_id"]?.text.flatMap(UUID.init(uuidString:)),
                      let created = row["created_at"]?.text.flatMap(ISO8601.date(from:)) else { return nil }
                return CalibrationOperation(
                    id: id, accountID: AccountID(account),
                    expectedMinor: row["expected_minor"]?.int ?? 0,
                    previousMinor: row["previous_minor"]?.int ?? 0,
                    deltaMinor: row["delta_minor"]?.int ?? 0,
                    adjustmentTransactionID: TransactionID(transaction),
                    ledgerVersion: row["ledger_version"]?.int ?? 0,
                    createdAt: created
                )
            }
    }
}

// MARK: - 自检结果持久化（C-44）

extension LedgerStore {
    /// 把最近一次自检结果写进 `app_settings`（C-44）。
    ///
    /// 修前完整性计数只是**本进程内累计**：重启后"上次打开发现过不一致"这件事没人知道。
    /// 落一条 JSON，诊断页/下次启动都能读到"上次自检是什么时候、发现了什么"。
    public func saveIntegrityReport(_ report: LedgerIntegrityReport) async throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let json = String(data: try encoder.encode(report), encoding: .utf8) ?? "{}"
        try db.run(
            """
            INSERT INTO app_settings (key, value, updated_at) VALUES ('integrity.lastReport', ?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at
            """,
            [.text(json), .text(ISO8601.string(from: report.checkedAt))]
        )
    }

    /// 最近一次持久化的自检结果（nil = 从未跑过/解不开）。
    public func lastIntegrityReport() async throws -> LedgerIntegrityReport? {
        guard let json = try db.rows(
            "SELECT value FROM app_settings WHERE key = 'integrity.lastReport'"
        ).first?["value"]?.text else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(LedgerIntegrityReport.self, from: Data(json.utf8))
    }
}

// MARK: - 终局一致性校验（C-40）

extension LedgerStore {
    /// **只读**全账本一致性检查：把跨行不一致一次性找出来。
    ///
    /// 与写入期不变量（阶段 A）的分工：那边保证"新写入成套"，这里回答
    /// "**现在这份账本整体是否自洽**"——历史坏数据、被中断的操作、外部改库
    /// 都只能在这里被发现。
    public func checkIntegrity(now: Date = Date()) async throws -> LedgerIntegrityReport {
        var issues: [LedgerIntegrityReport.Issue] = []
        let version = try db.scalarInt("SELECT current_version AS v FROM ledger_metadata WHERE id = 1") ?? -1
        let generation = try db.scalarInt("SELECT ledger_generation AS v FROM ledger_metadata WHERE id = 1") ?? 0
        if version < 0 {
            issues.append(.init(kind: .metadataInvalid, detail: "账本元数据行缺失或版本为负"))
        }

        // 1) 幽灵账：交易没有任何"事件 + 效应"覆盖
        let ghosts = try db.rows("""
            SELECT t.id AS id FROM transactions t
            WHERE NOT EXISTS (
                SELECT 1 FROM economic_events e
                JOIN economic_effects f ON f.event_id = e.id
                WHERE e.transaction_id = t.id AND e.voided = 0
            )
            """)
        for row in ghosts {
            issues.append(.init(kind: .ghostTransaction, detail: "交易 \(row["id"]?.text ?? "?") 没有可用事件"))
        }

        // 2) 事件没有对应交易
        for row in try db.rows("""
            SELECT e.id AS id, e.transaction_id AS tx FROM economic_events e
            WHERE NOT EXISTS (SELECT 1 FROM transactions t WHERE t.id = e.transaction_id)
            """) {
            issues.append(.init(
                kind: .eventWithoutTransaction,
                detail: "事件 \(row["id"]?.text ?? "?") 指向不存在的交易 \(row["tx"]?.text ?? "?")"
            ))
        }

        // 3) 效应指向不存在的账户
        for row in try db.rows("""
            SELECT f.id AS id, f.account_id AS account FROM economic_effects f
            WHERE NOT EXISTS (SELECT 1 FROM accounts a WHERE a.id = f.account_id)
            """) {
            issues.append(.init(
                kind: .effectWithoutAccount,
                detail: "效应 \(row["id"]?.text ?? "?") 指向不存在的账户 \(row["account"]?.text ?? "?")"
            ))
        }

        // 4) 转账形状：有效转账事件必须恰好两条效应
        for row in try db.rows("""
            SELECT e.id AS id, COUNT(f.id) AS n FROM economic_events e
            LEFT JOIN economic_effects f ON f.event_id = e.id
            WHERE e.voided = 0 AND e.event_type = 'transfer'
            GROUP BY e.id HAVING COUNT(f.id) != 2
            """) {
            issues.append(.init(
                kind: .transferShapeInvalid,
                detail: "转账事件 \(row["id"]?.text ?? "?") 效应数 = \(row["n"]?.int ?? 0)"
            ))
        }

        // 5) 作废状态不一致
        for row in try db.rows("""
            SELECT t.id AS id FROM transactions t
            WHERE t.financial_status = 'active'
              AND EXISTS (SELECT 1 FROM economic_events e WHERE e.transaction_id = t.id AND e.voided = 1)
              AND NOT EXISTS (SELECT 1 FROM economic_events e2 WHERE e2.transaction_id = t.id AND e2.voided = 0)
            """) {
            issues.append(.init(
                kind: .voidStateMismatch,
                detail: "交易 \(row["id"]?.text ?? "?") 仍是有效状态，但事件全被作废"
            ))
        }
        for row in try db.rows("""
            SELECT t.id AS id FROM transactions t
            WHERE t.financial_status != 'active'
              AND EXISTS (SELECT 1 FROM economic_events e WHERE e.transaction_id = t.id AND e.voided = 0)
            """) {
            issues.append(.init(
                kind: .voidStateMismatch,
                detail: "交易 \(row["id"]?.text ?? "?") 已冲销/删除，但仍有有效事件参与重放"
            ))
        }

        // 6) 关系链悬空
        for row in try db.rows("""
            SELECT r.id AS id FROM transaction_relations r
            WHERE NOT EXISTS (SELECT 1 FROM transactions t WHERE t.id = r.from_transaction_id)
               OR NOT EXISTS (SELECT 1 FROM transactions t2 WHERE t2.id = r.to_transaction_id)
            """) {
            issues.append(.init(
                kind: .danglingRelation,
                detail: "关系链 \(row["id"]?.text ?? "?") 指向不存在的交易"
            ))
        }

        return LedgerIntegrityReport(
            ledgerVersion: max(0, version), ledgerGeneration: generation,
            checkedAt: now, issues: issues
        )
    }
}


// MARK: - 完整性查询能力（供 Finance 层做"基于余额计算"前的门控）

extension LedgerStore: LedgerIntegrityReporting {
    public func integritySummary() async -> LedgerIntegritySummary {
        integrityReport().summary
    }
}

// MARK: - Agent 运行留痕（P1-4：检查点之外的"查了什么/拿到什么"）

extension LedgerStore: AgentRunDirectory {
    public func recordAgentRun(_ run: AgentRunRecord) async throws {
        try db.run(
            """
            INSERT OR REPLACE INTO agent_runs
              (id, question_hash, started_at, elapsed_seconds, planning_retries,
               resumed, degraded_reason, used_ai, tool_names, ledger_version)
            VALUES (?,?,?,?,?,?,?,?,?,?)
            """,
            [
                .text(run.id.uuidString), .text(run.questionHash),
                .text(ISO8601.string(from: run.startedAt)),
                .real(run.elapsedSeconds), .int(Int64(run.planningRetries)),
                .int(run.resumedFromCheckpoint ? 1 : 0),
                run.degradedReason.map { .text($0) } ?? .null,
                .int(run.usedAI ? 1 : 0),
                .text(run.toolNames.joined(separator: ",")),
                run.ledgerVersion.map { .int($0) } ?? .null,
            ]
        )
    }

    public func recordAgentToolResult(_ result: AgentToolResultRecord) async throws {
        try db.run(
            """
            INSERT OR REPLACE INTO agent_tool_results
              (id, run_id, tool, arguments_json, result_json, created_at)
            VALUES (?,?,?,?,?,?)
            """,
            [
                .text(result.id.uuidString), .text(result.runID.uuidString),
                .text(result.tool), .text(result.argumentsJSON),
                .text(result.resultJSON), .text(ISO8601.string(from: result.createdAt)),
            ]
        )
    }

    /// 最近一次运行的 ID（**便宜查询**：证据回读先用它判断"要不要重读明细"）。
    public func latestAgentRunID() async throws -> UUID? {
        try db.rows("SELECT id FROM agent_runs ORDER BY started_at DESC LIMIT 1")
            .first?["id"]?.text.flatMap(UUID.init(uuidString:))
    }

    public func fetchAgentRuns(limit: Int = 20) async throws -> [AgentRunRecord] {
        try db.rows("SELECT * FROM agent_runs ORDER BY started_at DESC LIMIT ?", [.int(Int64(limit))])
            .compactMap { row in
                guard let id = row["id"]?.text.flatMap(UUID.init(uuidString:)),
                      let hash = row["question_hash"]?.text,
                      let started = row["started_at"]?.text.flatMap(ISO8601.date(from:)) else { return nil }
                return AgentRunRecord(
                    id: id, questionHash: hash, startedAt: started,
                    elapsedSeconds: row["elapsed_seconds"]?.real ?? 0,
                    planningRetries: Int(row["planning_retries"]?.int ?? 0),
                    resumedFromCheckpoint: (row["resumed"]?.int ?? 0) == 1,
                    degradedReason: row["degraded_reason"]?.text,
                    usedAI: (row["used_ai"]?.int ?? 0) == 1,
                    toolNames: (row["tool_names"]?.text ?? "")
                        .split(separator: ",").map(String.init),
                    ledgerVersion: row["ledger_version"]?.int
                )
            }
    }

    public func fetchAgentToolResults(runID: UUID) async throws -> [AgentToolResultRecord] {
        try db.rows(
            "SELECT * FROM agent_tool_results WHERE run_id = ? ORDER BY created_at",
            [.text(runID.uuidString)]
        ).compactMap { row in
            guard let id = row["id"]?.text.flatMap(UUID.init(uuidString:)),
                  let run = row["run_id"]?.text.flatMap(UUID.init(uuidString:)),
                  let tool = row["tool"]?.text,
                  let args = row["arguments_json"]?.text,
                  let result = row["result_json"]?.text,
                  let created = row["created_at"]?.text.flatMap(ISO8601.date(from:)) else { return nil }
            return AgentToolResultRecord(
                id: id, runID: run, tool: tool,
                argumentsJSON: args, resultJSON: result, createdAt: created
            )
        }
    }
}
