# Run the SWMR design locally

The local cluster runs ClickHouse 26.11.17.11, the Altinity operator, and Silo on one Apple Kubernetes node. For the data path and consistency model, start with the [architecture overview](../README.md).

## Prerequisites

Use an Apple silicon Mac with macOS 26 or later, Apple `container` 1.7.1, kubectl with Kustomize, Helm, GNU Make, Bash, jq, and OpenSSL. Install the runtime with `brew install --formula container`. The host client example below also uses `clickhouse-client`.

## Optional image preload

Run `make preload` before bootstrap to move downloads off the startup path. It starts the Apple runtime, installs the kernel if needed, caches the pinned Helm chart under `.local/charts/`, and warms the Mac's Linux/arm64 image store. It can run before the cluster exists. It covers the node, ClickHouse server, Altinity operator and metrics exporter, Silo, and the S3 provisioning client. Goose is pulled at migration time.

During `make up`, images already on the node are skipped. Missing images are imported from the Mac or pulled from the registry on a cache miss. Up to three images are staged concurrently. Set `IMAGE_JOBS=1` to serialize them. The host cache survives cluster recreation. Cached release tags are reused, so change the pinned tag when upgrading.

## Bootstrap and verify

```sh
make up
make migrate
make smoke
```

1. `make up` starts the Apple runtime and creates or reuses the `clickhouse-s3` cluster. The Kubernetes v1.35.5 node defaults to 4 CPUs and 8 GiB of memory. Set `CLUSTER_CPUS` and `CLUSTER_MEMORY` before first creation to change its size. Make uses `.local/apple.kubeconfig` and installs the node image's local volume provisioner.
2. The bootstrap stages missing images, installs Silo, provisions the bucket and access policies, installs the Altinity operator, and waits for both ClickHouse installations. Use `make -j2 up` to let Silo and the operator install concurrently.
3. `make migrate` applies Goose migrations directly to the writer and each reader, checks reader freshness, and waits for the reporting Service to admit all configured readers. Re-run it after replacing or adding a reader Pod. [Migration guide](../migrations/README.md)
4. `make smoke` runs two Jobs. One verifies that each reader and the reporting Service see a loan written through the writer. The other checks the reader's S3 permissions against Silo. Make prints the Job names and logs.

## Connect to a reader

```sh
export KUBECONFIG="$PWD/.local/apple.kubeconfig"
kubectl -n clickhouse get chi,pod,svc,pvc,job
kubectl -n clickhouse port-forward svc/clickhouse-reader 19000:9000
```

After `make smoke`, run this in a second terminal from the repo root. It returns the reader's hostname and the number of distinct smoke loans visible there. Each successful smoke run adds one loan.

```sh
export KUBECONFIG="$PWD/.local/apple.kubeconfig"
CLICKHOUSE_PASSWORD="$(kubectl -n clickhouse get secret sql-reader -o jsonpath='{.data.password}' | openssl base64 -d -A)" \
  clickhouse-client --host 127.0.0.1 --port 19000 --user analytics \
  --query "SELECT hostName(), uniqExact(loan_id) FROM lending.funded_loans WHERE channel = 'smoke'"
```

To compare both readers directly, use the per-host queries in the [demo walkthrough](demo.md#inspect-one-table-on-all-three-hosts).

## Clean up

`make down` deletes the local cluster and its node-local volumes, including Silo objects and any published closes. Export data you need first. The Mac keeps its preloaded images and Helm chart. Run `make up` followed by `make migrate` to start fresh.

Apple container 1.7.1 requires recreating a stopped control plane. Export data you need before stopping the runtime. An older k3d cluster, if present, keeps its own Silo bucket and ClickHouse data. [Apple cluster lifecycle](https://github.com/apple/container/blob/1.7.1/docs/cluster.md#recovering-a-stopped-cluster)
