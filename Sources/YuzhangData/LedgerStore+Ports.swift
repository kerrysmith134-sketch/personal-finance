import Foundation
import YuzhangDomain
import YuzhangShared

// LedgerStore 对 Domain 端口协议的实现（依赖倒置，docs/01 §2）：
// Finance 层只看 LedgerPort / MerchantDirectory / CategoryDirectory，不知道 SQLite。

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
            "INSERT OR REPLACE INTO ai_runs (id,agent,model,model_version,prompt_version,schema_version,input_hash,output_hash,status,error,started_at,completed_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
            [
                .text(run.id.uuidString), .text(run.agent), .text(run.model),
                run.modelVersion.map { .text($0) } ?? .null,
                .text(run.promptVersion), .text(run.schemaVersion),
                .text(run.inputHash), run.outputHash.map { .text($0) } ?? .null,
                .text(run.status.rawValue), run.error.map { .text($0) } ?? .null,
                .text(ISO8601.string(from: run.startedAt)),
                run.completedAt.map { .text(ISO8601.string(from: $0)) } ?? .null,
            ]
        )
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

extension LedgerStore: LedgerPort, MerchantDirectory, CategoryDirectory {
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
            try db.run("DELETE FROM category_budgets WHERE category_id = ?",
                       [.text(id.rawValue.uuidString)])
            try db.run("DELETE FROM categories WHERE id = ?",
                       [.text(id.rawValue.uuidString)])
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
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
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
    }

    /// 重命名账户。
    public func renameAccount(_ id: AccountID, to newName: String) async throws {
        try db.run("UPDATE accounts SET name = ?, updated_at = ? WHERE id = ?",
                   [.text(newName), .text(ISO8601.string(from: Date())), .text(id.rawValue.uuidString)])
    }

    /// 单笔交易元数据修正（分类/备注——金额与方向不可就地改：改金额 = 删除重记，
    /// 保持 Ledger 不变量；Correction 对象属 Sprint 97 缺环的后续实现）。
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
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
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
            try? db.execute("ROLLBACK")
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
        try? db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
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
    /// 写入/更新 Episode（同 id upsert；状态与更新时间以最新为准）。
    public func upsertEpisode(_ record: EpisodeRecord) async throws {
        try db.run(
            """
            INSERT INTO financial_episodes
              (id, key, title, state, priority, updates, opened_at, last_transition_at)
            VALUES (?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
              state = excluded.state, priority = excluded.priority,
              updates = excluded.updates, last_transition_at = excluded.last_transition_at
            """,
            [
                .text(record.id), .text(record.key), .text(record.title), .text(record.state),
                .text(record.priority), .int(Int64(record.updates)),
                .text(ISO8601.string(from: record.openedAt)),
                .text(ISO8601.string(from: record.lastTransitionAt)),
            ]
        )
    }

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
public struct RestoreReport: Hashable, Sendable {
    public var accountsInserted = 0
    public var accountsExisting = 0
    public var transactionsInserted = 0
    public var transactionsExisting = 0
    public var eventsInserted = 0
    public var eventsExisting = 0
    /// 账本一致性问题（恢复后重放校验发现的不一致，按 ID 记录）。
    public var inconsistencies: [String] = []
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

