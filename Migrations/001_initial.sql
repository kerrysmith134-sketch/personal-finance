-- 语帐 Ledger 基线（Truth 表族 + 版本表）
-- 与 Sources/YuzhangData/Migrations.swift 的 migration001 常量保持同步（测试校验语义一致性）。
-- 规范见 docs/03-database.md。金额恒正（CHECK > 0），方向由 type / economic_effects.effect_direction 承载。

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

-- 幂等兜底：DB UNIQUE 约束，应用层不信任内存判重。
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

-- 单行版本表：LedgerVersion 原子递增。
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
