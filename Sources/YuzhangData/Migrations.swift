import Foundation
import YuzhangShared

// 迁移规范（docs/03 §4）：版本化、单向、Fail Closed —— invariant 不过就拒绝启动写入。
// 001 基线对应 Migrations/001_initial.sql；两处必须同步维护（测试校验一致性）。

enum Migrations {
    static let latestVersion: Int64 = 36

    static let migration001 = """
    -- 语账 Ledger 基线（Truth 表族 + 版本表）
    -- 金额恒正（CHECK > 0），方向由 type / economic_effects.effect_direction 承载（INV 真值语义）。

    CREATE TABLE accounts (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        type TEXT NOT NULL CHECK (type IN ('cash','bank','eWallet','creditCard')),
        currency_code TEXT NOT NULL,
        initial_balance_minor INTEGER NOT NULL DEFAULT 0,
        is_default INTEGER NOT NULL DEFAULT 0,
        status TEXT NOT NULL CHECK (status IN ('active','archived')),
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );

    CREATE TABLE categories (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        sort_order INTEGER NOT NULL DEFAULT 0,
        is_default INTEGER NOT NULL DEFAULT 0
    );

    CREATE TABLE merchants (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        normalized_name TEXT NOT NULL,
        default_category_id TEXT REFERENCES categories(id)
    );
    CREATE INDEX idx_merchants_normalized ON merchants(normalized_name);

    CREATE TABLE transactions (
        id TEXT PRIMARY KEY,
        account_id TEXT NOT NULL REFERENCES accounts(id),
        destination_account_id TEXT REFERENCES accounts(id),
        type TEXT NOT NULL CHECK (type IN ('income','expense','transfer','refund')),
        amount_minor INTEGER NOT NULL CHECK (amount_minor > 0),
        currency_code TEXT NOT NULL,
        occurred_at TEXT NOT NULL,
        merchant_id TEXT REFERENCES merchants(id),
        category_id TEXT REFERENCES categories(id),
        note TEXT,
        source TEXT NOT NULL CHECK (source IN ('voice','text','manual','siri','import')),
        financial_status TEXT NOT NULL DEFAULT 'active' CHECK (financial_status IN ('active','deleted','reversed')),
        workflow_status TEXT NOT NULL DEFAULT 'confirmed' CHECK (workflow_status IN ('draft','pendingConfirmation','confirmed','rejected')),
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );
    CREATE INDEX idx_transactions_occurred_at ON transactions(occurred_at);
    CREATE INDEX idx_transactions_account ON transactions(account_id);
    CREATE INDEX idx_transactions_category ON transactions(category_id);
    CREATE INDEX idx_transactions_merchant ON transactions(merchant_id);

    -- 幂等兜底：DB UNIQUE 约束，应用层不信任内存判重（docs/02 §6）。
    CREATE TABLE transaction_operations (
        id TEXT PRIMARY KEY,
        idempotency_key TEXT NOT NULL UNIQUE,
        operation_type TEXT NOT NULL,
        transaction_id TEXT NOT NULL REFERENCES transactions(id),
        created_at TEXT NOT NULL
    );

    CREATE TABLE economic_events (
        id TEXT PRIMARY KEY,
        transaction_id TEXT NOT NULL REFERENCES transactions(id),
        event_type TEXT NOT NULL,
        occurred_at TEXT NOT NULL,
        created_at TEXT NOT NULL
    );
    CREATE INDEX idx_economic_events_transaction ON economic_events(transaction_id);

    CREATE TABLE economic_effects (
        id TEXT PRIMARY KEY,
        event_id TEXT NOT NULL REFERENCES economic_events(id),
        account_id TEXT NOT NULL REFERENCES accounts(id),
        effect_direction TEXT NOT NULL CHECK (effect_direction IN ('increase','decrease')),
        amount_minor INTEGER NOT NULL CHECK (amount_minor > 0),
        currency_code TEXT NOT NULL
    );
    CREATE INDEX idx_economic_effects_event ON economic_effects(event_id);
    CREATE INDEX idx_economic_effects_account ON economic_effects(account_id);

    -- 单行版本表：LedgerVersion 原子递增（docs/02 §6）。
    CREATE TABLE ledger_metadata (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        current_version INTEGER NOT NULL
    );
    INSERT INTO ledger_metadata (id, current_version) VALUES (1, 0);

    CREATE TABLE audit_events (
        id TEXT PRIMARY KEY,
        actor_type TEXT NOT NULL CHECK (actor_type IN ('user','system','agent','llm')),
        actor_id TEXT,
        action_type TEXT NOT NULL,
        target_type TEXT NOT NULL,
        target_id TEXT,
        result TEXT NOT NULL,
        created_at TEXT NOT NULL
    );
    """

    /// 升级前快照：`<库文件>.backup-v<旧版本号>`。同版本号重复升级时覆盖旧备份
    /// （备份是为了"升级出问题能回退"，不是审计档案，叠多份只会占空间）。
    static func backupBeforeUpgrade(db: SQLiteDatabase, fromVersion: Int64) throws {
        let escaped = db.path.replacingOccurrences(of: "'", with: "''")
        let destination = escaped + ".backup-v\(fromVersion)"
        try? FileManager.default.removeItem(atPath: db.path + ".backup-v\(fromVersion)")
        try db.execute("VACUUM INTO '\(destination)'")
    }

