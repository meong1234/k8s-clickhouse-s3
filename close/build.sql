-- All statements execute in one native-client session on the writer. Temporary
-- tables freeze eligible inputs before the two durable snapshots are written.
CREATE TEMPORARY TABLE publication_context AS
SELECT max(release_seq) AS parent, max(through_date) AS last_close,
       greatest({end_date:Date}, last_close) AS through_date_new
FROM lending.close_publication;

SELECT throwIf({start_date:Date} > {end_date:Date}, 'End date precedes start date'),
       throwIf(parent > 0 AND {start_date:Date} > last_close + 1, 'Gap after last published close'),
       throwIf(empty({reason:String}), 'Supply a publication reason')
FROM publication_context;
SELECT throwIf(countIf(known_at > {cutoff:DateTime64(3, 'UTC')}) > 0, 'Knowledge cutoff precedes a published cutoff')
FROM lending.close_publication WHERE through_date >= {start_date:Date};

CREATE TEMPORARY TABLE close_days AS
SELECT addDays({start_date:Date}, number) AS day
FROM numbers(toUInt64(dateDiff('day', {start_date:Date}, assumeNotNull((SELECT through_date_new FROM publication_context)))) + 1);

CREATE TEMPORARY TABLE marks AS
SELECT source, max(batch_seq) AS seq
FROM lending.source_checkpoint FINAL
WHERE complete_through >= (SELECT max(day) FROM close_days)
  AND committed_at <= {cutoff:DateTime64(3, 'UTC')}
  AND source IN ('contract','schedule','disbursement','cash','allocation','servicing')
GROUP BY source;
SELECT throwIf(count() != 6, 'Missing complete source checkpoint at cutoff') FROM marks;

CREATE TEMPORARY TABLE contracts AS
SELECT * FROM lending.dim_loan_contract FINAL
WHERE batch_seq <= (SELECT seq FROM marks WHERE source = 'contract')
  AND recorded_at <= {cutoff:DateTime64(3, 'UTC')}
  AND booked_on <= (SELECT max(day) FROM close_days);

CREATE TEMPORARY TABLE revisions AS
SELECT * FROM lending.fact_schedule_revision FINAL
WHERE batch_seq <= (SELECT seq FROM marks WHERE source = 'schedule')
  AND recorded_at <= {cutoff:DateTime64(3, 'UTC')}
  AND effective_date <= (SELECT max(day) FROM close_days);

CREATE TEMPORARY TABLE lines AS
SELECT * FROM lending.fact_installment_due FINAL
WHERE batch_seq <= (SELECT seq FROM marks WHERE source = 'schedule')
  AND recorded_at <= {cutoff:DateTime64(3, 'UTC')};

CREATE TEMPORARY TABLE funding AS
SELECT * FROM lending.fact_disbursement FINAL
WHERE batch_seq <= (SELECT seq FROM marks WHERE source = 'disbursement')
  AND recorded_at <= {cutoff:DateTime64(3, 'UTC')}
  AND effective_date <= (SELECT max(day) FROM close_days);

CREATE TEMPORARY TABLE cash AS
SELECT * FROM lending.fact_cash_receipt FINAL
WHERE batch_seq <= (SELECT seq FROM marks WHERE source = 'cash')
  AND recorded_at <= {cutoff:DateTime64(3, 'UTC')}
  AND effective_date <= (SELECT max(day) FROM close_days);

CREATE TEMPORARY TABLE alloc AS
SELECT * FROM lending.fact_payment_allocation FINAL
WHERE batch_seq <= (SELECT seq FROM marks WHERE source = 'allocation')
  AND recorded_at <= {cutoff:DateTime64(3, 'UTC')}
  AND effective_date <= (SELECT max(day) FROM close_days);

CREATE TEMPORARY TABLE service AS
SELECT * FROM lending.fact_servicing_posting FINAL
WHERE batch_seq <= (SELECT seq FROM marks WHERE source = 'servicing')
  AND recorded_at <= {cutoff:DateTime64(3, 'UTC')}
  AND effective_date <= (SELECT max(day) FROM close_days);

CREATE TEMPORARY TABLE movements AS
SELECT m.* FROM (SELECT * FROM lending.loan_balance_movement FINAL) AS m
INNER JOIN marks ON m.source = marks.source
WHERE m.batch_seq <= marks.seq AND m.effective_date <= (SELECT max(day) FROM close_days)
  AND m.recorded_at <= {cutoff:DateTime64(3, 'UTC')};

