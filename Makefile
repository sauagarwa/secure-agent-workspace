# OCE-only Secure Agent Workspace.
#
# Two install paths over the same charts; use one per cluster:
#   GitOps: ./pattern.sh make install   Argo CD installs values-prod.yaml
#   Manual: make kata-deploy ...        applies the charts directly, no Argo CD
#
# Makefile-common, pattern.sh and ansible.cfg are Validated Patterns framework
# files, copied unchanged from main. OCE-specific steps go here.

include Makefile-common

KUBECTL ?= $(shell command -v oc 2>/dev/null || echo kubectl)

# GitOps path: check the nodes before Argo CD reboots any of them. After the
# install, `make kata-verify` waits for the Kata rollout.
install: kata-preflight

# Bootstrap stock GitOps before the framework selects its Argo CD namespace
# (ansible/playbooks/saw-gitops-bootstrap.yaml, from main).
.PHONY: prepare-gitops
prepare-gitops:
	@$(ANSIBLE_RUN) ansible/playbooks/saw-gitops-bootstrap.yaml

install operator-deploy: prepare-gitops

##@ Kata

.PHONY: kata-preflight
kata-preflight: ## Check KVM on every Kata-pool worker (before installing)
	@scripts/oce/check-kata.sh preflight

.PHONY: kata-verify
kata-verify: ## Wait for the Kata rollout and check the oce-kata RuntimeClass
	@scripts/oce/check-kata.sh verify

# Manual path. The GitOps path gets the operator and chart from values-prod.yaml.
.PHONY: kata-deploy
kata-deploy: kata-preflight ## Manual path: install the OSC operator and charts/oce-kata, then verify
	@$(KUBECTL) apply -f scripts/oce/osc-operator.yaml
	@echo "[kata] waiting for the OSC operator CSV"; \
	for i in $$(seq 60); do \
		phase=$$($(KUBECTL) get csv -n openshift-sandboxed-containers-operator -o json \
			| jq -r '[.items[] | select(.metadata.name | startswith("sandboxed-containers-operator"))][0].status.phase // ""'); \
		[ "$$phase" = Succeeded ] && break; \
		[ $$i = 60 ] && { echo "[kata] ERROR: OSC operator CSV not Succeeded after 10 minutes" >&2; exit 1; }; \
		sleep 10; \
	done
	@helm template oce-kata charts/oce-kata | $(KUBECTL) apply -f -
	@scripts/oce/check-kata.sh verify

##@ Qualification

.PHONY: qualify-gateway
qualify-gateway: ## Live check of the pinned OpenShell gateway (docs/gateway-qualification.md)
	@RUNTIME_CLASS=$${RUNTIME_CLASS:-oce-kata} scripts/oce/qualify-gateway.sh

