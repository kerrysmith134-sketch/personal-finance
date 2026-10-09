import Foundation
import YuzhangDomain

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
            throw LedgerError.categoryNameTaken(newName)
        }
        try db.run("UPDATE categories SET name = ? WHERE id = ?",
                   [.text(newName), .text(id.rawValue.uuidString)])
    }

    /// 删除分类（PRD §7.3：该分类下交易移至「其他」）。
    public func deleteCategory(_ id: CategoryID) async throws {
        guard let fallback = try await findCategory(named: "其他") else {
            throw LedgerError.accountNotFound(AccountID()) // 复用错误通道；「其他」必存在（冷启动预置）
        }
        if fallback.id == id { return } // 「其他」本身不可删
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.run("UPDATE transactions SET category_id = ? WHERE category_id = ?",
                       [.text(fallback.id.rawValue.uuidString), .text(id.rawValue.uuidString)])
            try db.run("UPDATE merchants SET default_category_id = ? WHERE default_category_id = ?",
                       [.text(fallback.id.rawValue.uuidString), .text(id.rawValue.uuidString)])
            try db.run("DELETE FROM categories WHERE id = ?",
                       [.text(id.rawValue.uuidString)])
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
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

    /// 「语帐如何理解我」：已学习的商户→分类映射（可解释、可撤销）。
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
        let rows = try db.rows("SELECT id, name, is_default FROM categories WHERE name = ?", [.text(name)])
        guard let row = rows.first,
              let idText = row["id"]?.text, let id = UUID(uuidString: idText),
              let name_ = row["name"]?.text else { return nil }
        return CategoryRecord(id: CategoryID(id), name: name_, isDefault: (row["is_default"]?.int ?? 0) == 1)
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
        try db.rows("SELECT id, name, is_default FROM categories ORDER BY sort_order").map { row in
            CategoryRecord(
                id: CategoryID(UUID(uuidString: row["id"]?.text ?? "") ?? UUID()),
                name: row["name"]?.text ?? "",
                isDefault: (row["is_default"]?.int ?? 0) == 1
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