-- A newer cutoff cannot silently change opening history before this range.
-- The prior published day already includes all batches through its stored marks.
CREATE TEMPORARY TABLE previous_day AS
SELECT source_watermarks, known_at FROM lending.close_publication
WHERE subtractDays({start_date:Date}, 1) BETWEEN from_date AND through_date
ORDER BY release_seq DESC LIMIT 1;

SELECT throwIf(count() > 0, 'Earlier facts changed: start the restatement at the earliest affected business date')
FROM
(
    SELECT 'contract' AS source, booked_on AS effective_date, batch_seq, recorded_at FROM contracts
    UNION ALL SELECT 'schedule', effective_date, batch_seq, recorded_at FROM revisions
    UNION ALL SELECT 'cash', effective_date, batch_seq, recorded_at FROM cash
    UNION ALL SELECT source, effective_date, batch_seq, recorded_at FROM movements
) AS f CROSS JOIN previous_day AS p
WHERE f.effective_date < {start_date:Date}
  AND (f.batch_seq > p.source_watermarks[f.source] OR f.recorded_at > p.known_at);

-- Prove the materialization is complete even after a partially failed insert.
CREATE TEMPORARY TABLE expected AS
SELECT loan_id, effective_date, 'disbursement' AS source, txn_id, toUInt32(0) AS line_no,
       toUInt32(0) AS installment_id, 'principal' AS component, 'funding' AS reason, amount, batch_seq, recorded_at FROM funding
UNION ALL
SELECT loan_id, effective_date, 'allocation', txn_id, line_no, installment_id, toString(component), 'allocation', -amount, batch_seq, recorded_at FROM alloc
UNION ALL
SELECT loan_id, effective_date, 'servicing', txn_id, line_no, installment_id, toString(component), toString(reason), amount, batch_seq, recorded_at FROM service;

SELECT throwIf(count() != 0, 'Ledger and raw source legs differ') FROM
(
    SELECT loan_id, effective_date, source, txn_id, line_no, installment_id, component, reason, amount, batch_seq, recorded_at
    FROM
    (
        SELECT *, 1 AS side FROM expected
        UNION ALL SELECT loan_id, effective_date, source, txn_id, line_no, installment_id, toString(component),
                         reason, amount, batch_seq, recorded_at, -1 AS side FROM movements
    )
    GROUP BY ALL HAVING sum(side) != 0
);
SELECT throwIf(count() > 0, 'Unknown loan or pre-booking effective date') FROM
(
    SELECT loan_id, effective_date FROM expected UNION ALL SELECT loan_id, effective_date FROM cash
) AS f LEFT JOIN contracts AS c USING (loan_id)
WHERE c.loan_id = toUUID('00000000-0000-0000-0000-000000000000') OR f.effective_date < c.booked_on;
SELECT throwIf(count() > 0, 'Allocation without matching cash transaction')
FROM alloc WHERE (loan_id, receipt_id) NOT IN (SELECT loan_id, txn_id FROM cash);

CREATE TEMPORARY TABLE plans AS
SELECT d.day AS day, r.loan_id AS loan_id, argMax(r.revision_id, (r.effective_date, r.revision_id)) AS revision_id
FROM revisions AS r CROSS JOIN close_days AS d
WHERE r.effective_date <= d.day GROUP BY d.day, r.loan_id;

SELECT throwIf(count() > 0, 'Incomplete contractual schedule') FROM revisions AS r
LEFT JOIN
(
    SELECT loan_id, revision_id, count() AS n, sum(principal) AS p, sum(interest) AS i, sum(fee) AS f
    FROM lines GROUP BY loan_id, revision_id
) AS l USING (loan_id, revision_id)
WHERE (r.loan_id, r.revision_id) IN (SELECT loan_id, revision_id FROM plans)
  AND (r.installment_count != l.n OR r.total_principal != l.p OR r.total_interest != l.i OR r.total_fee != l.f);

CREATE TEMPORARY TABLE loan_days AS
SELECT c.*, d.day AS day FROM contracts AS c CROSS JOIN close_days AS d
WHERE c.booked_on <= d.day AND (c.loan_id, d.day) IN
(
    SELECT loan_id, day FROM funding CROSS JOIN close_days WHERE effective_date <= day
);
SELECT throwIf(count() > 0, 'Funded loan missing active schedule') FROM loan_days
WHERE (loan_id, day) NOT IN (SELECT loan_id, day FROM plans);

