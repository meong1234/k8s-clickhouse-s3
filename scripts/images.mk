IMAGE_JOBS ?= 3

.PHONY: preload images-ready

# preload warms the Mac before cluster creation. up stages only missing node images.
preload: runtime $(OPERATOR_CHART)
images-ready: cluster-create $(OPERATOR_CHART)

# xargs runs one Bash process per reference and propagates worker failures to Make.
define load-image
set -euo pipefail
node=$$1
image=$$2
if [[ -n "$$node" ]] && container exec "$$node" crictl inspecti --quiet "$$image" >/dev/null 2>&1; then
    echo "Node cache hit: $$image"
    exit 0
fi
if container image inspect "$$image" 2>/dev/null | jq -e 'any(.[].variants[].config; .os == "linux" and .architecture == "arm64")' >/dev/null; then
    echo "Host cache hit: $$image"
else
    echo "Pulling $$image"
    container image pull --platform linux/arm64 --progress none "$$image"
fi
if [[ -n "$$node" ]]; then
    echo "Loading $$image into $$node"
    container image save --platform linux/arm64 "$$image" | \
        container exec -i "$$node" ctr --namespace k8s.io images import --platform linux/arm64 - >/dev/null
    container exec "$$node" crictl inspecti --quiet "$$image" >/dev/null
fi
endef

preload images-ready: export LOAD_IMAGE = $(load-image)
images-ready: preload-node = $(CLUSTER_NAME)
preload images-ready:
	@set -euo pipefail; \
	manifests=$$({ helm template operator "$(OPERATOR_CHART)" --namespace clickhouse -f "$(OPERATOR_VALUES)" && \
		kubectl kustomize "$(CLICKHOUSE)" && kubectl kustomize "$(OBJECTSTORE)" && \
		cat "$(OBJECTSTORE)/provision-bucket.job.yaml"; }); \
	{ if [[ "$@" == preload ]]; then echo "image: $(NODE_IMAGE)"; fi; printf '%s\n' "$$manifests"; } | \
		awk '$$1 == "image:" { gsub(/["\047]/, "", $$2); n = split($$2, part, "/"); \
			if (n == 1) print "docker.io/library/" $$2; \
			else if (part[1] ~ /[.:]/ || part[1] == "localhost") print $$2; \
			else print "docker.io/" $$2 }' | \
		LC_ALL=C sort -u | xargs -n 1 -P "$(IMAGE_JOBS)" /bin/bash -c "$$LOAD_IMAGE" _ "$(preload-node)"
