-- +goose NO TRANSACTION
-- +goose Up

-- Pair each incremental view with a backfill of facts accepted before it was installed.

-- Funding increases principal.
CREATE MATERIALIZED VIEW IF NOT EXISTS lending.mv_disbursement_movement
TO lending.loan_balance_movement
DEFINER = CURRENT_USER SQL SECURITY DEFINER
AS
SELECT
    loan_id,
    effective_date,
    'disbursement' AS source,
    txn_id,
    toUInt32(0) AS line_no,
    toUInt32(0) AS installment_id,
    'principal' AS component,
    'funding' AS reason,
    amount,
    batch_seq,
    recorded_at
FROM lending.fact_disbursement;

INSERT INTO lending.loan_balance_movement
SELECT
    loan_id,
    effective_date,
    'disbursement' AS source,
    txn_id,
    toUInt32(0) AS line_no,
    toUInt32(0) AS installment_id,
    'principal' AS component,
    'funding' AS reason,
    amount,
    batch_seq,
    recorded_at
FROM lending.fact_disbursement FINAL;

-- Allocations reduce the balance of the paid component.
CREATE MATERIALIZED VIEW IF NOT EXISTS lending.mv_allocation_movement
TO lending.loan_balance_movement
DEFINER = CURRENT_USER SQL SECURITY DEFINER
AS
SELECT
    loan_id,
    effective_date,
    'allocation' AS source,
    txn_id,
    line_no,
    installment_id,
    component,
    'allocation' AS reason,
    -amount AS amount,
    batch_seq,
    recorded_at
FROM lending.fact_payment_allocation;

INSERT INTO lending.loan_balance_movement
SELECT
    loan_id,
    effective_date,
    'allocation' AS source,
    txn_id,
    line_no,
    installment_id,
    component,
    'allocation' AS reason,
    -amount AS amount,
    batch_seq,
    recorded_at
FROM lending.fact_payment_allocation FINAL;

-- Servicing postings carry the signed adjustment and its reason.
CREATE MATERIALIZED VIEW IF NOT EXISTS lending.mv_servicing_movement
TO lending.loan_balance_movement
DEFINER = CURRENT_USER SQL SECURITY DEFINER
AS
SELECT
    loan_id,
    effective_date,
    'servicing' AS source,
    txn_id,
    line_no,
    installment_id,
    component,
    toString(reason) AS reason,
    amount,
    batch_seq,
    recorded_at
FROM lending.fact_servicing_posting;

INSERT INTO lending.loan_balance_movement
SELECT
    loan_id,
    effective_date,
    'servicing' AS source,
    txn_id,
    line_no,
    installment_id,
    component,
    toString(reason) AS reason,
    amount,
    batch_seq,
    recorded_at
FROM lending.fact_servicing_posting FINAL;

-- Restrict ingestion to source tables and their checkpoints.
REVOKE INSERT ON lending.* FROM ingest;
GRANT INSERT ON lending.application_decisions TO ingest;
GRANT INSERT ON lending.funded_loans TO ingest;
GRANT INSERT ON lending.repayment_schedules TO ingest;
GRANT INSERT ON lending.payment_postings TO ingest;
GRANT INSERT ON lending.dim_loan_contract TO ingest;
GRANT INSERT ON lending.fact_disbursement TO ingest;
GRANT INSERT ON lending.fact_schedule_revision TO ingest;
GRANT INSERT ON lending.fact_installment_due TO ingest;
GRANT INSERT ON lending.fact_cash_receipt TO ingest;
GRANT INSERT ON lending.fact_payment_allocation TO ingest;
GRANT INSERT ON lending.fact_servicing_posting TO ingest;
GRANT INSERT ON lending.source_checkpoint TO ingest;

-- The close runner writes both snapshot grains and the publication record.
-- +goose ENVSUB ON
CREATE USER IF NOT EXISTS portfolio_close
    IDENTIFIED WITH sha256_hash BY '${CLOSE_PASSWORD_HASH}';
-- +goose ENVSUB OFF

GRANT SELECT ON lending.* TO portfolio_close;
GRANT CREATE TEMPORARY TABLE ON *.* TO portfolio_close;
GRANT INSERT ON lending.snap_loan_daily TO portfolio_close;
GRANT INSERT ON lending.snap_installment_daily TO portfolio_close;
GRANT INSERT ON lending.close_publication TO portfolio_close;