CREATE TEMPORARY TABLE installment_moves AS
SELECT m.loan_id AS loan_id, m.installment_id AS installment_id, d.day AS day,
       sumIf(amount, component = 'principal') AS p,
       sumIf(amount, component = 'interest') AS i,
       sumIf(amount, component = 'fee') AS f,
       max(effective_date) AS last_change
FROM movements AS m CROSS JOIN close_days AS d
WHERE effective_date <= d.day AND installment_id > 0
  AND reason IN ('allocation','waiver','charge_off','correction')
GROUP BY m.loan_id, m.installment_id, d.day;

CREATE TEMPORARY TABLE contractual_lines AS
SELECT p.day AS day, l.loan_id AS loan_id, l.revision_id AS revision_id,
       l.installment_id AS installment_id, l.due_date AS due_date, l.principal AS principal,
       l.interest AS interest, l.fee AS fee
FROM plans AS p INNER JOIN lines AS l USING (loan_id, revision_id)
WHERE (l.loan_id, p.day) IN (SELECT loan_id, day FROM loan_days);
SELECT throwIf(count() > 0, 'Active plan omits installment with prior movements')
FROM installment_moves WHERE (loan_id, installment_id, day) NOT IN
    (SELECT loan_id, installment_id, day FROM contractual_lines);

CREATE TEMPORARY TABLE installment_close AS
SELECT l.day AS day, l.loan_id AS loan_id, l.revision_id AS revision_id,
       l.installment_id AS installment_id, l.due_date AS due_date,
       l.principal AS principal, l.interest AS interest, l.fee AS fee,
       l.principal + m.p AS p_open, l.interest + m.i AS i_open, l.fee + m.f AS f_open,
       p_open + i_open + f_open AS total_open,
       if(l.due_date < l.day, total_open, 0) AS overdue,
       if(overdue > 0, dateDiff('day', l.due_date, l.day), 0) AS dpd,
       m.last_change AS last_change
FROM contractual_lines AS l LEFT JOIN installment_moves AS m USING (loan_id, installment_id, day);
SELECT throwIf(countIf(least(p_open, i_open, f_open) < 0) > 0, 'Overapplied installment component')
FROM installment_close;

CREATE TEMPORARY TABLE balances AS
SELECT m.loan_id AS loan_id, d.day AS day,
       sumIf(amount, component='principal' AND reason!='recovery' AND effective_date < d.day) AS opening,
       sumIf(amount, reason='funding' AND effective_date=d.day) AS funding_today,
       -sumIf(amount, component='principal' AND reason='allocation' AND effective_date=d.day) AS paid_today,
       sumIf(amount, component='principal' AND reason NOT IN ('funding','allocation','charge_off','recovery') AND effective_date=d.day) AS adjusted_today,
       -sumIf(amount, component='principal' AND reason='charge_off' AND effective_date=d.day) AS charged_off_today,
       sumIf(amount, reason='recovery' AND effective_date=d.day) AS recovered_today,
       sumIf(amount, component='principal' AND reason!='recovery') AS p,
       sumIf(amount, component='interest' AND reason!='recovery') AS i,
       sumIf(amount, component='fee' AND reason!='recovery') AS f,
       -sumIf(amount, component='interest' AND reason='allocation' AND effective_date=d.day) AS interest_paid_today,
       -sumIf(amount, component='fee' AND reason='allocation' AND effective_date=d.day) AS fee_paid_today,
       -sumIf(amount, reason='allocation' AND effective_date<d.day)
           + sumIf(amount, reason='recovery' AND effective_date<d.day) AS prior_applied,
       -sumIf(amount, reason='allocation') + sumIf(amount, reason='recovery') AS applied,
       max(effective_date) AS last_movement
FROM movements AS m CROSS JOIN close_days AS d
WHERE effective_date <= d.day GROUP BY m.loan_id, d.day;

CREATE TEMPORARY TABLE cash_balances AS
SELECT c.loan_id AS loan_id, d.day AS day, sum(amount) AS received,
       sumIf(amount, effective_date = d.day) AS received_today, max(effective_date) AS last_cash
FROM cash AS c CROSS JOIN close_days AS d WHERE effective_date <= d.day GROUP BY c.loan_id, d.day;

