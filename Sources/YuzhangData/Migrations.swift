import Foundation

// 迁移规范（docs/03 §4）：版本化、单向、Fail Closed —— invariant 不过就拒绝启动写入。
// 001 基线对应 Migrations/001_initial.sql；两处必须同步维护（测试校验一致性）。

enum Migrations {
    static let latestVersion: Int64 = 11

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

    static func apply(to db: SQLiteDatabase) throws {
        let current = try db.scalarInt("PRAGMA user_version", column: "user_version") ?? 0
        guard current <= latestVersion else {
            // 数据库比代码新：Fail Closed，禁止写入。
            throw DatabaseError.executionFailed(
                sql: "PRAGMA user_version",
                message: "database version \(current) is newer than supported \(latestVersion)"
            )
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
    }

    /// 单步迁移：独立事务 + 版本戳；失败整体回滚（docs/03 §4）。
    private static func applyStep(_ db: SQLiteDatabase, _ sql: String, toVersion v: Int64) throws {
        try db.execute("BEGIN IMMEDIATE")
        do {
            try db.execute(sql)
            try db.execute("PRAGMA user_version = \(v)")
            try db.execute("COMMIT")
        } catch {
            try? db.execute("ROLLBACK")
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
        defer { try? db.execute("PRAGMA foreign_keys=ON") }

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
            try? db.execute("ROLLBACK")
            throw error
        }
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
}
