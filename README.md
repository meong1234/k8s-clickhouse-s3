# One ClickHouse writer, multiple readers on S3

This demo sets up one ClickHouse writer and two read-only reporting servers on a local Kubernetes cluster. The writer stores table data in S3 using `s3_plain_rewritable`. Both readers query those same objects. Silo provides the local S3-compatible storage.

Use this design when you want to add reporting capacity without keeping a full copy of the tables on every reader or running ClickHouse Keeper. Each reader discovers new writes on its own schedule, so a report can briefly miss a recent insert.

The main trade-off is write availability. With replication and a healthy Keeper quorum, clients can send inserts to another writable replica. Here, ingestion pauses until you recover or safely replace the single writer.

## How it works

ClickHouse stores a batch of inserted rows in a **part**, a set of files containing sorted data and indexes. Follow one such part, **P**, in the diagrams below. The local demo deploys the design on the left. Select either diagram for a larger view.

| Shared S3 · one writer, two readers | Replication + Keeper · two replicas with local disks |
| --- | --- |
| [<img src="docs/architecture.svg" width="400" alt="The writer stores Part P in S3. Both readers read the same part and keep their own SQL catalogs locally.">](docs/architecture.svg) | [<img src="docs/replication-keeper.svg" width="400" alt="Replica B fetches Part P from replica A. Both store P on local disk. Keeper coordinates replication.">](docs/replication-keeper.svg) |
| **One shared part.** Both readers fetch data from P in S3. | **Two stored copies.** Replica B fetches P from A and saves it on its own disk. Keeper tracks replication progress. |

Before the first insert, Goose creates the table on all three servers with the same table ID (UUID) and S3 prefix. That’s how each server knows where to find the table’s parts. [Shared migrations](migrations/README.md)

1. **The writer stores P.** An application sends an `INSERT` to `clickhouse-writer`. The writer saves the new rows in S3 as Part P. The insert can succeed while both readers still see only the earlier rows.
2. **Reader 0 discovers P.** Each reader refreshes its list of active parts every five seconds. Suppose Reader 0 refreshes first. Its next `SELECT` can read the new rows directly from P in S3. The same query on Reader 1 can still return the earlier result.
3. **Reader 1 discovers the same P.** On its next successful refresh, Reader 1 adds P to its own list. Now a new query on either reader can see the inserted rows. The writer stored P once, and both readers query it in place.

