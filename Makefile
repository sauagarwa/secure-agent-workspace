# OCE-only Secure Agent Workspace.
#
# For now `make install` applies the charts this branch has directly. When
# story OCE-2 brings in the Validated Patterns Makefile-common, `install`
# becomes the pattern install (Argo CD deploys the clustergroup in
# values-prod.yaml), and the checks below hook in around it the same way main
# does with `pattern-install: saw-init`.

KUBECTL ?= $(shell command -v oc 2>/dev/null || echo kubectl)
export KUBECTL

.DEFAULT_GOAL := help

.PHONY: help
help: ## Show the targets
	@grep -E '^[a-zA-Z0-9_-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  %-20s %s\n", $$1, $$2}'

.PHONY: install
install: kata-install ## Install everything this branch has so far (Kata)

# ---- Kata ----------------------------------------------------------------------
# charts/oce-kata creates the KataConfig (the pool's workers reboot one at a
# time) and the oce-kata RuntimeClass. Applied with helm template, not helm
# install: a Helm release would clash with Argo CD owning the same objects later.

.PHONY: kata-install
kata-install: kata-operator kata-preflight kata-apply kata-verify ## Install the OSC operator, check KVM, install Kata, wait for it

# Temporary: Argo CD installs the operator from values-prod.yaml once OCE-2 lands.
.PHONY: kata-operator
kata-operator: ## Install the OpenShift sandboxed containers operator and wait for it
	@if $(KUBECTL) get subscription sandboxed-containers-operator -n openshift-sandboxed-containers-operator >/dev/null 2>&1; then \
		echo "[kata] OSC operator already subscribed"; \
	else \
		$(KUBECTL) apply -f scripts/oce/osc-operator.yaml; \
	fi
	@echo "[kata] waiting for the OSC operator CSV"; \
	for i in $$(seq 60); do \
		phase=$$($(KUBECTL) get csv -n openshift-sandboxed-containers-operator -o json \
			| jq -r '[.items[] | select(.metadata.name | startswith("sandboxed-containers-operator"))][0].status.phase // ""'); \
		[ "$$phase" = Succeeded ] && { echo "[kata] OSC operator ready"; exit 0; }; \
		sleep 10; \
	done; \
	echo "[kata] ERROR: OSC operator CSV not Succeeded after 10 minutes" >&2; exit 1

.PHONY: kata-preflight
kata-preflight: ## OSC operator installed and KVM on every Kata-pool worker
	@scripts/oce/check-kata.sh preflight

.PHONY: kata-apply
kata-apply: ## Apply charts/oce-kata (reboots the Kata pool on first install)
	@helm template oce-kata charts/oce-kata | $(KUBECTL) apply -f -

.PHONY: kata-verify
kata-verify: ## Wait for the Kata rollout and check the oce-kata RuntimeClass
	@scripts/oce/check-kata.sh verify

# ---- Qualification -------------------------------------------------------------

.PHONY: qualify-gateway
qualify-gateway: ## Live check of the OpenShell gateway for OCE (docs/gateway-qualification.md)
	@RUNTIME_CLASS=$${RUNTIME_CLASS:-oce-kata} scripts/oce/qualify-gateway.sh