    public var insertedTotal: Int { accountsInserted + transactionsInserted + eventsInserted }
    public var skippedTotal: Int { accountsExisting + transactionsExisting + eventsExisting }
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
        merchantNames: [String: String] = [:]
    ) async throws -> RestoreReport {
        var report = RestoreReport()
        try db.execute("BEGIN IMMEDIATE")
        do {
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
            // 分类引用重连（v2 备份带分类名）：
            // 备份里的分类 ID 是**旧设备的随机 UUID**，新库不可能相同。
            // 名字是唯一能跨设备对齐的键——按名字找到/新建本机分类，再把交易指过去。
            // 没有名字（v1 备份）时只能计数报告，不静默。
            var remap: [String: CategoryID] = [:]
            var localCategoryIDs = Set(
                try db.rows("SELECT id FROM categories").compactMap { $0["id"]?.text }
            )
            for (oldID, name) in categoryNames {
                if localCategoryIDs.contains(oldID) { continue }        // 同一台设备：ID 就是对的
                if let existing = try? await findCategory(named: name) {
                    remap[oldID] = existing.id
                    report.categoriesReused += 1
                } else if let created = try? await createCategory(name: name, kind: .expense) {
                    remap[oldID] = created.id
                    localCategoryIDs.insert(created.id.rawValue.uuidString)
                    report.categoriesCreated += 1
                }
            }
            // 商户同理：备份带名字就按名字重建（否则外键会直接拒绝整批插入）
            var merchantRemap: [String: MerchantID] = [:]
            var localMerchantIDs = Set(
                try db.rows("SELECT id FROM merchants").compactMap { $0["id"]?.text }
            )
            for (oldID, name) in merchantNames {
                if localMerchantIDs.contains(oldID) { continue }
                if let existing = try? await findMerchant(normalizedName: MerchantNormalizer.normalize(name)) {
                    merchantRemap[oldID] = existing.id
                    report.merchantsReused += 1
                } else if let created = try? await upsertMerchant(name: name, categoryID: nil) {
                    merchantRemap[oldID] = created.id
                    localMerchantIDs.insert(created.id.rawValue.uuidString)
                    report.merchantsCreated += 1
                }
            }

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
                    try Self.insertTransactionRow(db, t, category: categoryResolution, merchant: merchantResolution)
                    report.transactionsInserted += 1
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
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }

        // 恢复后自检：交易都有对应事件、事件效应都能落到已知账户（不一致只报告不隐藏）
        let accountIDs = Set(accounts.map { $0.id.rawValue.uuidString })
        let transactionIDs = Set(transactions.map { $0.id.rawValue.uuidString })
        for event in events where !transactionIDs.contains(event.transactionID.rawValue.uuidString) {
            report.inconsistencies.append("事件 \(event.id.rawValue.uuidString) 缺少对应交易")
        }
        for event in events {
            for effect in event.effects where !accountIDs.contains(effect.accountID.rawValue.uuidString) {
                report.inconsistencies.append("事件 \(event.id.rawValue.uuidString) 引用了备份中不存在的账户")
            }
        }
        // 分类悬空提示（备份只含账本，换机后分类设置不会跟过来）
        if report.danglingCategoryReferences > 0 {
            report.inconsistencies.append(
                "\(report.danglingCategoryReferences) 笔账目的分类没能带过来（旧备份不含分类信息），已按未分类保存"
            )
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
        try db.run(
            """
            INSERT INTO transactions
            (id,account_id,destination_account_id,type,amount_minor,currency_code,occurred_at,
             merchant_id,category_id,note,raw_input,receipt_path,
             source,financial_status,workflow_status,created_at,updated_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """,
            [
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
                .text(ISO8601.string(from: t.createdAt)), .text(ISO8601.string(from: t.updatedAt)),
            ]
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
        let existing = try await fetchTransactions().first { $0.id == transactionID }
        guard let transaction = existing else { throw LedgerError.unknownTransaction(transactionID.rawValue) }
        // 已是终态的不能重复更正（幂等语义：第二次调用明确拒绝，而不是静默成功）
        guard transaction.financialStatus == .active else {
            throw LedgerError.correctionNotAllowed(status: transaction.financialStatus.rawValue)
        }
        let now = clock.now()

        try db.execute("BEGIN IMMEDIATE")
        do {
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
            try db.execute("UPDATE ledger_metadata SET current_version = current_version + 1 WHERE id = 1")
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }

        // 冲销额外留关系链（delete 代表"从未发生"，不留业务关系）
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

        let version = try await currentLedgerVersion()
        return CorrectionOutcome(mode: mode, transactionID: transactionID, relation: relation, newLedgerVersion: version)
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
        guard let original = try await fetchTransaction(transactionID) else {
            throw LedgerError.unknownTransaction(transactionID.rawValue)
        }
        guard original.financialStatus == .active else {
            throw LedgerError.correctionNotAllowed(status: original.financialStatus.rawValue)
        }
        let now = clock.now()

        try db.execute("BEGIN IMMEDIATE")
        do {
            // 校验（与 record 同口径；用公开读取接口，账户数量级很小）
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

            // 新交易（新 ID；金额按账户币种同币种处理，差额由用户重新录入承担）
            let newID = TransactionID()
            let command = LedgerRecordCommand(
                id: newID,
                idempotencyKey: IdempotencyKey("amend-\(transactionID.rawValue.uuidString)-\(Int(now.timeIntervalSince1970))"),
                type: amendment.type,
                amount: Money(unchecked: amendment.amountMinor, currency: amendment.currency),
                accountID: amendment.accountID,
                destinationAccountID: amendment.destinationAccountID,
                occurredAt: amendment.occurredAt,
                merchantID: amendment.merchantID,
                categoryID: amendment.categoryID,
                note: amendment.note,
                source: .manual
            )
            let event = try EconomicEventFactory.makeEvent(for: command, account: account, destination: destination)
            let replacement = Transaction(
                id: newID, accountID: amendment.accountID,
                destinationAccountID: amendment.destinationAccountID, type: amendment.type,
                amount: command.amount, occurredAt: amendment.occurredAt,
                merchantID: amendment.merchantID, categoryID: amendment.categoryID,
                note: amendment.note, source: .manual, createdAt: now, updatedAt: now
            )

            // 原记录 → 冲销 + 作废事件（历史保留）
            try db.run(
                "UPDATE transactions SET financial_status = ?, updated_at = ? WHERE id = ?",
                [.text(FinancialStatus.reversed.rawValue), .text(ISO8601.string(from: now)),
                 .text(transactionID.rawValue.uuidString)]
            )
            try db.run("UPDATE economic_events SET voided = 1 WHERE transaction_id = ?",
                       [.text(transactionID.rawValue.uuidString)])

            // 新记录 + 事件 + 关系链 + 版本 + 审计
            try Self.insertTransactionRow(db, replacement)
            try Self.insertEventRow(db, event, createdAt: now)
            try db.run(
                "INSERT INTO transaction_relations (id,from_transaction_id,to_transaction_id,relation_type,reason,created_at) VALUES (?,?,?,?,?,?)",
                [
                    .text(UUID().uuidString), .text(transactionID.rawValue.uuidString),
                    .text(newID.rawValue.uuidString), .text(TransactionRelationType.reversal.rawValue),
                    .text(reason ?? "编辑更正"), .text(ISO8601.string(from: now)),
                ]
            )
            try db.execute("UPDATE ledger_metadata SET current_version = current_version + 1 WHERE id = 1")
            try Self.insertAuditRow(db, AuditEvent(
                actorType: .user, actorID: nil, actionType: .amendTransaction,
                targetType: "transaction", targetID: newID.rawValue.uuidString,
                result: reason ?? "编辑更正", createdAt: now
            ))
            try db.execute("COMMIT")
            return replacement
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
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
             cadence_month,cadence_weekday,cadence_every,next_due_at,is_paused,note,created_at,generated_count)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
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
            try? db.execute("ROLLBACK")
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
            generatedCount: Int(row["generated_count"]?.int ?? 0)
        )
    }
}

// MARK: - 清空数据（隐私政策必须能兑现的能力）

public struct WipeReport: Sendable {
    public let deletedRows: [String: Int]
    public var total: Int { deletedRows.values.reduce(0, +) }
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
    public func wipeAllData() async throws -> WipeReport {
        let tables = [
            "economic_effects", "economic_events",          // 事件与效应（余额重放的来源）
            "transaction_relations", "transaction_operations", "transactions",
            "recurring_occurrences", "recurring_plans",
            "category_budgets", "interventions", "priority_decisions", "financial_episodes",
            "learning_log", "memory_items", "personal_model_snapshots",
            "action_executions", "actions", "goals",
            "ai_runs", "audit_events", "app_settings",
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
            // 账本版本归零：重放从一个干净的起点开始（不归零会让版本号虚高）
            try db.execute("UPDATE ledger_metadata SET current_version = 0 WHERE id = 1")
            try db.execute("COMMIT")
            report = WipeReport(deletedRows: deleted)
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
        // WAL 收缩：清空后让文件也真正变小（否则磁盘占用不变，用户会觉得"没删掉"）
        try? db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try? db.execute("VACUUM")
        return report
    }
}
