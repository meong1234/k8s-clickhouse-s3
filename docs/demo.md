# Observe the single-writer, multiple-reader demo

Start with `make up` and `make migrate` from the repo root. The demo uses synthetic loan data so a reader can be checked against known balances. The same storage and refresh mechanics apply to any table on the shared policy. [Architecture](../README.md) · [Local setup](local-setup.md)

## Inspect one table on all three hosts

Run these read-only queries against each Pod directly. A connection to the reporting Service selects just one reader.

```sh
export KUBECONFIG="$PWD/.local/apple.kubeconfig"
for pod in chi-writer-local-0-0-0 chi-reader-local-0-0-0 chi-reader-local-0-1-0; do
  kubectl -n clickhouse exec "$pod" -c clickhouse -- /usr/bin/clickhouse client --query \
    "SELECT hostName(), uuid, storage_policy FROM system.tables
     WHERE database = 'swmr' AND name = 'writer_heartbeat'"
  kubectl -n clickhouse exec "$pod" -c clickhouse -- /usr/bin/clickhouse client --query \
    "SELECT name, metadata_type, is_read_only, cache_path FROM system.disks
     WHERE name IN (SELECT arrayJoin(disks) FROM system.storage_policies WHERE policy_name = 'shared_storage')"
  kubectl -n clickhouse exec "$pod" -c clickhouse -- /usr/bin/clickhouse client --query \
    "SELECT max(observed_at) AS latest_writer_time FROM swmr.writer_heartbeat"
done
```

Expect the same table UUID and `shared_storage` policy on all three hosts. The disk reports `PlainRewritable` everywhere and `is_read_only` values of `0`, `1`, and `1` respectively. The writer uses `shared_s3` directly. Each reader uses `shared_s3_cache` with a path on its own PVC. Repeat the queries to see the writer timestamp advance on each host. The timestamps may already match by the time you query both readers.

## Check a write through every reader

Run `make smoke`. It sends the same synthetic USD 1,000 loan, receipt, reversal, and schedule amendment through `clickhouse-writer` twice with stable IDs. The Job polls each reader directly and checks exactly one loan position at each of three knowledge cutoffs. All three describe February 15. A later cutoff includes information first recorded after that date. [Fixture](../tests/smoke/loan-scenario.sql) · [Reader assertions](../tests/smoke/verify-refresh.job.yaml)

| Known through | Information visible to the report | Principal outstanding | Unpaid amount due |
| --- | --- | ---: | ---: |
| February 15 | Receipt with USD 150 applied to principal | 850 | 260 |
| February 20 | Backdated return reverses the receipt | 1,000 | 445 |
| February 21 | Schedule amendment moves the first due date to February 25 | 1,000 | 0 |

Look for a line naming **each reader** and the loan it reconciled, followed by `Reporting Service reconciled loan` for the public query path. The permissions checks print `Reader SQL INSERT denied`, `Reader S3 PUT denied`, `Reader S3 GET verified`, and `Reader S3 DELETE denied`. These check the analytics account and the S3 reader identity independently. [S3 access test](../kubernetes/analytics/objectstore/local/verify-reader-access.job.yaml)

## Optional demo of a report across two tables

A heartbeat can be fresh while one table in a report still lags. The March 31 example makes that visible. The writer builds a daily loan snapshot and a daily installment snapshot, then publishes their expected counts and totals under one run ID. A reader asks `lending.published_run` for a particular day and release. The lookup returns a run only after the reader sees the publication chain and both snapshots reconcile locally. Until then it returns zero rows. [Publication and reader checks](../migrations/sql/shared/00003_close_snapshots.sql)

| March 31 release | Principal | Unapplied cash | Overdue |
| --- | ---: | ---: | ---: |
| 1 · Original | 800 | 5 | 0 |
| 2 · After a return recorded April 2, effective March 28 | 1,000 | 0 | 220 |

To reproduce both answers, run the integration test from the repo root with ClickHouse 26.11, Goose 3.30.2, and Python 3 available. It uses disposable servers on local disk and deliberately makes the publication and snapshot tables visible in stages to test the reader's check. [Month-end test](../tests/close/test_close.py)

```sh
python3 tests/close/test_close.py
```

On a fresh migrated cluster, the same scenario uses `make close` as a separate writer job. Before publishing the first release, load the original facts and six feed checkpoints into the writer as `ingest`. [Original fixture](../tests/close/original.sql)

```sh
make close BUSINESS_DATE=2026-03-27 END_DATE=2026-04-01 KNOWN_AT='2026-04-01 23:59:59'
```

Next, load the return and updated checkpoints as `ingest`, then restate from the earliest affected day. The job rebuilds through April 1 and preserves the first release. [Return fixture](../tests/close/reversal.sql)

```sh
make close BUSINESS_DATE=2026-03-28 KNOWN_AT='2026-04-02 12:00:00' REASON='Backdated settlement return'
```

On a reader, run the query with `release = 1` for the original March 31 result and `release = 2` for the restatement. The February smoke fixture and March publication fixture have separate inputs.

```sql
SELECT loan_id, closing_principal, closing_unapplied, overdue_amount
FROM lending.snap_loan_daily
WHERE business_date = '2026-03-31'
  AND run_id IN (
      SELECT run_id FROM lending.published_run(day = '2026-03-31', release = 1)
  );
```