    static func apply(to db: SQLiteDatabase) throws {
        let current = try db.scalarInt("PRAGMA user_version", column: "user_version") ?? 0
        guard current <= latestVersion else {
            // 数据库比代码新：Fail Closed，禁止写入。
            throw DatabaseError.executionFailed(
                sql: "PRAGMA user_version",
                message: "database version \(current) is newer than supported \(latestVersion)"
            )
        }
        // 真升级（v1+ → 更新）前先留一份**升级前**的完整快照。
        // v11 这类重建表迁移不可逆：没有它，升级中途失败时用户只有一条路——接受损坏。
        // 用 VACUUM INTO 而不是拷文件：它产出一条 SQL 里的一致性快照，会把 WAL 里的数据一并收进来。
        if current > 0, current < latestVersion {
            try backupBeforeUpgrade(db: db, fromVersion: current)
        }
        if current < 1 {
            try applyStep(db, migration001, toVersion: 1)
        }
        if current < 2 {
            try applyStep(db, migration002GoalsActions, toVersion: 2)
        }
        if current < 3 {
            try applyStep(db, migration003AIRuntime, toVersion: 3)
        }
        if current < 4 {
            try applyStep(db, migration004PersonalModel, toVersion: 4)
        }
        if current < 5 {
            try applyStep(db, migration005ChiefOfStaff, toVersion: 5)
        }
        if current < 6 {
            try applyStep(db, migration006IncomeCategories, toVersion: 6)
        }
        if current < 7 {
            try applyStep(db, migration007AppSettings, toVersion: 7)
        }
        if current < 8 {
            try applyStep(db, migration008CategoryBudgets, toVersion: 8)
        }
        if current < 9 {
            try applyStep(db, migration009Corrections, toVersion: 9)
        }
        if current < 10 {
            try applyStep(db, migration010RecurringPlans, toVersion: 10)
        }
        if current < 11 {
            // 011 要**重建 transactions 表**，必须走专用流程（见 applyTableRebuild）
            try applyTableRebuild(db, migration011TransactionOrigin, toVersion: 11)
        }
        if current < 12 {
            try applyStep(db, migration012LearnedCategoryKeywords, toVersion: 12)
        }
        if current < 13 {
            // 013 重建 transaction_relations（改 CHECK），与 011 同类：需要专用流程。
            try applyTableRebuild(db, migration013Reimbursement, toVersion: 13)
        }
        if current < 14 {
            try applyStep(db, migration014CategorySplits, toVersion: 14)
        }
        if current < 15 {
            // 015 含 `ALTER TABLE ADD COLUMN`——重开库时必须能安全重跑。
            try applyAddColumn(db, migration015BeneficiaryTags, toVersion: 15, guardedColumns: [
                (table: "transactions", column: "beneficiary_tag_id"),
            ])
        }
        if current < 16 {
            try applyStep(db, migration016LearningEvents, toVersion: 16)
        }
        if current < 17 {
            // 017：回测要按**输入方式**收窄口径（否则无关模态的好成绩会稀释结论）
            try applyAddColumn(db, migration017ApplicationModality, toVersion: 17, guardedColumns: [
                (table: "learning_applications", column: "measured_modality"),
            ])
        }
        if current < 18 {
            try applyAddColumn(db, migration018RecurringBeneficiary, toVersion: 18, guardedColumns: [
                (table: "recurring_plans", column: "beneficiary_tag_id"),
            ])
        }
        if current < 19 {
            // 019 要去掉 transactions.type 的枚举 CHECK，必须重建表（同 011 的专用流程）
            try applyTableRebuild(db, migration019AdjustmentType, toVersion: 19)
        }

        if current < 20 {
            // 020：AI 学习事件的 **Outbox**。
            // 学习写入失败时不能让"用户改了分类"这条信号凭空消失，
            // 也不能让它拖垮记账本身（账本是事实，学习是派生）。
            // 失败的事件先落 outbox，之后重试；重试用尽仍失败则**留痕**（attempts/last_error）。
            try applyStep(db, migration020LearningOutbox, toVersion: 20)
        }

        if current < 21 {
            // 021：账本世代（generation）。
            // 为什么需要它（C-05）：wipe 之后版本归 0，于是"擦除后的新账本"与"从未用过的账本"
            // 版本号完全相同——任何以版本为键的快照/缓存/证据 ID 都可能把清空前的东西
            // 当成"当前账本"复用。世代号在擦除时 +1，让两段账本历史**永不混淆**。
            try applyAddColumn(db, migration021LedgerGeneration, toVersion: 21, guardedColumns: [
                (table: "ledger_metadata", column: "ledger_generation"),
            ])
        }

        if current < 22 {
            // 022：导入批次与校准操作的**留痕表**（B-35 / B-30）。
            // 这两类记录描述"发生过什么操作"，不是账目本身——但用户与审计需要它们：
            // 进程被杀后能知道上次导入进了多少；对账冲突时能查到前值与目标值。
            try applyStep(db, migration022OperationRecords, toVersion: 22)
        }

        if current < 23 {
            // 023：**分析版本**（A-12/A-22）。
            // 既有契约：`current_version` 只表示"金融事实"变化；分类名/备注/报销状态等
            // 描述性元数据不推进它。但以版本为键的缓存/报表确实会过期——
            // 所以单独加一个 analysis_version：只在这些"看的东西变了"时 +1。
            try applyAddColumn(db, migration023AnalysisVersion, toVersion: 23, guardedColumns: [
                (table: "ledger_metadata", column: "analysis_version"),
            ])
        }

        if current < 24 {
            // 024：Agent 运行与工具结果留痕（P1-4）：检查点已落盘，这里补"查了什么、拿到什么"。
            try applyStep(db, migration024AgentRunRecords, toVersion: 24)
        }

        if current < 25 {
            // 025：模型调用归属到 Agent 运行（ai_runs.agent_run_id）。
            // 不用外键：ai_runs（003）早于 agent_runs（024）建表，SQLite 的 ALTER 加不了外键；
            // 关联由写入方保证（RecordingLLMGateway 从当前运行上下文取）。
            try applyAddColumn(db, migration025AIRunAgentLink, toVersion: 25, guardedColumns: [
                (table: "ai_runs", column: "agent_run_id"),
            ])
        }

        if current < 26 {
            // 026：运行留痕记下"看到的账本版本"（证据要能对应到具体一版数据）。
            try applyAddColumn(db, migration026AgentRunLedgerVersion, toVersion: 26, guardedColumns: [
                (table: "agent_runs", column: "ledger_version"),
            ])
        }

        if current < 27 {
            // 027：Episode 按 **key** 去重，而不是按 id。
            // 去重键的语义本来就是 key（"同一话题合并，避免重复打扰"）——
            // 005 建的是普通索引，同一个话题第二次浮现会开出第二行，
            // 于是状态机（detected→…→resolved）根本接不上：新话题行永远停在初始态。
            // 先删重复再建 UNIQUE：历史库可能已有重复行，迁移必须能把它修好，
            // 而不是假设一个干净的库（那正是 Fail Closed 的反面）。
            try applyStep(db, migration027EpisodeKeyUnique, toVersion: 27)
        }

        if current < 28 {
            // 028：fx 快照三列一等化（多币种统计折算的前提）。
            // 此前 fxRate 只落在 audit_events.result 字符串里（"ok fx=0.052 USD→CNY"），
            // 统计层拿不到快照汇率——外币交易只能被整体排除，无法折算进消费报表。
            // 三列：折算所用汇率 / 折算后的效应金额 / 效应币种。旧库行为 NULL → 统计层回落"排除"。
            try applyAddColumn(db, migration028FxSnapshot, toVersion: 28, guardedColumns: [
                (table: "transactions", column: "fx_rate"),
                (table: "transactions", column: "effect_amount_minor"),
                (table: "transactions", column: "effect_currency_code"),
            ])
        }

        if current < 29 {
            // 029：单笔汇率校正（U5）。银行实际入账 ≠ 中间价折算时，
            // 用户可改效应金额（含货币转换费）。统计与余额都用校正值。
            try applyAddColumn(db, migration029FxManualOverride, toVersion: 29, guardedColumns: [
                (table: "transactions", column: "corrected_effect_amount_minor"),
            ])
        }

        if current < 30 {
            // 030：执行信封（PRD v3 / docs/37 S1）。
            // 代理动作此前散落在 AppModel 里，没有统一的授权/验证/撤销语义；
            // 信封把"一次代理动作"变成可校验的值 + 状态机 + 审计行（INV-21/22）。
            // 表数约束（docs/03 封顶 35–45）：本迁移只加 2 张表，替代零散的动作记录。
            try applyStep(db, migration030ActionEnvelopes, toVersion: 30)
        }

        if current < 31 {
            // 031：订阅取消的验证记录（S2，PRD v3 D3「结果导向」）。
            // 用户说"取消了"之后，要有一个可验证的凭证：等一个周期+宽限期，
            // 账本里没有该商户的同额扣款 → 已验证省下；又扣了 → 取消没生效。
            try applyStep(db, migration031SubscriptionCancellations, toVersion: 31)
        }

        if current < 32 {
            // 032：领域事件队列（YuZhang 2.0 / 常驻运行时，S6）。
            // 为什么需要：此前"写入后立刻评估"是内存里的动作，进程一崩这次评估就丢了，
            // 下次启动没人知道"上一版账本还没被评估过"。事件先落库再消费（幂等、可恢复）。
            try applyStep(db, migration032DomainEvents, toVersion: 32)
        }

        if current < 33 {
            // 033：负债条款（C12-B，用户拍板：负债是一等实体）。
            // 只存"条款与解释"（额度/账单日/还款日/利率/最低还款），不改账本真值。
            try applyStep(db, migration033LiabilityTerms, toVersion: 33)
        }

        if current < 34 {
            // 034：负债账单留档（C12-B v3）。每期只存派生摘要，不存交易。
            try applyStep(db, migration034LiabilityStatements, toVersion: 34)
        }

        if current < 35 {
            // 035：负债费用（C12-B v5）：年费/一次性手续费。
            try applyAddColumn(db, migration035LiabilityFees, toVersion: 35, guardedColumns: [
                (table: "liability_accounts", column: "annual_fee_minor"),
                (table: "liability_accounts", column: "origination_fee_minor"),
            ])
        }

        if current < 36 {
            // 036：预测留痕（审计 P1-10）。每天发布的支出预测落一行，到期后回填实际值——
            // 校准闭环（发布 → 对账 → 记分 → 校准下一次）的事实基础。
            try applyStep(db, migration036ForecastRecords, toVersion: 36)
        }

        // **每次打开都对账与校验**（不只升级时）：
        //  · 表重建类迁移会连带丢掉旧索引，而已经升到最新版的库不会重跑迁移——
        //    只靠迁移修不回来（版本号早就是 19 了）。
        //  · schema 半残但版本号正确是最难查的状态：所有查询都可能悄悄变慢/失败。
        //    宁可打开时 Fail Closed，也不要在用户记账时报一个看不懂的错。
        try reconcileIndexes(db)
        try verifySchema(db)
    }

