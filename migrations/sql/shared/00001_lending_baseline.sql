-- +goose NO TRANSACTION
-- +goose Up
-- +goose ENVSUB ON

CREATE DATABASE IF NOT EXISTS lending ENGINE = Atomic;

-- One terminal underwriting decision. The source must preserve immutable IDs on replay.
CREATE TABLE IF NOT EXISTS lending.application_decisions
UUID '306515a5-dcf7-4e79-99b5-47c50f817ac1'
(
    application_id UUID,
    borrower_key UUID,
    applied_on Date,
    decided_on Date,
    product_code LowCardinality(String),
    channel LowCardinality(String),
    risk_band LowCardinality(String),
    currency FixedString(3),
    requested_amount Decimal(18, 4),
    approved_amount Decimal(18, 4),
    outcome Enum8('approved' = 1, 'declined' = 2, 'withdrawn' = 3),
    recorded_at DateTime64(3, 'UTC'),
    CONSTRAINT valid_dates CHECK decided_on >= applied_on,
    CONSTRAINT valid_decision CHECK requested_amount > 0
        AND if(outcome = 'approved', approved_amount > 0, approved_amount = 0)
)
ENGINE = ReplacingMergeTree
ORDER BY (decided_on, application_id)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

-- One executed contract and its single disbursement. Dimensions are frozen at funding.
CREATE TABLE IF NOT EXISTS lending.funded_loans
UUID 'd45f01ed-ba7e-41fd-99c7-17b77d67904d'
(
    loan_id UUID,
    application_id UUID,
    borrower_key UUID,
    funded_on Date,
    product_code LowCardinality(String),
    channel LowCardinality(String),
    risk_band LowCardinality(String),
    currency FixedString(3),
    principal_funded Decimal(18, 4),
    recorded_at DateTime64(3, 'UTC'),
    CONSTRAINT positive_funding CHECK principal_funded > 0
)
ENGINE = ReplacingMergeTree
ORDER BY (funded_on, loan_id)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

-- A whole contractual plan is published in one row. Installment IDs survive amendments.
CREATE TABLE IF NOT EXISTS lending.repayment_schedules
UUID '42393698-8644-4bd2-8852-c8dc53b1051e'
(
    loan_id UUID,
    revision UInt32,
    effective_on Date,
    recorded_at DateTime64(3, 'UTC'),
    installments Array(Tuple(
        installment_id UInt32,
        due_on Date,
        principal Decimal(18, 4),
        interest Decimal(18, 4),
        fee Decimal(18, 4)
    )),
    CONSTRAINT valid_plan CHECK revision > 0
        AND notEmpty(installments)
        AND arrayUniq(arrayMap(i -> tupleElement(i, 'installment_id'), installments)) = length(installments)
        AND arrayAll(
            i -> tupleElement(i, 'installment_id') > 0
                AND tupleElement(i, 'principal') >= 0
                AND tupleElement(i, 'interest') >= 0
                AND tupleElement(i, 'fee') >= 0,
            installments
        )
)
ENGINE = ReplacingMergeTree
ORDER BY (loan_id, revision)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};

-- One immutable servicing posting. Cash and its allocation lines arrive together.
CREATE TABLE IF NOT EXISTS lending.payment_postings
UUID 'bb727760-73d1-43e6-baa2-a9d54b902abc'
(
    loan_id UUID,
    posting_id UUID,
    posted_on Date,
    recorded_at DateTime64(3, 'UTC'),
    kind Enum8('receipt' = 1, 'reversal' = 2, 'allocation' = 3, 'deallocation' = 4),
    related_posting_id Nullable(UUID),
    cash_amount Decimal(18, 4),
    allocations Array(Tuple(
        installment_id UInt32,
        principal Decimal(18, 4),
        interest Decimal(18, 4),
        fee Decimal(18, 4)
    )),
    sign Int8 ALIAS if(kind IN ('reversal', 'deallocation'), -1, 1),
    CONSTRAINT valid_lines CHECK arrayAll(
        a -> tupleElement(a, 'installment_id') > 0
            AND tupleElement(a, 'principal') >= 0
            AND tupleElement(a, 'interest') >= 0
            AND tupleElement(a, 'fee') >= 0
            AND tupleElement(a, 'principal') + tupleElement(a, 'interest') + tupleElement(a, 'fee') > 0,
        allocations
    ),
    CONSTRAINT valid_cash CHECK if(
        kind IN ('receipt', 'reversal'),
        cash_amount > 0 AND arraySum(
            a -> tupleElement(a, 'principal') + tupleElement(a, 'interest') + tupleElement(a, 'fee'),
            allocations
        ) <= cash_amount,
        cash_amount = 0 AND notEmpty(allocations)
    ),
    CONSTRAINT posting_reference CHECK kind = 'receipt' OR isNotNull(related_posting_id)
)
ENGINE = ReplacingMergeTree
ORDER BY (loan_id, posted_on, posting_id)
SETTINGS
    storage_policy = 'shared_storage',
    table_disk = 0,
    old_parts_lifetime = 86400,
    refresh_parts_interval = ${REFRESH_INTERVAL};
