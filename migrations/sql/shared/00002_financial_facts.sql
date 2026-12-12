-- +goose NO TRANSACTION
-- +goose Up
-- +goose ENVSUB ON

-- Booked terms and funding
CREATE TABLE IF NOT EXISTS lending.dim_loan_contract
UUID '056e15d1-189e-598a-bf7c-70ab7dabcc10'
(
    loan_id UUID,
    application_id UUID,
    borrower_key UUID,
    booked_on Date,
    currency FixedString(3),
    product_version LowCardinality(String),
    risk_band LowCardinality(String),
    channel LowCardinality(String),
    batch_seq UInt64,
    recorded_at DateTime64(3, 'UTC')
)
ENGINE = ReplacingMergeTree
ORDER BY (loan_id)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

CREATE TABLE IF NOT EXISTS lending.fact_disbursement
UUID 'b9b06772-03c0-54d3-9d33-b65d508a9e19'
(
    loan_id UUID,
    txn_id UUID,
    effective_date Date,
    amount Decimal(18, 4),
    CONSTRAINT valid_amount CHECK amount != 0,
    batch_seq UInt64,
    recorded_at DateTime64(3, 'UTC')
)
ENGINE = ReplacingMergeTree
ORDER BY (loan_id, effective_date, txn_id)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

-- Each revision has one header and one due row per installment.
CREATE TABLE IF NOT EXISTS lending.fact_schedule_revision
UUID '8f3af822-1a06-520f-82fe-687420e3f2f5'
(
    loan_id UUID,
    revision_id UInt32,
    effective_date Date,
    installment_count UInt32,
    CONSTRAINT valid_installment_count CHECK installment_count > 0,
    total_principal Decimal(18, 4),
    total_interest Decimal(18, 4),
    total_fee Decimal(18, 4),
    batch_seq UInt64,
    recorded_at DateTime64(3, 'UTC')
)
ENGINE = ReplacingMergeTree
ORDER BY (loan_id, revision_id)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

CREATE TABLE IF NOT EXISTS lending.fact_installment_due
UUID '75fb67bb-ccec-5da9-a2a0-ed461ead2dce'
(
    loan_id UUID,
    revision_id UInt32,
    installment_id UInt32,
    CONSTRAINT valid_installment_id CHECK installment_id > 0,
    due_date Date,
    principal Decimal(18, 4),
    CONSTRAINT valid_principal CHECK principal >= 0,
    interest Decimal(18, 4),
    CONSTRAINT valid_interest CHECK interest >= 0,
    fee Decimal(18, 4),
    CONSTRAINT valid_fee CHECK fee >= 0,
    batch_seq UInt64,
    recorded_at DateTime64(3, 'UTC')
)
ENGINE = ReplacingMergeTree
ORDER BY (loan_id, revision_id, installment_id)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

-- Cash settlement and its allocation to installment components
CREATE TABLE IF NOT EXISTS lending.fact_cash_receipt
UUID '9afc177e-e4ae-516f-af40-b467c4050dbe'
(
    loan_id UUID,
    txn_id UUID,
    effective_date Date,
    settlement_ref String,
    reverses_txn_id Nullable(UUID),
    amount Decimal(18, 4),
    CONSTRAINT valid_amount CHECK amount != 0,
    batch_seq UInt64,
    recorded_at DateTime64(3, 'UTC')
)
ENGINE = ReplacingMergeTree
ORDER BY (effective_date, txn_id)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

CREATE TABLE IF NOT EXISTS lending.fact_payment_allocation
UUID '82502765-fdf1-5929-a3fc-9a93328f901e'
(
    loan_id UUID,
    receipt_id UUID,
    txn_id UUID,
    line_no UInt32,
    effective_date Date,
    installment_id UInt32,
    CONSTRAINT valid_installment_id CHECK installment_id > 0,
    component Enum8('principal' = 1, 'interest' = 2, 'fee' = 3),
    amount Decimal(18, 4),
    CONSTRAINT valid_amount CHECK amount != 0,
    batch_seq UInt64,
    recorded_at DateTime64(3, 'UTC')
)
ENGINE = ReplacingMergeTree
ORDER BY (loan_id, effective_date, txn_id, line_no)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

-- Authorized adjustments to a loan balance, one signed line per component.
CREATE TABLE IF NOT EXISTS lending.fact_servicing_posting
UUID '324c00e7-9a3b-5eaf-93a4-95ba27a77619'
(
    loan_id UUID,
    txn_id UUID,
    line_no UInt32,
    effective_date Date,
    installment_id UInt32,
    component Enum8('principal' = 1, 'interest' = 2, 'fee' = 3),
    reason Enum8(
        'assessment' = 1,
        'waiver' = 2,
        'capitalization' = 3,
        'charge_off' = 4,
        'recovery' = 5,
        'correction' = 6
    ),
    amount Decimal(18, 4),
    CONSTRAINT valid_amount CHECK amount != 0,
    authority_ref String,
    CONSTRAINT valid_authority_ref CHECK notEmpty(authority_ref),
    CONSTRAINT valid_direction CHECK multiIf(
        reason IN ('waiver', 'charge_off'), amount < 0,
        reason IN ('assessment', 'recovery'), amount > 0,
        1
    ),
    batch_seq UInt64,
    recorded_at DateTime64(3, 'UTC')
)
ENGINE = ReplacingMergeTree
ORDER BY (loan_id, effective_date, txn_id, line_no)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

-- Each source commits the business date through which a batch is complete.
CREATE TABLE IF NOT EXISTS lending.source_checkpoint
UUID '104af915-1f38-52e5-abc9-6e8e0d87ccfe'
(
    source LowCardinality(String),
    batch_seq UInt64,
    complete_through Date,
    committed_at DateTime64(3, 'UTC')
)
ENGINE = ReplacingMergeTree
ORDER BY (source, batch_seq)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

-- Shared destination for the writer's three incremental materialized views.
CREATE TABLE IF NOT EXISTS lending.loan_balance_movement
UUID 'f4b755d4-7e22-512c-8fec-c16f20edc669'
(
    loan_id UUID,
    effective_date Date,
    source LowCardinality(String),
    txn_id UUID,
    line_no UInt32,
    installment_id UInt32,
    component Enum8('principal' = 1, 'interest' = 2, 'fee' = 3),
    reason LowCardinality(String),
    amount Decimal(18, 4),
    batch_seq UInt64,
    recorded_at DateTime64(3, 'UTC')
)
ENGINE = ReplacingMergeTree
PARTITION BY toYYYYMM(effective_date)
ORDER BY (loan_id, effective_date, source, txn_id, line_no)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

-- +goose ENVSUB OFF