    static let migration030ActionEnvelopes = """
    CREATE TABLE IF NOT EXISTS action_envelopes (
        id TEXT PRIMARY KEY,
        capability TEXT NOT NULL,
        intent TEXT NOT NULL,
        evidence_json TEXT NOT NULL,
        impact_json TEXT NOT NULL,
        preview_text TEXT NOT NULL,
        autonomy_level TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        undo_json TEXT,
        state TEXT NOT NULL,
        idempotency_key TEXT NOT NULL UNIQUE,
        failure_reason TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        authorized_at TEXT,
        verified_at TEXT,
        revoked_at TEXT
    );
    CREATE INDEX IF NOT EXISTS idx_action_envelopes_state ON action_envelopes(state, created_at);

    CREATE TABLE IF NOT EXISTS action_audit (
        id TEXT PRIMARY KEY,
        envelope_id TEXT NOT NULL REFERENCES action_envelopes(id),
        event TEXT NOT NULL,
        actor TEXT NOT NULL,
        detail TEXT,
        created_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_action_audit_envelope ON action_audit(envelope_id, created_at);
    """

    static let migration031SubscriptionCancellations = """
    CREATE TABLE IF NOT EXISTS subscription_cancellations (
        id TEXT PRIMARY KEY,
        merchant_id TEXT NOT NULL,
        merchant_name TEXT NOT NULL,
        amount_minor INTEGER NOT NULL CHECK (amount_minor > 0),
        currency_code TEXT NOT NULL,
        interval_days INTEGER NOT NULL CHECK (interval_days > 0),
        cancelled_at TEXT NOT NULL,
        expected_next_charge_at TEXT NOT NULL,
        state TEXT NOT NULL,
        verified_at TEXT,
        charged_again_transaction_id TEXT,
        created_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_cancellations_state ON subscription_cancellations(state, created_at);
    """

    static let migration032DomainEvents = """
    CREATE TABLE IF NOT EXISTS domain_events (
        id TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        occurred_at TEXT NOT NULL,
        dedupe_key TEXT NOT NULL UNIQUE,
        payload TEXT NOT NULL DEFAULT '{}',
        status TEXT NOT NULL DEFAULT 'pending'
            CHECK (status IN ('pending','processing','processed','failed')),
        attempts INTEGER NOT NULL DEFAULT 0,
        last_error TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_domain_events_pending
        ON domain_events(status, occurred_at);
    """

    static let migration033LiabilityTerms = """
    CREATE TABLE IF NOT EXISTS liability_accounts (
        account_id TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        credit_limit_minor INTEGER,
        apr_bps INTEGER NOT NULL DEFAULT 0,
        statement_day INTEGER,
        due_day INTEGER,
        minimum_payment_bps INTEGER,
        minimum_payment_minor INTEGER,
        original_principal_minor INTEGER,
        monthly_installment_minor INTEGER,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );
    """

    static let migration034LiabilityStatements = """
    CREATE TABLE IF NOT EXISTS liability_statements (
        account_id TEXT NOT NULL,
        period_start TEXT NOT NULL,
        period_end TEXT NOT NULL,
        spend_minor INTEGER NOT NULL DEFAULT 0,
        refunds_minor INTEGER NOT NULL DEFAULT 0,
        payments_minor INTEGER NOT NULL DEFAULT 0,
        net_increase_minor INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        PRIMARY KEY (account_id, period_start)
    );
    """

    static let migration035LiabilityFees = """
    ALTER TABLE liability_accounts ADD COLUMN annual_fee_minor INTEGER;
    ALTER TABLE liability_accounts ADD COLUMN origination_fee_minor INTEGER;
    """

    /// 期望存在的次级索引。用 `IF NOT EXISTS` 保证幂等（每次打开跑一遍是安全的）。
    static let expectedIndexes: [String] = [
        "CREATE INDEX IF NOT EXISTS idx_transactions_occurred_at ON transactions(occurred_at)",
        "CREATE INDEX IF NOT EXISTS idx_transactions_account ON transactions(account_id)",
        "CREATE INDEX IF NOT EXISTS idx_transactions_category ON transactions(category_id)",
        "CREATE INDEX IF NOT EXISTS idx_transactions_merchant ON transactions(merchant_id)",
        "CREATE INDEX IF NOT EXISTS idx_transactions_beneficiary ON transactions(beneficiary_tag_id)",
        "CREATE INDEX IF NOT EXISTS idx_relations_from ON transaction_relations(from_transaction_id)",
        "CREATE INDEX IF NOT EXISTS idx_splits_transaction ON transaction_category_splits(transaction_id)",
        "CREATE INDEX IF NOT EXISTS idx_splits_category ON transaction_category_splits(category_id)",
        "CREATE INDEX IF NOT EXISTS idx_learning_outbox_created ON learning_outbox(created_at)",
        "CREATE INDEX IF NOT EXISTS idx_import_batches_started ON import_batches(started_at)",
        "CREATE INDEX IF NOT EXISTS idx_calibration_ops_created ON calibration_operations(created_at)",
        "CREATE INDEX IF NOT EXISTS idx_agent_runs_started ON agent_runs(started_at)",
        "CREATE INDEX IF NOT EXISTS idx_agent_tool_results_run ON agent_tool_results(run_id)",
    ]

    static func reconcileIndexes(_ db: SQLiteDatabase) throws {
        for ddl in expectedIndexes { try db.execute(ddl) }
    }

    /// 迁移后的语义校验（Fail Closed）：关键表与关键列必须真的存在。
    ///
    /// 只校验**重建过/扩展过**的对象：它们才是"版本号对了但 schema 没到位"的高发区。
    static func verifySchema(_ db: SQLiteDatabase) throws {
        let tables = [
            "accounts", "transactions", "transaction_relations", "economic_events",
            "economic_effects", "transaction_operations", "ledger_metadata",
            "beneficiary_tags", "transaction_category_splits",
            "import_batches", "calibration_operations",
            "agent_runs", "agent_tool_results",
            "action_envelopes", "action_audit", "subscription_cancellations",
            "domain_events", "liability_accounts", "liability_statements",
            "forecast_records",
        ]
        for table in tables {
            let rows = try db.rows(
                "SELECT 1 AS v FROM sqlite_master WHERE type = 'table' AND name = ?",
                [.text(table)]
            )
            guard !rows.isEmpty else {
                throw DatabaseError.executionFailed(sql: "schema", message: "迁移后缺少表：\(table)")
            }
        }
        let columns: [(table: String, column: String)] = [
            ("transactions", "raw_input"),
            ("transactions", "receipt_path"),
            ("transactions", "reimbursement"),
            ("transactions", "beneficiary_tag_id"),
            ("learning_applications", "measured_modality"),
            ("recurring_plans", "beneficiary_tag_id"),
            ("ledger_metadata", "ledger_generation"),
            ("ledger_metadata", "analysis_version"),
            ("ai_runs", "agent_run_id"),
            ("agent_runs", "ledger_version"),
        ]
        for expected in columns {
            let rows = try db.rows(
                "SELECT 1 AS v FROM pragma_table_info(?) WHERE name = ?",
                [.text(expected.table), .text(expected.column)]
            )
            guard !rows.isEmpty else {
                throw DatabaseError.executionFailed(
                    sql: "schema", message: "迁移后缺少列：\(expected.table).\(expected.column)"
                )
            }
        }
    }

