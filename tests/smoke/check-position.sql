SELECT countIf(
    principal_funded = 1000 AND principal_outstanding = {outstanding:Int32}
    AND cash_received_net = {cash:Int32} AND unapplied_cash = {unapplied:Int32}
    AND amount_due_unpaid = {due:Int32} AND days_past_due = {dpd:Int32}
) = 1 AND count() = 1
FROM lending.loan_position(as_of = '2026-02-15', known_at = {cutoff:String})
WHERE loan_id = {loan:UUID};
