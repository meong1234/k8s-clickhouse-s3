-- Synthetic source IDs and business timestamps stay stable on replay.
INSERT INTO lending.application_decisions
    (application_id, borrower_key, applied_on, decided_on, product_code, channel,
     risk_band, currency, requested_amount, approved_amount, outcome, recorded_at)
VALUES ({application:UUID}, {borrower:UUID}, '2026-01-01', '2026-01-02',
        'test_term_loan', 'smoke', 'B', 'USD', 1000, 1000, 'approved', '2026-01-02 09:00:00');

INSERT INTO lending.funded_loans
    (loan_id, application_id, borrower_key, funded_on, product_code, channel,
     risk_band, currency, principal_funded, recorded_at)
VALUES ({loan:UUID}, {application:UUID}, {borrower:UUID}, '2026-01-03',
        'test_term_loan', 'smoke', 'B', 'USD', 1000, '2026-01-03 09:00:00');

INSERT INTO lending.repayment_schedules (loan_id, revision, effective_on, recorded_at, installments)
VALUES
    ({loan:UUID}, 1, '2026-01-03', '2026-01-03 09:00:00', [(1,'2026-02-01',400,40,5),(2,'2026-03-01',600,60,0)]),
    ({loan:UUID}, 2, '2026-02-12', '2026-02-21 09:00:00', [(1,'2026-02-25',400,40,5),(2,'2026-03-01',600,60,0)]);

INSERT INTO lending.payment_postings
    (loan_id, posting_id, posted_on, recorded_at, kind, related_posting_id, cash_amount, allocations)
VALUES
    ({loan:UUID}, {receipt:UUID}, '2026-02-02', '2026-02-02 09:00:00', 'receipt', NULL, 200, [(1,140,40,5),(2,10,0,0)]),
    ({loan:UUID}, {reversal:UUID}, '2026-02-10', '2026-02-20 09:00:00', 'reversal', {receipt:UUID}, 200, [(1,140,40,5),(2,10,0,0)]);
