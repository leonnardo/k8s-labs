# Provider-agnostic Kubernetes lab workflow:
#
#   Stage 0 (Infra):     make infra     PROVIDER=kind|incus|proxmox
#   Stage 1 (Bootstrap): make bootstrap PROVIDER=kind|incus|proxmox
#   Combined:            make up        (single cluster, default PROVIDER=kind)
#                        make up-multi  (multi-cluster, default CLUSTERS="mgmt-01 mgmt-02")
#   Iterate:             make sync      (push OCI on kind, reconcile all clusters)
#   Tear down:           make down      (destroy infra for PROVIDER)
PROVIDER      ?= kind
INFRA_DIR     := infra/$(PROVIDER)
TF            ?= $(shell command -v tofu 2>/dev/null || command -v terraform 2>/dev/null)

CLUSTER       ?= mgmt-01
CLUSTERS      ?= mgmt-01 mgmt-02
NETWORK       ?= k8s-labs
REGISTRY_PORT ?= 5050

ARTIFACT := oci://localhost:$(REGISTRY_PORT)/k8s-labs:latest

# Extra Terraform/OpenTofu vars (override on the CLI if needed).
TF_VARS ?=

.DEFAULT_GOAL := help

.PHONY: help
help: ## List the targets
	@awk -F ':.*## ' '/^[a-z-]+:.*## / {printf "  %-14s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

.PHONY: infra-init
infra-init: ## Initialize Terraform/OpenTofu for PROVIDER
	$(TF) -chdir=$(INFRA_DIR) init -input=false

.PHONY: infra
infra: infra-init ## Stage 0: Provision clusters for PROVIDER
	@if [ "$(PROVIDER)" = "kind" ]; then \
		clusters_json=$$(printf '%s\n' $(CLUSTER) | jq -R . | jq -sc .); \
		KIND_EXPERIMENTAL_DOCKER_NETWORK=$(NETWORK) \
			$(TF) -chdir=$(INFRA_DIR) apply -auto-approve \
			-var="clusters=$$clusters_json" \
			-var="network_name=$(NETWORK)" \
			-var="registry_port=$(REGISTRY_PORT)" \
			$(TF_VARS); \
	else \
		$(TF) -chdir=$(INFRA_DIR) apply -auto-approve $(TF_VARS); \
	fi

.PHONY: infra-multi
infra-multi: infra-init ## Stage 0: Provision N peer clusters (CLUSTERS) for PROVIDER
	@if [ "$(PROVIDER)" = "kind" ]; then \
		clusters_json=$$(printf '%s\n' $(CLUSTERS) | jq -R . | jq -sc .); \
		KIND_EXPERIMENTAL_DOCKER_NETWORK=$(NETWORK) \
			$(TF) -chdir=$(INFRA_DIR) apply -auto-approve \
			-var="clusters=$$clusters_json" \
			-var="network_name=$(NETWORK)" \
			-var="registry_port=$(REGISTRY_PORT)" \
			$(TF_VARS); \
	else \
		$(TF) -chdir=$(INFRA_DIR) apply -auto-approve $(TF_VARS); \
	fi

.PHONY: bootstrap
bootstrap: ## Stage 1: Bootstrap Cilium, CA, Flux and peering from Stage 0 outputs
	$(TF) -chdir=$(INFRA_DIR) output -json clusters | ./bootstrap/bootstrap.sh

.PHONY: validate
validate: ## Validate manifests (kustomize + flux envsubst + kubeconform), Helmfile, shell scripts, and Terraform fmt
	./scripts/validate.sh
	helmfile -f bootstrap/helmfile/apps.yaml list >/dev/null
	shellcheck bootstrap/*.sh scripts/*.sh
	$(TF) fmt -check -diff -recursive infra

.PHONY: up
up: ## Provision and bootstrap a single cluster (PROVIDER=kind by default)
	@$(MAKE) --no-print-directory infra PROVIDER=$(PROVIDER) CLUSTER=$(CLUSTER)
	@if [ "$(PROVIDER)" = "kind" ]; then $(MAKE) --no-print-directory push; fi
	@$(MAKE) --no-print-directory bootstrap PROVIDER=$(PROVIDER)

.PHONY: up-multi
up-multi: ## Provision and bootstrap N peered clusters (CLUSTERS, PROVIDER=kind by default)
	@$(MAKE) --no-print-directory infra-multi PROVIDER=$(PROVIDER) CLUSTERS="$(CLUSTERS)"
	@if [ "$(PROVIDER)" = "kind" ]; then $(MAKE) --no-print-directory push; fi
	@$(MAKE) --no-print-directory bootstrap PROVIDER=$(PROVIDER)

.PHONY: peer
peer: ## Exchange Istio remote secrets N-way between all clusters in PROVIDER
	$(TF) -chdir=$(INFRA_DIR) output -json clusters | ./bootstrap/peer.sh

# Flux tracks the artifact digest, so uncommitted changes are picked up too;
# --revision only records which commit the working tree was based on.
# --reproducible keeps the digest stable while the manifests and HEAD are
# unchanged. Only ./apps and ./clusters go into the artifact.
.PHONY: push
push: ## Push ./apps and ./clusters as an OCI artifact to the local Zot registry
	flux push artifact $(ARTIFACT) \
		--path=. \
		--ignore-paths="/*,!/apps/,!/clusters/" \
		--source="$$(git config --get remote.origin.url)" \
		--revision="$$(git branch --show-current)@sha1:$$(git rev-parse HEAD)" \
		--reproducible \
		--insecure-registry

.PHONY: sync
sync: ## Push (on kind) and reconcile Flux across every cluster in PROVIDER
	@if [ "$(PROVIDER)" = "kind" ]; then $(MAKE) --no-print-directory push; fi
	@clusters=$$($(TF) -chdir=$(INFRA_DIR) output -json clusters 2>/dev/null || echo '[]'); \
	count=$$(jq 'length' <<<"$$clusters"); \
	for i in $$(seq 0 $$((count - 1))); do \
		name=$$(jq -r ".[$$i].name" <<<"$$clusters"); \
		ctx=$$(jq -r ".[$$i].context // \"\"" <<<"$$clusters"); \
		kc=$$(jq -r ".[$$i].kubeconfig // \"\"" <<<"$$clusters"); \
		args=(); \
		[ -n "$$kc" ] && args+=(--kubeconfig "$$kc"); \
		[ -n "$$ctx" ] && args+=(--context "$$ctx"); \
		echo "==> Reconciling $$name"; \
		flux "$${args[@]}" reconcile kustomization flux-system --with-source; \
	done

.PHONY: down
down: ## Destroy Stage 0 infrastructure for PROVIDER
	@if [ "$(PROVIDER)" = "kind" ]; then \
		KIND_EXPERIMENTAL_DOCKER_NETWORK=$(NETWORK) \
			$(TF) -chdir=$(INFRA_DIR) destroy -auto-approve $(TF_VARS); \
	else \
		$(TF) -chdir=$(INFRA_DIR) destroy -auto-approve $(TF_VARS); \
	fi