CREATE TEMPORARY TABLE loan_close AS
SELECT l.day AS day, l.loan_id AS loan_id, l.product_version AS product_version, l.currency AS currency,
       toStartOfMonth(first_funded) AS vintage, l.risk_band AS risk_band,
       b.opening AS opening, b.funding_today AS funding_today, b.paid_today AS paid_today,
       b.adjusted_today AS adjusted_today, b.charged_off_today AS charged_off_today, b.recovered_today AS recovered_today,
       b.p AS p, b.i AS i, b.f AS f, c.received_today AS cash_today, c.received - b.applied AS unapplied,
       c.received - c.received_today - b.prior_applied AS opening_unapplied,
       b.interest_paid_today AS interest_paid_today, b.fee_paid_today AS fee_paid_today,
       a.p_overdue AS p_overdue, a.i_overdue AS i_overdue, a.f_overdue AS f_overdue,
       a.loan_overdue AS overdue, a.oldest AS oldest, a.dpd AS dpd,
       multiIf(dpd=0,'current',dpd<=30,'1-30',dpd<=60,'31-60',dpd<=90,'61-90','91+') AS bucket
FROM loan_days AS l INNER JOIN balances AS b USING (loan_id, day)
INNER JOIN (SELECT loan_id, min(effective_date) AS first_funded FROM funding GROUP BY loan_id) AS orig USING (loan_id)
LEFT JOIN cash_balances AS c USING (loan_id, day)
INNER JOIN
(
    SELECT loan_id, day, sum(overdue) AS loan_overdue, minOrNullIf(due_date, overdue>0) AS oldest,
           max(dpd) AS dpd, sum(total_open) AS scheduled_open,
           sumIf(p_open, due_date<day) AS p_overdue, sumIf(i_open, due_date<day) AS i_overdue,
           sumIf(f_open, due_date<day) AS f_overdue
    FROM installment_close GROUP BY loan_id, day
) AS a USING (loan_id, day)
WHERE b.p!=0 OR b.i!=0 OR b.f!=0 OR unapplied!=0 OR a.scheduled_open!=0
      OR greatest(b.last_movement,c.last_cash)=l.day;

SELECT throwIf(countIf(p != opening + funding_today - paid_today + adjusted_today - charged_off_today
                       OR unapplied != opening_unapplied + cash_today - paid_today - interest_paid_today - fee_paid_today - recovered_today
                       OR overdue != p_overdue + i_overdue + f_overdue OR least(p,i,f,unapplied)<0) > 0, 'Receivable or cash reconciliation failed') FROM loan_close;

INSERT INTO lending.snap_installment_daily
SELECT day, {run:UUID}, loan_id, revision_id, installment_id, due_date, principal, interest, fee,
       p_open, i_open, f_open, overdue, dpd FROM installment_close
WHERE (total_open > 0 OR last_change=day) AND (loan_id,day) IN (SELECT loan_id,day FROM loan_close);

INSERT INTO lending.snap_loan_daily
SELECT day, {run:UUID}, loan_id, product_version, currency, vintage, risk_band, opening,
       funding_today, paid_today, adjusted_today, charged_off_today, recovered_today, p,i,f,cash_today,
       unapplied,overdue,oldest,dpd,bucket,
       opening_unapplied,interest_paid_today,fee_paid_today,p_overdue,i_overdue,f_overdue FROM loan_close;

-- Controls reference the frozen build inputs. Verify the persisted rows before publishing.
CREATE TEMPORARY TABLE controls AS
SELECT l.day AS day, l.currency AS currency, count() AS loans, sum(i.n) AS installments,
       sum(l.p) AS principal, sum(l.overdue) AS overdue
FROM loan_close AS l LEFT JOIN
(
    SELECT loan_id, day, count() AS n FROM installment_close WHERE total_open>0 OR last_change=day
    GROUP BY loan_id, day
) AS i USING (loan_id, day)
GROUP BY l.day, l.currency;

SELECT throwIf(count() > 0, 'Stored snapshot differs from build controls') FROM
(
    SELECT day, currency, loans, installments, principal, overdue FROM controls
    EXCEPT DISTINCT
    SELECT business_date, currency, loans, installments, principal, overdue
    FROM lending.snapshot_control WHERE run_id={run:UUID} AND overdue=installment_overdue
);
INSERT INTO lending.close_publication
SELECT parent+1, parent, {run:UUID}, {start_date:Date}, through_date_new, {cutoff:DateTime64(3, 'UTC')},
       now64(3,'UTC'), {reason:String},
       (SELECT mapFromArrays(groupArray(source),groupArray(seq)) FROM marks),
       (SELECT groupArray((day,currency,loans,installments,principal,overdue)) FROM controls)
FROM publication_context;
