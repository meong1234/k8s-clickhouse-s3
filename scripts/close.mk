.PHONY: close
close: export BUSINESS_DATE := $(BUSINESS_DATE)
close: export END_DATE := $(END_DATE)
close: export KNOWN_AT := $(KNOWN_AT)
close: export REASON := $(or $(REASON),Daily portfolio close)

# The fixed name serializes publication. Release it only after a terminal
# condition, using the UID returned by create to guard against Job replacement.
close:
	@test -n "$$BUSINESS_DATE" || { echo 'Usage: make close BUSINESS_DATE=YYYY-MM-DD' >&2; exit 2; }
	$(KUBECTL) apply -k close -l local-resource=close-sql
	@set -euo pipefail; \
	uid=$$($(KUBECTL) create --dry-run=client -k close -l local-resource=close-job -o yaml | \
		kubectl set env --local -f - BUSINESS_DATE="$$BUSINESS_DATE" END_DATE="$$END_DATE" KNOWN_AT="$$KNOWN_AT" REASON="$$REASON" -o yaml | \
		$(KUBECTL) create -f - -o jsonpath='{.metadata.uid}'); \
	job=job/portfolio-close; \
	$(KUBECTL) wait --for='jsonpath={.status.conditions}' "$$job" --timeout=11m; \
	terminal=$$($(KUBECTL) get "$$job" -o json | jq -er \
		'first(.status.conditions[] | select(.status == "True") | .type | select(. == "FailureTarget" or . == "Failed" or . == "Complete" or . == "SuccessCriteriaMet"))'); \
	case "$$terminal" in Failed|FailureTarget) terminal=Failed ;; *) terminal=Complete ;; esac; \
	$(KUBECTL) wait --for=condition="$$terminal" "$$job" --timeout=60s; \
	$(KUBECTL) logs "$$job"; \
	$(KUBECTL) patch "$$job" --type=merge -p "{\"metadata\":{\"uid\":\"$$uid\"},\"spec\":{\"ttlSecondsAfterFinished\":0}}" >/dev/null; \
	$(KUBECTL) wait --for=delete "$$job" --timeout=60s; \
	[[ "$$terminal" == Complete ]]
