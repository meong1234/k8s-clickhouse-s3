-- +goose NO TRANSACTION
-- +goose Up
-- +goose ENVSUB ON

-- A run records eligible installments and their parent loan balances for each day.
CREATE TABLE IF NOT EXISTS lending.snap_installment_daily
UUID '3f1b3883-e459-5ff6-a2b7-42e9daa1ae5d'
(
    business_date Date,
    run_id UUID,
    loan_id UUID,
    revision_id UInt32,
    installment_id UInt32,
    due_date Date,
    principal_due Decimal(18, 4),
    interest_due Decimal(18, 4),
    fee_due Decimal(18, 4),
    principal_remaining Decimal(18, 4),
    interest_remaining Decimal(18, 4),
    fee_remaining Decimal(18, 4),
    overdue_amount Decimal(18, 4),
    days_past_due UInt32
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(business_date)
ORDER BY (business_date, run_id, loan_id, installment_id)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

CREATE TABLE IF NOT EXISTS lending.snap_loan_daily
UUID 'dbc30db2-303a-5c4a-93dd-32841042aa94'
(
    business_date Date,
    run_id UUID,
    loan_id UUID,
    product_version LowCardinality(String),
    currency FixedString(3),
    vintage_month Date,
    risk_band LowCardinality(String),
    opening_principal Decimal(18, 4),
    disbursed_today Decimal(18, 4),
    principal_paid_today Decimal(18, 4),
    principal_adjusted_today Decimal(18, 4),
    principal_charged_off_today Decimal(18, 4),
    recovered_today Decimal(18, 4),
    closing_principal Decimal(18, 4),
    closing_interest Decimal(18, 4),
    closing_fee Decimal(18, 4),
    cash_today Decimal(18, 4),
    closing_unapplied Decimal(18, 4),
    overdue_amount Decimal(18, 4),
    oldest_overdue Nullable(Date),
    days_past_due UInt32,
    dpd_bucket LowCardinality(String),
    opening_unapplied Decimal(18, 4),
    interest_paid_today Decimal(18, 4),
    fee_paid_today Decimal(18, 4),
    principal_overdue Decimal(18, 4),
    interest_overdue Decimal(18, 4),
    fee_overdue Decimal(18, 4)
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(business_date)
ORDER BY (business_date, run_id, product_version, loan_id)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

-- Each release pins a run, its source watermarks, and reconciliation totals.
CREATE TABLE IF NOT EXISTS lending.close_publication
UUID '63f8ecec-2994-50e7-bd89-001f4e5da25a'
(
    release_seq UInt64,
    parent_seq UInt64,
    run_id UUID,
    from_date Date,
    through_date Date,
    known_at DateTime64(3, 'UTC'),
    published_at DateTime64(3, 'UTC'),
    reason String,
    source_watermarks Map(String, UInt64),
    controls Array(Tuple(
        business_date Date,
        currency FixedString(3),
        loans UInt64,
        installments UInt64,
        closing_principal Decimal(38, 4),
        overdue Decimal(38, 4)
    ))
)
ENGINE = MergeTree
ORDER BY (release_seq)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

-- +goose ENVSUB OFF

-- Include both snapshot grains in reader readiness checks.
CREATE VIEW IF NOT EXISTS lending.snapshot_control AS
SELECT
    l.run_id AS run_id,
    l.business_date AS business_date,
    l.currency AS currency,
    count() AS loans,
    sum(i.n) AS installments,
    sum(l.closing_principal) AS principal,
    sum(l.overdue_amount) AS overdue,
    sum(i.overdue) AS installment_overdue
FROM lending.snap_loan_daily AS l
LEFT JOIN
(
    SELECT
        run_id,
        business_date,
        loan_id,
        count() AS n,
        sum(overdue_amount) AS overdue
    FROM lending.snap_installment_daily
    GROUP BY run_id, business_date, loan_id
) AS i USING (run_id, business_date, loan_id)
GROUP BY l.run_id, l.business_date, l.currency;

CREATE VIEW IF NOT EXISTS lending.ready_close_release AS
SELECT
    p.release_seq AS release_seq,
    p.run_id AS run_id,
    p.from_date AS from_date,
    p.through_date AS through_date
FROM lending.close_publication AS p
LEFT JOIN
(
    SELECT
        run_id,
        groupArray((business_date, currency, loans, installments, principal, overdue)) AS actual,
        countIf(overdue != installment_overdue) AS mismatches
    FROM lending.snapshot_control
    GROUP BY run_id
) AS c USING (run_id)
WHERE arraySort(p.controls) = arraySort(c.actual)
  AND c.mismatches = 0;

-- Resolve the latest mapping at or before the pinned release, then gate that exact run.
CREATE VIEW IF NOT EXISTS lending.published_run AS
SELECT run_id
FROM lending.ready_close_release
WHERE release_seq =
(
    SELECT max(release_seq)
    FROM lending.close_publication
    WHERE release_seq <= {release:UInt64}
      AND {day:Date} BETWEEN from_date AND through_date
)
AND (
    SELECT count()
    FROM lending.close_publication
    WHERE release_seq BETWEEN 1 AND {release:UInt64}
) = {release:UInt64};