    /// 含 `ALTER TABLE ADD COLUMN` 的迁移：**列已存在时视为已应用**。
    ///
    /// 为什么需要它：`ALTER TABLE ADD COLUMN` **不幂等**（再跑一次报 "duplicate column name"）。
    /// 而迁移并非只在"往前跑一次"时执行——`testMigration*` 会把 `user_version` 压回旧值
    /// 以复现"老库升级"路径，重开库于是会**重跑**这些步骤。
    /// 让纯加列迁移可安全重跑，比断言"它只会跑一次"更稳。
    ///
    /// 只对**预先登记的列**做这个例外：真正的危险是**静默跳过**一条迁移，
    /// 所以必须先确认列确实在，才允许跳过；否则照原样把错误抛出去。
    private static func applyAddColumn(
        _ db: SQLiteDatabase, _ sql: String, toVersion v: Int64,
        guardedColumns: [(table: String, column: String)]
    ) throws {
        do {
            try applyStep(db, sql, toVersion: v)
        } catch {
            let allPresent = guardedColumns.allSatisfy { hasColumn(db, table: $0.table, column: $0.column) }
            // **只有"列已存在"才能推断这条迁移已经生效过**。
            //
            // 修前：任何错误 + 列都在 → 补版本戳。于是一条多语句迁移
            // （例如 015 的 建表 + ALTER + 建索引）如果**在建表/建索引时**失败，
            // 而列恰好因为更早的部分执行而存在，就会被标成"已迁移"，
            // 后面那些语句永远不会再跑——schema 半残，但版本号看着是对的。
            //
            // 现在：错误必须是 SQLite 的 duplicate-column，才有资格走"补版本戳"。
            guard allPresent, isDuplicateColumnFailure(error) else { throw error }
            try applyStep(db, "SELECT 1;", toVersion: v)
        }
    }

    /// 这个错误是不是"列已存在"（SQLite: `duplicate column name: x`）。
    ///
    /// 单独成函数并 internal 是为了让测试能直接钉住判定口径——
    /// 错误分类错了比错误本身更难查：它会把"没跑"伪装成"跑过了"。
    static func isDuplicateColumnFailure(_ error: Error) -> Bool {
        guard case let DatabaseError.executionFailed(_, message) = error else { return false }
        return message.lowercased().contains("duplicate column name")
    }

    /// 该表是否已有这一列（SQLite 的 pragma 表值函数）。
    private static func hasColumn(_ db: SQLiteDatabase, table: String, column: String) -> Bool {
        (try? db.rows("SELECT 1 FROM pragma_table_info(?) WHERE name = ?", [.text(table), .text(column)]))?
            .isEmpty == false
    }

    /// 单步迁移：独立事务 + 版本戳；失败整体回滚（docs/03 §4）。
    private static func applyStep(_ db: SQLiteDatabase, _ sql: String, toVersion v: Int64) throws {
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.execute(sql)
            try db.execute("PRAGMA user_version = \(v)")
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
    }

