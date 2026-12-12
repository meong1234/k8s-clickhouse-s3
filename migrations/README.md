# Goose migrations for the writer and readers

Sharing S3 parts requires every host to agree on table identity. Goose installs shared table definitions with fixed UUIDs in each local catalog. It installs the balance movement triggers and heartbeat publisher only on the writer because both produce new parts. [How ClickHouse shares MergeTree parts](../README.md#how-it-works)

`make migrate` runs Goose after the local cluster is up. The writer Job applies `sql/shared/` and then `sql/writer/`. An indexed reader Job runs `sql/shared/` against each host Service. After both Jobs succeed, Make verifies each reader watermark and admits the Pod to the reporting Service. Each server tracks shared versions in `default.lending_schema_version`. The writer tracks its additional versions in `default.lending_writer_version`.

| Migration | Objects to look for |
| --- | --- |
| [Shared 00001 · Lending baseline](sql/shared/00001_lending_baseline.sql) | Application decisions, funding, repayment schedules, payment postings, the as-of `loan_position` view, and the application user's initial grants |
| [Shared 00002 · Financial facts](sql/shared/00002_financial_facts.sql) | Contract terms, disbursements, installment dues, cash receipts, allocations, servicing adjustments, source checkpoints, and the `loan_balance_movement` destination table |
| [Shared 00003 · Daily close](sql/shared/00003_close_snapshots.sql) | Loan and installment snapshots, release publication, and the views that make a reconciled run available to readers |
| [Shared 00004 · SWMR health](sql/shared/00004_swmr_health.sql) | Writer heartbeat table, reader freshness view, and limits for the application login |
| [Writer 00001 · Movement triggers](sql/writer/00001_movement_triggers.sql) | Incremental views and backfills for disbursements, allocations, and servicing, followed by the grants for ingestion and close publication |
| [Writer 00002 · Heartbeat publisher](sql/writer/00002_swmr_heartbeat.sql) | Publishes the writer clock every 30 seconds |

## Adding a migration

1. Choose `sql/shared/` for objects needed by both roles or `sql/writer/` for writer-only objects. Each directory has its own Goose sequence. Add the next numbered file in that directory for schema changes.
2. Use `-- +goose NO TRANSACTION` for ClickHouse DDL and make each statement safe to retry. Give shared S3-backed tables the same explicit UUID on every host. The Job supplies role-specific settings such as `REFRESH_INTERVAL`.
3. List the file under the matching ConfigMap in [kustomization.yaml](kustomization.yaml). Run `make migrate` once at a time.

The [demo walkthrough](../docs/demo.md) exercises these objects through the reporting Service and shows how a reader checks a multi-table release.