-- +goose ENVSUB OFF

-- Reconstruct each funded loan at the business date and knowledge cutoff.
CREATE VIEW IF NOT EXISTS lending.loan_position AS
WITH
    eligible_postings AS
    (
        SELECT
            loan_id,
            sign,
            cash_amount,
            allocations
        FROM lending.payment_postings FINAL
        WHERE posted_on <= {as_of:Date}
          AND recorded_at <= {known_at:DateTime64(3, 'UTC')}
    ),
    cash_by_loan AS
    (
        SELECT
            loan_id,
            sum(sign * cash_amount) AS net_cash,
            sum(sign * arraySum(a -> a.principal, allocations)) AS principal_applied,
            sum(sign * arraySum(a -> a.interest + a.fee, allocations)) AS other_applied
        FROM eligible_postings
        GROUP BY loan_id
    ),
    applied_by_installment AS
    (
        SELECT
            loan_id,
            line.installment_id AS installment_id,
            sum(sign * line.principal) AS paid_principal,
            sum(sign * line.interest) AS paid_interest,
            sum(sign * line.fee) AS paid_fee
        FROM eligible_postings
        ARRAY JOIN allocations AS line
        GROUP BY loan_id, installment_id
    ),
    plans AS
    (
        SELECT
            loan_id,
            argMax(installments, (effective_on, revision)) AS plan
        FROM lending.repayment_schedules FINAL
        WHERE effective_on <= {as_of:Date}
          AND recorded_at <= {known_at:DateTime64(3, 'UTC')}
        GROUP BY loan_id
    ),
    due_lines AS
    (
        SELECT
            loan_id,
            inst.installment_id AS installment_id,
            inst.due_on AS due_on,
            inst.principal AS principal_due,
            inst.interest AS interest_due,
            inst.fee AS fee_due
        FROM plans
        ARRAY JOIN plan AS inst
    ),
    aging AS
    (
        SELECT
            loan_id,
            count() AS schedule_lines,
            sumIf(unpaid, due_on <= {as_of:Date}) AS amount_due_unpaid,
            minOrNullIf(due_on, due_on < {as_of:Date} AND unpaid > 0) AS oldest_overdue
        FROM
        (
            SELECT
                d.loan_id AS loan_id,
                d.due_on AS due_on,
                greatest(d.principal_due - ifNull(a.paid_principal, 0), 0)
                    + greatest(d.interest_due - ifNull(a.paid_interest, 0), 0)
                    + greatest(d.fee_due - ifNull(a.paid_fee, 0), 0) AS unpaid
            FROM due_lines AS d
            LEFT JOIN applied_by_installment AS a USING (loan_id, installment_id)
        )
        GROUP BY loan_id
    )
SELECT
    f.loan_id AS loan_id,
    f.application_id AS application_id,
    f.funded_on AS funded_on,
    toStartOfMonth(f.funded_on) AS vintage_month,
    f.product_code AS product_code,
    f.channel AS channel,
    f.risk_band AS risk_band,
    f.currency AS currency,
    f.principal_funded AS principal_funded,
    ifNull(c.net_cash, 0) AS cash_received_net,
    ifNull(c.principal_applied, 0) AS principal_repaid_net,
    f.principal_funded - principal_repaid_net AS principal_outstanding,
    cash_received_net - principal_repaid_net - ifNull(c.other_applied, 0) AS unapplied_cash,
    if(ifNull(g.schedule_lines, 0) = 0, NULL, g.amount_due_unpaid) AS amount_due_unpaid,
    if(
        ifNull(g.schedule_lines, 0) = 0,
        NULL,
        ifNull(dateDiff('day', g.oldest_overdue, {as_of:Date}), 0)
    ) AS days_past_due
FROM
(
    SELECT *
    FROM lending.funded_loans FINAL
    WHERE funded_on <= {as_of:Date}
      AND recorded_at <= {known_at:DateTime64(3, 'UTC')}
) AS f
LEFT JOIN cash_by_loan AS c ON f.loan_id = c.loan_id
LEFT JOIN aging AS g ON f.loan_id = g.loan_id;

-- +goose ENVSUB ON

CREATE USER IF NOT EXISTS ${APP_USER}
    IDENTIFIED WITH sha256_hash BY '${APP_PASSWORD_HASH}'
    SETTINGS readonly = ${APP_READONLY};
GRANT ${APP_PRIVILEGE} ON lending.* TO ${APP_USER};
-- +goose ENVSUB OFF