    /// 重建表专用迁移：**先关外键**，再在一个事务里换表，最后做外键自检。
    ///
    /// 为什么不能用 applyStep：`transaction_operations.transaction_id` 外键指向 `transactions`，
    /// 且已有子行。开着外键 `DROP TABLE transactions` 会直接以
    /// `FOREIGN KEY constraint failed` 失败——**所有老用户的升级都会卡在这里**（实测踩到）。
    /// SQLite 官方 12 步流程的第一步就是 `PRAGMA foreign_keys=OFF`；
    /// 而且这个 PRAGMA **在事务内会被静默忽略**，所以必须在 BEGIN 之前设置。
    private static func applyTableRebuild(_ db: SQLiteDatabase, _ sql: String, toVersion v: Int64) throws {
        try db.execute("PRAGMA foreign_keys=OFF")
        // 兜底：任何出口都尝试把外键打开。失败在这里只能留痕（错误路径已有原始错误在传播）；
        // 成功路径由下面的**显式**重开负责——重开失败 = 连接此后没有外键保护，必须让升级失败而不是静默。
        defer {
            do { try db.execute("PRAGMA foreign_keys=ON") }
            catch { YuzhangLog.warning("恢复外键约束失败（连接可能没有外键保护）：\(error)") }
        }

        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.execute(sql)
            // 换表后必须自检：不能留下悬空引用（有任何违例就整体回滚，宁可升级失败也不留坏数据）
            let violations = try db.rows("PRAGMA foreign_key_check")
            guard violations.isEmpty else {
                throw DatabaseError.executionFailed(
                    sql: "PRAGMA foreign_key_check",
                    message: "表重建后存在 \(violations.count) 处外键违例，已回滚"
                )
            }
            try db.execute("PRAGMA user_version = \(v)")
            try db.execute("COMMIT")
        } catch {
            db.rollbackLoggingFailure()
            throw error
        }
        // 成功路径：显式重开外键——失败就抛（不能让连接在"没有外键保护"的状态下继续工作）。
        try db.execute("PRAGMA foreign_keys=ON")
    }

    /// 011：账目保留**原始输入**与**小票图片路径**。
    ///
    /// 用户反馈："点开也没保存原始的输入（语音和图片），做不到追溯和手动修正。"
    /// 确实——`rawInput` 此前只用来算幂等键，没落库。没有它，用户看到金额不对时
    /// 无从判断是识别错了还是当时说错了，也就谈不上修正。
    /// 只存图片的**路径**不存二进制：账本库要保持小而快，图片放沙盒文件系统。
    ///
    /// 实现上必须**重建表**（而不是 ALTER ADD COLUMN）：`transactions.source` 上有一条
    /// `CHECK (source IN ('voice','text','manual','siri','import'))` —— 它把领域枚举
    /// 抄进了 schema，于是每加一个来源（这次的 receipt / recurring）都需要重建表。
    /// 既然要重建，就把这条 CHECK **去掉**：来源的取值由领域层把关，
    /// schema 不该成为每次扩展的绊脚石（其余约束原样保留）。
    ///
    /// 这是 SQLite 官方推荐的 12 步流程的紧凑写法，全程在一个迁移事务里。
    static let migration011TransactionOrigin = """
    CREATE TABLE transactions_new (
        id TEXT PRIMARY KEY,
        account_id TEXT NOT NULL REFERENCES accounts(id),
        destination_account_id TEXT REFERENCES accounts(id),
        type TEXT NOT NULL CHECK (type IN ('income','expense','transfer','refund')),
        amount_minor INTEGER NOT NULL CHECK (amount_minor > 0),
        currency_code TEXT NOT NULL,
        occurred_at TEXT NOT NULL,
        merchant_id TEXT REFERENCES merchants(id),
        category_id TEXT REFERENCES categories(id),
        note TEXT,
        raw_input TEXT,
        receipt_path TEXT,
        source TEXT NOT NULL,
        financial_status TEXT NOT NULL DEFAULT 'active' CHECK (financial_status IN ('active','deleted','reversed')),
        workflow_status TEXT NOT NULL DEFAULT 'confirmed' CHECK (workflow_status IN ('draft','pendingConfirmation','confirmed','rejected')),
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );
    INSERT INTO transactions_new
        (id,account_id,destination_account_id,type,amount_minor,currency_code,occurred_at,
         merchant_id,category_id,note,source,financial_status,workflow_status,created_at,updated_at)
    SELECT id,account_id,destination_account_id,type,amount_minor,currency_code,occurred_at,
           merchant_id,category_id,note,source,financial_status,workflow_status,created_at,updated_at
    FROM transactions;
    DROP TABLE transactions;
    ALTER TABLE transactions_new RENAME TO transactions;
    CREATE INDEX idx_transactions_occurred_at ON transactions(occurred_at);
    CREATE INDEX idx_transactions_account ON transactions(account_id);
    CREATE INDEX idx_transactions_category ON transactions(category_id);
    CREATE INDEX idx_transactions_merchant ON transactions(merchant_id);
    """

    /// 019：对账（余额校准）引入新的交易类型 `adjustment`，而 `transactions.type` 上的
    /// 枚举 CHECK 写死了类型清单——每加一种类型都要重建一次表。
    /// 既然要重建，就**把 type 的 CHECK 去掉**：取值由领域层（`TransactionType`）把关，
    /// schema 不该成为每次扩展的绊脚石（011 对 `source` 已做过同样的事，教训同源）。
    /// 其余列与约束**逐字保留**（含 013 的 reimbursement、015 的 beneficiary_tag_id 与全部索引）。
    static let migration019AdjustmentType = """
    CREATE TABLE transactions_new (
        id TEXT PRIMARY KEY,
        account_id TEXT NOT NULL REFERENCES accounts(id),
        destination_account_id TEXT REFERENCES accounts(id),
        type TEXT NOT NULL,
        amount_minor INTEGER NOT NULL CHECK (amount_minor > 0),
        currency_code TEXT NOT NULL,
        occurred_at TEXT NOT NULL,
        merchant_id TEXT REFERENCES merchants(id),
        category_id TEXT REFERENCES categories(id),
        note TEXT,
        raw_input TEXT,
        receipt_path TEXT,
        source TEXT NOT NULL,
        financial_status TEXT NOT NULL DEFAULT 'active' CHECK (financial_status IN ('active','deleted','reversed')),
        workflow_status TEXT NOT NULL DEFAULT 'confirmed' CHECK (workflow_status IN ('draft','pendingConfirmation','confirmed','rejected')),
        reimbursement TEXT NOT NULL DEFAULT 'notApplicable' CHECK (reimbursement IN ('notApplicable','pending','received','writtenOff')),
        beneficiary_tag_id TEXT REFERENCES beneficiary_tags(id),
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );
    INSERT INTO transactions_new
        (id,account_id,destination_account_id,type,amount_minor,currency_code,occurred_at,
         merchant_id,category_id,note,raw_input,receipt_path,source,
         financial_status,workflow_status,reimbursement,beneficiary_tag_id,created_at,updated_at)
    SELECT id,account_id,destination_account_id,type,amount_minor,currency_code,occurred_at,
           merchant_id,category_id,note,raw_input,receipt_path,source,
           financial_status,workflow_status,reimbursement,beneficiary_tag_id,created_at,updated_at
    FROM transactions;
    DROP TABLE transactions;
    ALTER TABLE transactions_new RENAME TO transactions;
    CREATE INDEX idx_transactions_occurred_at ON transactions(occurred_at);
    CREATE INDEX idx_transactions_account ON transactions(account_id);
    CREATE INDEX idx_transactions_category ON transactions(category_id);
    CREATE INDEX idx_transactions_merchant ON transactions(merchant_id);
    -- **重建表会连带丢掉旧索引**：015 建的 beneficiary 索引必须在这里补回来，
    -- 否则新装/升级用户的 schema 与版本号不一致（版本 19，索引缺失）。
    CREATE INDEX idx_transactions_beneficiary ON transactions(beneficiary_tag_id);
    """

    /// 026：`agent_runs.ledger_version`。
    static let migration026AgentRunLedgerVersion = "ALTER TABLE agent_runs ADD COLUMN ledger_version INTEGER"

    /// 027：Episode 按 key 去重（005 的索引不是 UNIQUE，同一话题会开出第二行）。
    /// 留 `last_transition_at` 最新的一行——那是状态机走得最远的位置；
    /// 用 MAX(rowid)（插入顺序）会挑错：重新浮现的话题后插入，状态却可能更早，
    /// 按插入顺序去重会把状态机**倒回**初始态（那是 Fail Open，不是去重）。
    static let migration027EpisodeKeyUnique = """
    DELETE FROM financial_episodes
    WHERE rowid NOT IN (
        SELECT rowid FROM (
            SELECT rowid, MAX(last_transition_at) OVER (PARTITION BY key) AS latest
            FROM financial_episodes
        ) WHERE last_transition_at = latest
    );
    DROP INDEX IF EXISTS idx_episodes_key;
    CREATE UNIQUE INDEX idx_episodes_key ON financial_episodes(key);
    """

    /// 028：fx 快照三列一等化（多币种统计折算的前提）。
    /// 旧库行为 NULL → 统计层回落"排除"口径（不崩、不编数）。
    static let migration028FxSnapshot = """
    ALTER TABLE transactions ADD COLUMN fx_rate REAL;
    ALTER TABLE transactions ADD COLUMN effect_amount_minor INTEGER;
    ALTER TABLE transactions ADD COLUMN effect_currency_code TEXT;
    """

    /// 036：预测留痕。同一自然日一条（id = yyyy-MM-dd），到期后回填 actual_minor。
    static let migration036ForecastRecords = """
    CREATE TABLE IF NOT EXISTS forecast_records (
        id TEXT PRIMARY KEY,
        made_at TEXT NOT NULL,
        horizon_days INTEGER NOT NULL,
        currency_code TEXT NOT NULL,
        p10_minor INTEGER NOT NULL,
        p50_minor INTEGER NOT NULL,
        p90_minor INTEGER NOT NULL,
        baseline_minor INTEGER,
        ledger_version INTEGER NOT NULL,
        input_snapshot TEXT NOT NULL,
        model_version TEXT NOT NULL,
        segment TEXT,
        actual_minor INTEGER,
        evaluated_at TEXT
    );
    CREATE INDEX IF NOT EXISTS idx_forecast_records_made ON forecast_records(made_at);
    """

    /// 029：单笔汇率校正（U5）。
    /// 银行实际入账 ≠ 中间价折算时，用户可改效应金额（含货币转换费）。
    /// nil = 未校正（用 effectAmountMinor）；非 nil = 已校正（统计与余额都用它）。
    static let migration029FxManualOverride = """
    ALTER TABLE transactions ADD COLUMN corrected_effect_amount_minor INTEGER;
    """

    /// 025：`ai_runs.agent_run_id`。
    static let migration025AIRunAgentLink = "ALTER TABLE ai_runs ADD COLUMN agent_run_id TEXT"

    /// 024：Agent 运行与工具结果留痕。
    static let migration024AgentRunRecords = """
    CREATE TABLE IF NOT EXISTS agent_runs (
        id TEXT PRIMARY KEY,
        question_hash TEXT NOT NULL,
        started_at TEXT NOT NULL,
        elapsed_seconds REAL NOT NULL,
        planning_retries INTEGER NOT NULL DEFAULT 0,
        resumed INTEGER NOT NULL DEFAULT 0,
        degraded_reason TEXT,
        used_ai INTEGER NOT NULL DEFAULT 0,
        tool_names TEXT NOT NULL DEFAULT ''
    );
    CREATE INDEX IF NOT EXISTS idx_agent_runs_started ON agent_runs(started_at);

    CREATE TABLE IF NOT EXISTS agent_tool_results (
        id TEXT PRIMARY KEY,
        run_id TEXT NOT NULL REFERENCES agent_runs(id) ON DELETE CASCADE,
        tool TEXT NOT NULL,
        arguments_json TEXT NOT NULL,
        result_json TEXT NOT NULL,
        created_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_agent_tool_results_run ON agent_tool_results(run_id);
    """

    /// 023：分析版本（元数据变化时 +1，金融版本不变）。
    static let migration023AnalysisVersion = """
    ALTER TABLE ledger_metadata ADD COLUMN analysis_version INTEGER NOT NULL DEFAULT 0;
    """

    /// 022：导入批次与校准操作的留痕。
    static let migration022OperationRecords = """
    CREATE TABLE IF NOT EXISTS import_batches (
        id TEXT PRIMARY KEY,
        source_kind TEXT NOT NULL,
        started_at TEXT NOT NULL,
        finished_at TEXT,
        total_rows INTEGER NOT NULL DEFAULT 0,
        imported INTEGER NOT NULL DEFAULT 0,
        duplicates_skipped INTEGER NOT NULL DEFAULT 0,
        failed_count INTEGER NOT NULL DEFAULT 0,
        categories_created INTEGER NOT NULL DEFAULT 0,
        accounts_created INTEGER NOT NULL DEFAULT 0,
        status TEXT NOT NULL CHECK (status IN ('running','completed','failed'))
    );
    CREATE INDEX IF NOT EXISTS idx_import_batches_started ON import_batches(started_at);

    CREATE TABLE IF NOT EXISTS calibration_operations (
        id TEXT PRIMARY KEY,
        account_id TEXT NOT NULL REFERENCES accounts(id),
        expected_minor INTEGER NOT NULL,
        previous_minor INTEGER NOT NULL,
        delta_minor INTEGER NOT NULL,
        adjustment_transaction_id TEXT,
        ledger_version INTEGER NOT NULL,
        created_at TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_calibration_ops_created ON calibration_operations(created_at);
    """

    /// 021：账本世代号（擦除时 +1，见 C-05）。
    static let migration021LedgerGeneration = """
    ALTER TABLE ledger_metadata ADD COLUMN ledger_generation INTEGER NOT NULL DEFAULT 0;
    """

    /// 020：AI 学习事件的 Outbox（失败可重试，不丢信号）。
    ///
    /// 为什么需要 Outbox 而不是"写失败就算了"：学习数据的价值在于**长期积累**，
    /// 单条静默丢失不会立刻报错，只会让"哪种输入方式容易出错"的结论慢慢变偏——
    /// 而这种偏差没有任何报警会触发。落一行待重试记录，是唯一能让它可被发现的方式。
    static let migration020LearningOutbox = """
    CREATE TABLE IF NOT EXISTS learning_outbox (
        id TEXT PRIMARY KEY,
        payload TEXT NOT NULL,
        created_at TEXT NOT NULL,
        attempts INTEGER NOT NULL DEFAULT 0,
        last_error TEXT
    );
    CREATE INDEX IF NOT EXISTS idx_learning_outbox_created ON learning_outbox(created_at);
    """

    /// 010：用户**声明**的重复记账计划（订阅/房贷/房租这类）。
    ///
    /// 计划不是账本事实：它只描述"什么时候该记一笔什么"。到期时生成的是**待确认草稿**，
    /// 用户确认后才落进 ledger（Draft ≠ Transaction）。
    /// `recurring_occurrences` 记已生成的期次（period_key 唯一）——重复记账的防线就在这里：
    /// 进程被杀、重复启动、用户多次打开 App，都不会把同一期记两遍。
    static let migration010RecurringPlans = """
    CREATE TABLE recurring_plans (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        amount_minor INTEGER NOT NULL,
        currency_code TEXT NOT NULL,
        category_id TEXT,
        account_id TEXT,
        cadence_kind TEXT NOT NULL,
        cadence_day INTEGER,
        cadence_month INTEGER,
        cadence_weekday INTEGER,
        cadence_every INTEGER,
        next_due_at TEXT NOT NULL,
        is_paused INTEGER NOT NULL DEFAULT 0,
        note TEXT,
        created_at TEXT NOT NULL,
        generated_count INTEGER NOT NULL DEFAULT 0
    );

    CREATE TABLE recurring_occurrences (
        period_key TEXT PRIMARY KEY,
        plan_id TEXT NOT NULL,
        due_date TEXT NOT NULL,
        generated_at TEXT NOT NULL,
        transaction_id TEXT
    );
    CREATE INDEX idx_recurring_occurrences_plan ON recurring_occurrences(plan_id);
    """

    /// 004：Personal Financial Model 的长期记忆（docs/13 §1.04）。
    /// 记忆带来源/置信度/证据数/作用域，可被取代但不可删除（审计）；
    /// 学习日志记录 Learning Firewall 每次判决（哪些被拒、为什么）。
    static let migration004PersonalModel = """
    CREATE TABLE memory_items (
        id TEXT PRIMARY KEY,
        kind TEXT NOT NULL,
        key TEXT NOT NULL,
        value TEXT NOT NULL,
        source TEXT NOT NULL,
        confidence REAL NOT NULL,
        evidence_count INTEGER NOT NULL DEFAULT 1,
        scope_days INTEGER NOT NULL DEFAULT 90,
        created_at TEXT NOT NULL,
        superseded_by TEXT,
        revoked INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX idx_memory_items_key ON memory_items(key);
    CREATE INDEX idx_memory_items_active ON memory_items(superseded_by);

    CREATE TABLE personal_model_snapshots (
        id TEXT PRIMARY KEY,
        model_version TEXT NOT NULL,
        ledger_version INTEGER NOT NULL,
        maturity_stage TEXT NOT NULL,
        payload TEXT NOT NULL,
        created_at TEXT NOT NULL
    );
    CREATE INDEX idx_personal_model_created ON personal_model_snapshots(created_at);

    CREATE TABLE learning_log (
        id TEXT PRIMARY KEY,
        key TEXT NOT NULL,
        value TEXT NOT NULL,
        accepted INTEGER NOT NULL,
        gates_json TEXT NOT NULL,
        confidence REAL NOT NULL,
        created_at TEXT NOT NULL
    );
    CREATE INDEX idx_learning_log_created ON learning_log(created_at);
    """

    /// 009：更正与关系链（Delete ≠ Reverse）。
    /// 关键设计：更正不改写历史——`transactions.financial_status` 标记状态、
    /// `economic_events.voided` 让派生状态排除它，事件行与关系链都保留（审计可回溯）。
    static let migration009Corrections = """
    ALTER TABLE economic_events ADD COLUMN voided INTEGER NOT NULL DEFAULT 0;

    CREATE TABLE transaction_relations (
        id TEXT PRIMARY KEY,
        from_transaction_id TEXT NOT NULL,
        to_transaction_id TEXT NOT NULL,
        relation_type TEXT NOT NULL CHECK (relation_type IN ('reversal','transferLink')),
        reason TEXT,
        created_at TEXT NOT NULL
    );
    CREATE INDEX idx_relations_from ON transaction_relations(from_transaction_id);
    """

    /// 008：分类预算（对标 YNAB Category Templates 的日常闭环；每月口径）。
    /// 只存"每类每月上限"，实际支出始终由账本现算（预算不是真值，账本才是）。
    static let migration008CategoryBudgets = """
    CREATE TABLE category_budgets (
        category_id TEXT PRIMARY KEY,
        monthly_minor INTEGER NOT NULL CHECK (monthly_minor > 0),
        updated_at TEXT NOT NULL
    );
    """

    /// 007：应用设置 KV（月度预算等 updateBudget 类动作的持久化位置）。
    static let migration007AppSettings = """
    CREATE TABLE app_settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );
    """

    /// 006：收入/支出分类分离（修数据缺陷：此前只有支出分类，收入被迫归入「其他」）。
    /// 同时清理两类错误学习：收入商户（工资/红包/奖金…）与平台型商户（京东/淘宝…）
    /// 不应持有「默认支出分类」——平台型商户按购买内容归类，收入根本没有支出分类。
    static let migration006IncomeCategories = """
    ALTER TABLE categories ADD COLUMN kind TEXT NOT NULL DEFAULT 'expense';

    INSERT INTO categories (id, name, sort_order, is_default, kind) VALUES
        ('11111111-1111-4111-8111-111111111101', '工资', 100, 1, 'income'),
        ('11111111-1111-4111-8111-111111111102', '奖金', 101, 1, 'income'),
        ('11111111-1111-4111-8111-111111111103', '报销', 102, 1, 'income'),
        ('11111111-1111-4111-8111-111111111104', '红包', 103, 1, 'income'),
        ('11111111-1111-4111-8111-111111111105', '退款', 104, 1, 'income'),
        ('11111111-1111-4111-8111-111111111106', '理财收益', 105, 1, 'income'),
        ('11111111-1111-4111-8111-111111111107', '其他收入', 106, 1, 'income');

    UPDATE merchants SET default_category_id = NULL
    WHERE name IN ('工资','奖金','报销','红包','退款','利息','理财收益','分红',
                   '淘宝','京东','拼多多','天猫','亚马逊','闲鱼','抖音商城');
    """

    /// 005：Chief-of-Staff Runtime（Episode 为工作单元，判决与干预全部留档）。
    static let migration005ChiefOfStaff = """
    CREATE TABLE financial_episodes (
        id TEXT PRIMARY KEY,
        key TEXT NOT NULL,
        title TEXT NOT NULL,
        state TEXT NOT NULL,
        priority TEXT NOT NULL,
        updates INTEGER NOT NULL DEFAULT 0,
        opened_at TEXT NOT NULL,
        last_transition_at TEXT NOT NULL
    );
    CREATE INDEX idx_episodes_key ON financial_episodes(key);
    CREATE INDEX idx_episodes_state ON financial_episodes(state);

    CREATE TABLE priority_decisions (
        id TEXT PRIMARY KEY,
        candidate_id TEXT NOT NULL,
        episode_key TEXT NOT NULL,
        rank INTEGER NOT NULL,
        score REAL NOT NULL,
        competing_count INTEGER NOT NULL,
        selected_reason TEXT NOT NULL,
        policy_version TEXT NOT NULL,
        created_at TEXT NOT NULL
    );

    CREATE TABLE interventions (
        id TEXT PRIMARY KEY,
        episode_key TEXT NOT NULL,
        title TEXT NOT NULL,
        channel TEXT NOT NULL,
        priority TEXT NOT NULL,
        reason TEXT NOT NULL,
        outcome TEXT,
        created_at TEXT NOT NULL,
        resolved_at TEXT
    );
    CREATE INDEX idx_interventions_created ON interventions(created_at);
    """

    static let migration003AIRuntime = """
    -- AI 审计链（docs/04 §1：每次 LLM 调用可回放/Debug/Regression，原文 17388）
    CREATE TABLE ai_runs (
        id TEXT PRIMARY KEY,
        task_id TEXT,
        agent TEXT NOT NULL DEFAULT 'TransactionAgent',
        model TEXT NOT NULL,
        model_version TEXT,
        prompt_version TEXT NOT NULL,
        schema_version TEXT NOT NULL,
        context_snapshot_id TEXT,
        input_hash TEXT NOT NULL,
        output_hash TEXT,
        status TEXT NOT NULL CHECK (status IN ('running','completed','failed')),
        error TEXT,
        started_at TEXT NOT NULL,
        completed_at TEXT
    );
    CREATE INDEX idx_ai_runs_status ON ai_runs(status);
    """

    static let migration002GoalsActions = """
    -- 目标 + 动作（Phase 5a：ActionKernel v0 落地）
    CREATE TABLE goals (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        target_minor INTEGER NOT NULL CHECK (target_minor > 0),
        currency_code TEXT NOT NULL,
        deadline TEXT,
        priority INTEGER NOT NULL DEFAULT 5,
        status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active','paused','achieved','abandoned')),
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );

    CREATE TABLE actions (
        id TEXT PRIMARY KEY,
        type TEXT NOT NULL,
        parameters_json TEXT NOT NULL,
        risk_level TEXT NOT NULL,
        requires_confirmation INTEGER NOT NULL,
        authorization_scope_json TEXT,
        status TEXT NOT NULL CHECK (status IN ('proposed','awaitingConfirmation','authorized','executing','completed','failed','unknownOutcome','rejected','cancelled')),
        idempotency_key TEXT UNIQUE,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
    );

    CREATE TABLE action_executions (
        id TEXT PRIMARY KEY,
        action_id TEXT NOT NULL REFERENCES actions(id),
        state TEXT NOT NULL CHECK (state IN ('executing','completed','failed','unknownOutcome')),
        idempotency_key TEXT NOT NULL UNIQUE,
        verification_json TEXT,
        started_at TEXT,
        completed_at TEXT
    );
    """

    // MARK: - 012 学到的分类关键词（用户纠正 → 跨商户泛化）

    /// 012：**用户纠正分类后，学到"词 → 分类"**，而不是只学"这个商户 → 分类"。
    ///
    /// 为什么必须有这张表：商户级学习（`merchants.default_category_id`）只能覆盖**同一个商户字符串**。
    /// 真实痛点是跨商户的同类消费：
    ///   · 「共享单车 3 元」不知道是交通 → 下次说「哈啰单车」又是另一个商户，照样不知道
    ///   · 「打印机墨盒」不知道是数码 → 下次只买「墨盒」，商户字符串根本不同
    /// 用户已经在界面上纠正过一次，系统却只能记住那一次的那个商户名——这是本产品
    /// 最刺眼的"不学习"表现。
    ///
    /// 表结构刻意极简：`keyword` 存归一化后的词，`category_id` 是用户选的那个分类。
    /// **不存置信度、不存证据链**：这是"用户明确说过的话"，不是模型推断，不需要打分。
    /// 未命中任何词典时才使用（见 `ChineseRuleParser`），因此**不会**与内置词典抢判定。
    ///
    /// 用 `IF NOT EXISTS`（项目里唯一的例外，见下方注释）：
    /// `testMigration011RebuildsTransactionsWithChildRows` 会把 `user_version` 压回 10
    /// 以触发 011 的"带子行建表重建"路径——那是该测试的**核心目的**，不能删。
    /// 于是 012 会在同一库上跑第二次。迁移本应"各跑一次"，但真正的加固点是让 DDL **幂等**：
    /// 版本号在外部操作（备份恢复、CloudKit 冲突、手工干预）下并非单调，
    /// 让一条纯建表迁移能安全重跑，比强行假设它只跑一次更稳。
    static let migration012LearnedCategoryKeywords = """
    CREATE TABLE IF NOT EXISTS learned_category_keywords (
        keyword TEXT PRIMARY KEY,
        category_id TEXT NOT NULL REFERENCES categories(id),
        source_merchant TEXT,
        learned_at TEXT NOT NULL,
        hit_count INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS idx_learned_keyword ON learned_category_keywords(keyword);
    """

    // MARK: - 013 报销（可报销标记 + 冲抵关系）

    /// 013：**报销**。
    ///
    /// 用户场景：*"有时候买的一些东西是可报销的，比如我最近买了显示器，我也是要记下来的不然会忘，
    /// 如果报销下来了就应该冲抵。"*
    ///
    /// 两点设计：
    ///   1. `transactions.reimbursement` —— 一笔支出标"可报销、还没报下来"，
    ///      用来回答"我还有多少钱等着报"（免得忘）。
    ///      **刻意不在标记时就冲减支出**：钱是真先垫了，能不能报下来还不确定。
    ///      等报销真到账，再用一笔 `refund` 去冲抵（那才是事实）。
    ///   2. `transaction_relations` 放开 `reimbursementLink` —— 记下"这笔报销是冲哪笔支出的"。
    ///      为什么必须重建表：`relation_type` 上有 CHECK 约束，SQLite **无法修改 CHECK**，
    ///      只能重建（这是 SQLite 的既有语义，不是我们的选择）。
    ///
    /// 顺序要紧：先加列（ALTER 不能改 CHECK），再重建 relations 表。
    static let migration013Reimbursement = """
    ALTER TABLE transactions ADD COLUMN reimbursement TEXT NOT NULL DEFAULT 'notApplicable'
        CHECK (reimbursement IN ('notApplicable','pending','received','writtenOff'));

    CREATE TABLE transaction_relations_new (
        id TEXT PRIMARY KEY,
        from_transaction_id TEXT NOT NULL,
        to_transaction_id TEXT NOT NULL,
        relation_type TEXT NOT NULL CHECK (relation_type IN ('reversal','transferLink','reimbursementLink')),
        reason TEXT,
        created_at TEXT NOT NULL
    );
    INSERT INTO transaction_relations_new
        SELECT id, from_transaction_id, to_transaction_id, relation_type, reason, created_at
        FROM transaction_relations;
    DROP TABLE transaction_relations;
    ALTER TABLE transaction_relations_new RENAME TO transaction_relations;
    CREATE INDEX IF NOT EXISTS idx_relations_from ON transaction_relations(from_transaction_id);
    """

    // MARK: - 014 分类拆分（一笔支付 × 多个分类）

    /// 014：**购物小票的分类拆分**。
    ///
    /// 用户场景：一张超市小票 = 零食 + 饮料 + 锅碗瓢盆 + 油盐酱醋 + 买菜，
    /// 而 `transactions.category_id` 只能落一个分类。所以把"各分类占多少"单独存一张表。
    ///
    /// 关键约束（在写入路径与测试里都强制）：**同一笔的 splits 合计必须等于交易金额**。
    /// 不成立就**不写**（保留单一分类）——否则分类报表与账本总额会变成两套对不上的数字。
    static let migration014CategorySplits = """
    CREATE TABLE IF NOT EXISTS transaction_category_splits (
        transaction_id TEXT NOT NULL REFERENCES transactions(id) ON DELETE CASCADE,
        category_id TEXT NOT NULL REFERENCES categories(id),
        amount_minor INTEGER NOT NULL CHECK (amount_minor > 0),
        item_names TEXT,
        created_at TEXT NOT NULL,
        PRIMARY KEY (transaction_id, category_id)
    );
    CREATE INDEX IF NOT EXISTS idx_splits_transaction ON transaction_category_splits(transaction_id);
    CREATE INDEX IF NOT EXISTS idx_splits_category ON transaction_category_splits(category_id);
    """

    // MARK: - 015 身份标签（"这笔钱是给我儿子花的"）

    /// 015：**身份标签**。
    ///
    /// 用户需求与纠结：*"要不要加一个身份标签，比如这笔钱是给我儿子花的……
    /// 但是有些钱比如超市购物是没办法分清楚的是共享的，所以我对加标签有点纠结。"*
    ///
    /// 设计结论（已与用户确认）：标签是**加性**的，不是**划分**的。
    ///   · `beneficiary_tag_id` **可空** —— NULL 就是「未归属」，不是错误；
    ///   · 不为"分完总支出"做任何约束（那正是用户纠结的根源）；
    ///   · 报表必须**常驻显示「未归属」一行**，绝不拿"各人合计"冒充总支出。
    ///
    /// 独立一张表而不是复用 `categories`：它是另一条语义轴，
    /// 混进去会让分类选择器里出现「儿子」这种选项。
    static let migration015BeneficiaryTags = """
    CREATE TABLE IF NOT EXISTS beneficiary_tags (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL UNIQUE,
        sort_order INTEGER NOT NULL DEFAULT 0
    );
    ALTER TABLE transactions ADD COLUMN beneficiary_tag_id TEXT REFERENCES beneficiary_tags(id);
    CREATE INDEX IF NOT EXISTS idx_transactions_beneficiary ON transactions(beneficiary_tag_id);
    """

    // MARK: - 016 学习事件（自学习/自进化的进料口）

    /// 016：**学习观察事件**。
    ///
    /// 用户把这个系统的核心特征定为"自学习、自进化"：
    /// *"LLM 就像一个传感器，拿到数据，进行推理获得洞见，然后不断进化"*。
    ///
    /// 这张表就是**传感器的输出**：每次"AI 猜了什么 / 用户改成了什么"都记一条。
    /// 此前这个信号**完全丢失**——分类学得到（写了映射），
    /// 但"改了多少次、哪种输入方式更容易错、改动有没有让错误变少"全都答不出来。
    ///
    /// 字段级变化存成 JSON：变化是**一条事件里的多个字段**，
    /// 拆成多行会让"这一次观察"的语义被拆散（分母就不好数了）。
    static let migration016LearningEvents = """
    CREATE TABLE IF NOT EXISTS learning_events (
        id TEXT PRIMARY KEY,
        occurred_at TEXT NOT NULL,
        subject_kind TEXT NOT NULL,
        subject_value TEXT,
        changes_json TEXT NOT NULL,
        provenance TEXT NOT NULL CHECK (provenance IN ('ledger','observation')),
        modality TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_learning_events_time ON learning_events(occurred_at);
    CREATE INDEX IF NOT EXISTS idx_learning_events_modality ON learning_events(modality);

    CREATE TABLE IF NOT EXISTS learning_applications (
        insight_id TEXT PRIMARY KEY,
        applied_at TEXT NOT NULL,
        action_json TEXT NOT NULL,
        target REAL NOT NULL,
        measured_field TEXT,
        reverted_at TEXT
    );
    """

    /// 017：给回测记录加上"作用的输入方式"。
    ///
    /// 用户明确要求"了解用户的习惯，比如语音、打字、还是拍照"——
    /// 那么"改动有效吗"就必须**在同一个输入方式内**比较。
    /// 不加这一列，一条"语音金额"的改动会被同期的拍照好成绩稀释成"已达标"（实测踩到）。
    static let migration017ApplicationModality = """
    ALTER TABLE learning_applications ADD COLUMN measured_modality TEXT;
    """

    /// 018：重复计划也要能记住"这笔是给谁的"。
    ///
    /// 生成路径不走 `draft()`（金额/分类/账户都来自计划），所以没有这个字段
    /// 就没有地方记住归属 → 生成的新一期**静默丢掉标签**。
    static let migration018RecurringBeneficiary = """
    ALTER TABLE recurring_plans ADD COLUMN beneficiary_tag_id TEXT REFERENCES beneficiary_tags(id);
    """
}
