.PHONY: migrate sql-writer sql-reader sql-close

# Pass Goose a password hash so SQL and migration diagnostics contain no login password.
sql-writer sql-reader sql-close:
	$(call ensure-secret,$@,,password)
	@set -euo pipefail; \
	digest=$$($(KUBECTL) get secret $@ -o 'go-template={{index .data "password" | base64decode}}' | openssl dgst -sha256 -r | cut -d' ' -f1); \
	$(KUBECTL) patch secret $@ --type=merge -p "{\"stringData\":{\"password_sha256_hex\":\"$$digest\"}}"

migrate: sql-writer sql-reader sql-close
	$(KUBECTL) apply -k migrations -l local-resource=migrations
	$(call run-job,$(call render-job,migrations,writer-job) | $(KUBECTL) create -f - -o name,11m)
	$(call run-job,count=$$($(reader-count)) && $(call render-job,migrations,reader-job) | jq --argjson n "$$count" '.spec.completions = $$n | .spec.parallelism = $$n' | $(KUBECTL) create -f - -o name,11m)
	@set -euo pipefail; count=$$($(reader-count)); \
	for ((i=0; i<count; i++)); do \
		pod="chi-reader-local-0-$$i-0"; \
		uid=$$($(KUBECTL) get pod "$$pod" -o jsonpath='{.metadata.uid}'); \
		deadline=$$((SECONDS+120)); \
		until $(KUBECTL) exec "$$pod" -c clickhouse -- /usr/bin/clickhouse client --query \
			"SELECT throwIf(count() != 1 OR (SELECT count() FROM system.disks WHERE name = (SELECT arrayJoin(disks) FROM system.storage_policies WHERE policy_name = 'shared_storage') AND is_read_only AND NOT is_broken AND metadata_type = 'PlainRewritable') != 1, 'Reader requires a healthy read-only disk and a fresh writer heartbeat') FROM swmr.ready" >/dev/null; do \
			if (( SECONDS >= deadline )); then echo "$$pod did not see a fresh heartbeat" >&2; exit 1; fi; sleep 5; \
		done; \
		$(KUBECTL) patch pod "$$pod" --type=merge -p "{\"metadata\":{\"uid\":\"$$uid\",\"labels\":{\"swmr-serving\":\"yes\"}}}"; \
	done; \
	deadline=$$((SECONDS+90)); \
	until $(KUBECTL) get endpointslice -l kubernetes.io/service-name=clickhouse-reader -o json | \
		jq -e --argjson expected "$$count" '[.items[].endpoints[]? | select(.conditions.ready) | .targetRef.uid] | unique | length == $$expected' >/dev/null; do \
		if (( SECONDS >= deadline )); then echo "Reader Service did not admit $$count ready endpoints" >&2; exit 1; fi; sleep 2; \
	done
