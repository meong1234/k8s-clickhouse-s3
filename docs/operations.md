# Operating the writer and readers

Use these checks when a reader is missing from the reporting Service or when replacing a writer. The [architecture guide](../README.md) covers part discovery, merges, and retention.

## Check reader admission

Use `clickhouse-reader:9000` for reporting. Goose uses per-host Services such as `chi-reader-local-0-1` because each reader needs its own local schema. `make migrate` discovers the desired replica count from the reader installation and applies the shared migration history to every index.

The writer publishes a UTC heartbeat every 30 seconds to `swmr.writer_heartbeat`. Before admitting a reader Pod, Make checks that its shared disk is healthy and read-only and that its local `swmr.ready` view sees a heartbeat from the last 120 seconds (with 5 seconds of forward clock tolerance). Kubernetes also requires the Pod to be Ready. The admitted Pod's readiness probe repeats the watermark check every 10 seconds and fails after two consecutive misses. A stale reader leaves the Service for new connections and can rejoin when the heartbeat returns. Existing TCP sessions can continue. Keep host clocks synchronized.

A replacement reader Pod starts outside the reporting Service. After replacing a Pod or increasing the reader installation's `replicasCount`, run `make migrate` to verify and admit the new Pod. A normal container restart in the same Pod retains admission. A writer outage eventually makes every reader's heartbeat stale, even if S3 can still serve earlier parts.

```sh
export KUBECONFIG="$PWD/.local/apple.kubeconfig"
kubectl -n clickhouse get pods -l clickhouse-role=reader -L swmr-serving
kubectl -n clickhouse get endpointslice -l kubernetes.io/service-name=clickhouse-reader
kubectl -n clickhouse exec chi-reader-local-0-0-0 -- /usr/bin/clickhouse client \
  --query "SELECT hostName(), watermark, dateDiff('second', watermark, now()) AS lag_seconds FROM swmr.ready"
```

Scrape each ClickHouse Pod on port 9363 at `/metrics`. Alert on zero ready reporting endpoints, sustained per-reader watermark lag, S3 request failures, reader restarts, and writer disk pressure. Budget object storage for inactive parts at peak merge rates.

## Verify a reader cache hit

After `make migrate` and `make smoke`, run the same scan twice on one reader Pod. The query reads a stored column. Its settings disable the query result cache and uncompressed block cache so the filesystem cache can be measured separately.

```sh
export KUBECONFIG="$PWD/.local/apple.kubeconfig"
pod=chi-reader-local-0-0-0
reader() { kubectl -n clickhouse exec "$pod" -c clickhouse -- clickhouse-client "$@"; }
run_id="swmr-cache-$(date +%s)"
for pass in first repeat; do
  reader --query_id="$run_id-$pass" --query \
    "SELECT sum(cityHash64(loan_id)) FROM lending.funded_loans
     SETTINGS use_query_cache=0, use_uncompressed_cache=0, enable_filesystem_cache=1"
done
reader --query "SYSTEM FLUSH LOGS query_log"
reader --param_run="$run_id" --query \
  "SELECT query_id, ProfileEvents['CachedReadBufferReadFromCacheBytes'] AS cache_bytes,
          ProfileEvents['CachedReadBufferReadFromSourceBytes'] AS source_bytes,
          ProfileEvents['S3GetObject'] AS s3_gets
   FROM system.query_log
   WHERE type = 'QueryFinish' AND startsWith(query_id, concat({run:String}, '-'))
   ORDER BY query_id"
```

The checksums should match for an unchanged dataset. On the repeat scan, look for positive `cache_bytes` and zero `source_bytes`. The first scan may also hit cache if smoke has already read the same part. Each reader warms its own cache. To check the second one, set `pod=chi-reader-local-0-1-0` before running the commands.

On ClickHouse 26.11.17.11, set `readonly=1` on the underlying S3 disk and keep the Silo reader policy read-only. The separate `read_only=1` option wraps the entire disk and prevents this build from attaching a cache to it. Size the local cache below the PVC capacity to leave room for the catalog and system logs. [Reader manifest](../kubernetes/analytics/clickhouse/base/reader.yaml) · [ClickHouse cache disk reference](https://clickhouse.com/docs/concepts/features/configuration/server-config/storing-data#using-local-cache)

## Writer recovery and production rollout

A singleton StatefulSet provides normal rollout ordering. A partitioned writer can retain S3 access after Kubernetes loses contact with its node. Before starting a replacement writer, isolate the old host and revoke or deny its write access to the prefix. Verify the storage-side denial, then grant the replacement its writer identity. Keep ingestion paused until the replacement can read the existing UUIDs and both readers see its heartbeat. Force-deleting a writer Pod alone cannot establish exclusivity.

Budget retention for maximum reader lag, the longest query, and recovery margin. The demo allows 24 hours for inactive parts. Its application query budget is 15 minutes, 512 MiB, and two threads. Each server has a 2 GiB container limit and a server memory ratio of 0.80. Drain readers before destructive DDL, prefix cleanup, or lifecycle changes. [Upstream discussion of old-part removal](https://github.com/ClickHouse/ClickHouse/issues/124083)

For a live deployment, bind the distinct writer and reader ServiceAccounts to prefix-scoped cloud identities, use TLS for S3 and SQL traffic, and restrict network access to direct host, administration, and metrics ports. The local overlay injects generated Silo credentials and uses cluster-internal HTTP. Provision multi-zone compute and durable volumes, configure external writer fencing, and rehearse restoring the bucket, SQL catalog, grants and close history together. A single-node Silo test cannot verify those deployment guarantees.
