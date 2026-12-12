CLICKHOUSE := kubernetes/analytics/clickhouse/local
OPERATOR_VALUES := kubernetes/operators/clickhouse-operator/local/values.yaml
OPERATOR_VERSION := 0.27.1
OPERATOR_CHART := .local/charts/altinity-clickhouse-operator-$(OPERATOR_VERSION).tgz

.PHONY: operator-setup clickhouse-setup verify-refresh

$(OPERATOR_CHART):
	@mkdir -p "$(@D)"
	@set -eu; staging=$$(mktemp -d "$(@D)/pull.XXXXXX"); \
	trap 'rm -rf "$$staging"' EXIT; \
	helm pull altinity-clickhouse-operator --repo https://docs.altinity.com/clickhouse-operator/ \
		--version "$(OPERATOR_VERSION)" --destination "$$staging"; \
	mv "$$staging/$(@F)" "$@"

operator-setup: images-ready
	helm upgrade --install operator "$(OPERATOR_CHART)" \
		--kube-context $(CLUSTER_NAME) --namespace clickhouse -f $(OPERATOR_VALUES) --wait --timeout 5m

clickhouse-setup: objectstore-setup operator-setup
	@set -o pipefail; $(KUBECTL) create --dry-run=client -k $(CLICKHOUSE) -l clickhouse-role=writer -o json | \
		jq -es 'length == 1 and (.[0].spec.configuration.clusters | length == 1 and .[0].layout == {"shardsCount":1,"replicasCount":1})' >/dev/null || \
		{ echo "The shared S3 prefix requires exactly one writer host" >&2; exit 1; }
	$(call ensure-secret,sql-bootstrap,,password)
	$(call ensure-secret,sql-bootstrap-reader,,password)
	$(KUBECTL) apply -k $(CLICKHOUSE)
	@set -euo pipefail; readers=$$($(reader-count)); deadline=$$((SECONDS+600)); \
	while (( SECONDS < deadline )); do \
		pods=$$($(KUBECTL) get pods -l 'clickhouse.altinity.com/chi in (writer,reader)' -o json); \
		failed=$$(jq -r '.items[] | select(.metadata.deletionTimestamp == null) | select(any(.status.containerStatuses[]?; .state.waiting.reason == "CrashLoopBackOff" or .state.waiting.reason == "ImagePullBackOff")) | .metadata.name' <<< "$$pods"); \
		if [[ -n "$$failed" ]] && (( SECONDS >= 30 )); then \
			for pod in $$failed; do \
				$(KUBECTL) get pod "$$pod"; \
				$(KUBECTL) logs "$$pod" -c clickhouse --previous --tail=100 | grep -m1 '<Error> Application:' || true; \
			done; exit 1; \
		fi; \
		ready=$$(jq '[.items[] | select(.metadata.deletionTimestamp == null) | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] | length' <<< "$$pods"); \
		if (( ready == readers+1 )) && $(KUBECTL) get chi writer reader -o json | jq -e 'all(.items[]; .status.status == "Completed")' >/dev/null; then \
			echo "ClickHouse ready: 1 writer and $$readers readers"; exit 0; \
		fi; sleep 5; \
	done; $(KUBECTL) get chi,pods; echo "Timed out waiting for ClickHouse" >&2; exit 1

verify-refresh:
	$(KUBECTL) apply -k tests/smoke -l local-resource=smoke-sql
	$(call run-job,count=$$($(reader-count)) && $(call render-job,tests/smoke,job) | kubectl set env --local -f - READER_COUNT="$$count" -o yaml | $(KUBECTL) create -f - -o name,4m)
