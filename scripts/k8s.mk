CLUSTER_CPUS ?= 4
CLUSTER_MEMORY ?= 8g
NODE_IMAGE := docker.io/kindest/node:v1.35.5

.PHONY: runtime cluster-create cluster-delete

runtime:
	@container system start --enable-kernel-install

cluster-create: runtime
	@set -eu; umask 077; mkdir -p .local; \
	clusters=$$(container cluster list --quiet); \
	if grep -Fxq -- "$(CLUSTER_NAME)" <<< "$$clusters"; then \
		container cluster write-config --name "$(CLUSTER_NAME)" --kubeconfig "$(KUBECONFIG)"; \
	else \
		container cluster create --name "$(CLUSTER_NAME)" --node-image "$(NODE_IMAGE)" \
			--cpus "$(CLUSTER_CPUS)" --memory "$(CLUSTER_MEMORY)"; \
	fi; \
	kubectl config use-context "$(CLUSTER_NAME)" >/dev/null
	@$(KUBECTL) wait --for=condition=Ready node --all --timeout=3m
	@set -o pipefail; container exec "$(CLUSTER_NAME)" cat /kind/manifests/default-storage.yaml | \
		kubectl --context "$(CLUSTER_NAME)" apply -f -
	@set -o pipefail; $(KUBECTL) create namespace clickhouse --dry-run=client -o yaml | $(KUBECTL) apply -f -

cluster-delete:
	@container system start --disable-kernel-install
	@set -eu; clusters=$$(container cluster list --quiet); \
	if grep -Fxq -- "$(CLUSTER_NAME)" <<< "$$clusters"; then \
		container cluster delete --name "$(CLUSTER_NAME)"; \
	else \
		echo "Cluster '$(CLUSTER_NAME)' is already absent."; \
	fi

# Create each local credential once. Read generated values through stdin.
define ensure-secret
@set -euo pipefail; \
existing=$$($(KUBECTL) get secret $(1) --ignore-not-found -o name); \
if [[ -z $$existing ]]; then \
	password=$$(openssl rand -hex 24); \
	printf '%s\n' $(2) "$(3)=$$password" | $(KUBECTL) create secret generic $(1) --from-env-file=/dev/stdin; \
fi
endef

# Job conditions can appear before the last Pod terminates. Wait for completion
# or surface the failure and logs as soon as the controller reports it.
define run-job
@set -euo pipefail; \
job=$$($(1)); echo "$$job"; \
if ! $(KUBECTL) wait --for='jsonpath={.status.conditions}' "$$job" --timeout=$(2); then \
	$(KUBECTL) describe "$$job"; exit 1; \
fi; \
	$(KUBECTL) logs -l "batch.kubernetes.io/job-name=$${job##*/}" --all-containers=true --prefix --tail=-1; \
	if $(KUBECTL) get "$$job" -o json | jq -e 'any(.status.conditions[]?; (.type == "Failed" or .type == "FailureTarget") and .status == "True")' >/dev/null; then \
		echo "$$job failed" >&2; exit 1; \
	fi; \
$(KUBECTL) wait --for=condition=Complete "$$job" --timeout=60s
endef

# Keep Kustomize's resolved ConfigMap references and let the API name each run.
render-job = $(KUBECTL) create --dry-run=client -k $(1) -l local-resource=$(2) -o json | jq -e 'del(.metadata.name)'

# Each reader has a local catalog. Its stable host Service includes its replica index.
reader-count = $(KUBECTL) get chi reader -o json | jq -er '.spec.configuration.clusters | select(length == 1) | .[0] | select(.name == "local" and .layout.shardsCount == 1) | .layout.replicasCount | select(. >= 1)'