Later, the writer can merge P with other small parts into a larger part and retire the originals. One writer owns these merges so two servers cannot independently replace the same parts. Both readers discover the replacement on a subsequent refresh. [ClickHouse single-writer, multiple-reader design](https://clickhouse.com/blog/clickhouse-release-25-04)

## Why choose this over replication and Keeper?

**Can ingestion pause while you recover a failed writer?**

**Choose shared S3** when one writer can handle your inserts, a recovery pause is acceptable, and you expect to add readers as reporting demand grows. Each new reader queries the existing dataset. You avoid provisioning a full data disk per reader and operating a Keeper cluster.

**Choose replication with Keeper** when clients need another server to accept inserts after one fails. Clients must be able to reach a healthy writable replica, and enough Keeper members and data replicas must remain available for the configured write policy. You take on replica storage and coordination to get that write availability.

### Follow P from replica A to replica B

In the right-hand diagram, both replicas use `ReplicatedMergeTree` and can accept inserts. Suppose the client sends this insert to A.

1. **A stores P** on its local disk and records the new part in the replication log in Keeper.
2. **B discovers P** through the log, fetches the part directly from A, and saves a copy on its own disk.
3. **B can now serve P** from that local copy. Until B catches up, the same query on A and B can return different results.

**When A acknowledges the insert, does B already have a copy?** By default, A can acknowledge the insert before B has fetched P. In this two-replica example, `insert_quorum = 2` makes a successful acknowledgment require both data replicas. If either is unavailable, the client cannot get that acknowledgment, even with a healthy Keeper quorum. Two of the three Keeper members shown are sufficient to commit updates to the replication log. [ClickHouse replication](https://clickhouse.com/docs/reference/engines/table-engines/mergetree-family/replication) · [ClickHouse Keeper](https://clickhouse.com/docs/guides/oss/deployment-and-scaling/keeper)

For a cost comparison, start with the compressed size of the tables and the number of query servers you need. With replica-local disks, budget for a full copy per replica and transfers during catch-up. With shared S3, budget for retained objects, requests, and applicable transfer charges. Both designs need compute for the queries. [S3 pricing](https://aws.amazon.com/s3/pricing/)

## What to configure for production

The Altinity operator renders the settings in each `ClickHouseInstallation` (CHI) as ClickHouse XML. Edit the role’s YAML under `kubernetes/analytics/clickhouse/base/`. The examples below are excerpts from `spec.configuration.settings`. The XML shows how the same keys nest in the server configuration.

### Shared storage and deployment overlay

Both roles use the `shared_storage` policy and the same S3 prefix. The local Kustomize overlay supplies the Silo endpoint and injects separate S3 credentials into each role. For production, supply your HTTPS bucket endpoint and region in a deployment overlay, bind each ServiceAccount to its own storage identity, and enable TLS for SQL clients. Retain the same table UUIDs across hosts. Test restoring the shared objects, local catalogs, UUIDs, and grants together. [Local overlay](kubernetes/analytics/clickhouse/local/kustomization.yaml) · [Endpoint patch](kubernetes/analytics/clickhouse/local/storage-endpoint.patch.yaml)

### Writer configuration

The writer changes the parts in S3 and publishes directory metadata snapshots. Its storage identity needs read, write, and delete access to the data prefix. Keep exactly one active writer. [Writer CHI](kubernetes/analytics/clickhouse/base/writer.yaml)

```yaml
storage_configuration/disks/shared_s3/type: s3_plain_rewritable
storage_configuration/disks/shared_s3/enable_hard_links: "1"
storage_configuration/disks/shared_s3/metadata_snapshot_enabled: "1"
storage_configuration/disks/shared_s3/metadata_snapshot_write_delay_ms: "1000"
storage_configuration/policies/shared_storage/volumes/main/disk: shared_s3
```

<details>
<summary>Equivalent writer XML excerpt</summary>

```xml
<clickhouse>
  <storage_configuration>
    <disks>
      <shared_s3>
        <type>s3_plain_rewritable</type>
        <enable_hard_links>1</enable_hard_links>
        <metadata_snapshot_enabled>1</metadata_snapshot_enabled>
        <metadata_snapshot_write_delay_ms>1000</metadata_snapshot_write_delay_ms>
      </shared_s3>
    </disks>
    <policies>
      <shared_storage>
        <volumes>
          <main>
            <disk>shared_s3</disk>
          </main>
        </volumes>
      </shared_storage>
    </policies>
  </storage_configuration>
</clickhouse>
```

</details>

| Area | Demo setting | Production decision |
| --- | --- | --- |
| Failover | One writer Pod owns the prefix. | Before starting a replacement, revoke the old writer’s access and verify it can no longer write. Rehearse the handover and measure the ingestion pause. |
| Merges and retention | Shared tables use `old_parts_lifetime=86400` (24 hours). The writer tracks its commits with `refresh_parts_interval=0`. | Keep inactive parts longer than worst-case reader lag plus the longest query and a recovery margin. A reader may still be scanning an old part after the writer merges it. [Goose table settings](migrations/sql/shared/00004_swmr_health.sql) |
| Capacity | The writer has a 2 GiB memory limit and a 2 GiB local volume. | Size for peak ingestion and background merges running together. Measure active part counts and merge backlog under representative load. |

### Reader configuration

Each reader uses a local filesystem cache over the read-only S3 backend. The `readonly` setting protects the underlying object store, and Silo independently limits the reader identity to list and read access. Both the raw and cached disks report `is_read_only = 1`. The smoke test reads a writer-seeded object and verifies that Silo denies PUT and DELETE. [Reader CHI](kubernetes/analytics/clickhouse/base/reader.yaml) · [S3 policies](kubernetes/analytics/objectstore/local/provision-bucket.job.yaml)

```yaml
storage_configuration/disks/shared_s3/type: s3_plain_rewritable
storage_configuration/disks/shared_s3/enable_hard_links: "1"
storage_configuration/disks/shared_s3/metadata_snapshot_enabled: "1"
storage_configuration/disks/shared_s3/readonly: "1"
storage_configuration/disks/shared_s3/skip_access_check: "1"
storage_configuration/disks/shared_s3_cache/type: cache
storage_configuration/disks/shared_s3_cache/disk: shared_s3
storage_configuration/disks/shared_s3_cache/skip_access_check: "1"
storage_configuration/disks/shared_s3_cache/path: /var/lib/clickhouse/filesystem_caches/shared_s3/
storage_configuration/disks/shared_s3_cache/max_size: "268435456"
storage_configuration/policies/shared_storage/volumes/main/disk: shared_s3_cache
```

<details>
<summary>Equivalent reader XML excerpt</summary>

```xml
<clickhouse>
  <storage_configuration>
    <disks>
      <shared_s3>
        <type>s3_plain_rewritable</type>
        <enable_hard_links>1</enable_hard_links>
        <metadata_snapshot_enabled>1</metadata_snapshot_enabled>
        <readonly>1</readonly>
        <skip_access_check>1</skip_access_check>
      </shared_s3>
      <shared_s3_cache>
        <type>cache</type>
        <disk>shared_s3</disk>
        <skip_access_check>1</skip_access_check>
        <path>/var/lib/clickhouse/filesystem_caches/shared_s3/</path>
        <max_size>268435456</max_size>
      </shared_s3_cache>
    </disks>
    <policies>
      <shared_storage>
        <volumes>
          <main>
            <disk>shared_s3_cache</disk>
          </main>
        </volumes>
      </shared_storage>
    </policies>
  </storage_configuration>
</clickhouse>
```

</details>

| Area | Demo setting | Production decision |
| --- | --- | --- |
| Part discovery | Goose sets `refresh_parts_interval=5` on reader tables. | Set a reporting lag target. Measure how quickly a write becomes visible on each reader and tune the poll interval against S3 request volume. [Reader migration Job](migrations/readers.job.yaml) |
| Traffic admission | The writer publishes a heartbeat every **30 seconds**. A heartbeat older than **120 seconds** fails the reader freshness check. Two failed readiness probes remove that reader from rotation for new connections. | Set the maximum heartbeat age you will serve and alert on zero ready readers. A fresh heartbeat proves visibility for that table alone. [Freshness view](migrations/sql/shared/00004_swmr_health.sql) · [Admission checks](scripts/migrations.mk) |
| Capacity | Each reader has a 2 GiB memory limit and a 2 GiB local volume. Application queries have a 15-minute limit. | Spread readers across failure domains and size them for peak concurrent queries. Account for the longest permitted query when setting the writer’s part retention. |

### Where is the S3 disk cache?

Each reader keeps up to **256 MiB** of part data on its own local PVC under `/var/lib/clickhouse/filesystem_caches/shared_s3/`. A cold read fetches the needed ranges from Silo. Repeating the query on that reader can serve those ranges locally while newer parts are still discovered on the normal refresh interval. The writer continues to use `shared_s3` directly.

In the two-reader Silo test, each cold scan of 131,072 rows fetched 8,416,699 bytes from source. The identical warm scan on each reader returned the same checksum, read 8,416,439 bytes from cache, and issued zero S3 GETs. [How to check cache hits](docs/operations.md#verify-a-reader-cache-hit)

## What the local setup deploys

| Command | What it does | How you know it’s done |
| --- | --- | --- |
| `make up` | Creates or reuses a single-node Kubernetes cluster on Apple’s `container` runtime. It provisions Silo, the `clickhouse` bucket, and access policies for `s3://clickhouse/data/`. The Altinity operator starts one ClickHouse writer and two readers with local volumes and separate ingestion and reporting Services. | All three servers are running. On a fresh cluster the readers are ready for schema installation. The reporting Service exists and will admit readers after migration. |
| `make migrate` | Runs Goose against each host to install shared table definitions with matching UUIDs, SQL users, and grants. Only the writer gets the materialized views that produce rows, including the heartbeat publisher. | Both readers see a fresh heartbeat through healthy read-only S3 disks, and `clickhouse-reader` has two ready endpoints for reporting. |

Run `make smoke` separately to insert a sample loan and verify that both readers can query it. [Storage configuration](kubernetes/analytics/clickhouse/local/storage-endpoint.patch.yaml) · [Migration guide](migrations/README.md)

## Run it locally

### 1. Install the prerequisites

Use an Apple silicon Mac running macOS 26 or later. The demo uses Apple `container` 1.7.1, `kubectl` with Kustomize, Helm, GNU Make, Bash, `jq`, and OpenSSL. Goose runs inside Kubernetes. The host `clickhouse-client` is optional for interactive queries. [Installation details](docs/local-setup.md#prerequisites)

### 2. Start the demo

From the repository root, you can run `make preload` to download bootstrap images ahead of time. This step is optional. To start the cluster and install its schema, run the following in order.

```sh
make up        # Start Kubernetes, Silo, and ClickHouse
make migrate   # Install the schema and admit both readers
```

### 3. Verify the result

```sh
make smoke     # Insert sample data and check each reader
```

Look for the same loan ID in each reader’s result and in `Reporting Service reconciled loan`. That confirms a write through the writer is visible on both readers and through the reporting Service.

The smoke test also checks read-only access by attempting writes that should fail. `Reader SQL INSERT denied` confirms the reporting user cannot insert rows. `Reader S3 GET verified` confirms the reader retrieved the seeded object. `Reader S3 PUT denied` and `Reader S3 DELETE denied` confirm that the reader’s storage credentials cannot upload or delete objects. A successful `make smoke` checks both the loan results and these expected denials. [Demo walkthrough](docs/demo.md)

### 4. Clean up

When you’re finished, `make down` deletes the `clickhouse-s3` cluster and its local volumes, including the Silo bucket contents and ClickHouse catalogs. Export any data you want to keep first. The Mac retains preloaded images and the cached Helm chart for the next run.
