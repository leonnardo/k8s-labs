# Single-cluster default (`make up`) runs one primary cluster (`mgmt-01`).
# Multi-cluster (`make up-multi`) brings up N autonomous peer management
# clusters on the same Docker network, all pulling from one shared Zot OCI
# registry & image cache, with auto-derived non-overlapping Cilium L2
# LoadBalancer pools:
#
#   make up-multi                                 # mgmt-01 + mgmt-02
#   make up-multi CLUSTERS="mgmt-01 mgmt-02 mgmt-03" # 3 peer management clusters
#   make sync                                     # push once, reconcile all running clusters
#   make down-multi                               # delete all clusters in CLUSTERS
CLUSTER       := mgmt-01
CLUSTERS      ?= mgmt-01 mgmt-02
# Profile under ./clusters/ used by this cluster (`k8s-labs` for primary with
# full observability, `peer` for additional autonomous peer clusters).
CLUSTER_PATH  ?= k8s-labs
# Network name used by Istio Ambient multi-network routing.
NETWORK_NAME  ?= $(CLUSTER)
# Host port of the ingress Gateway (8080 for primary, 8081+ for peers).
HTTP_PORT     := 8080
# Host port of the shared OCI registry container. 5050 because macOS AirPlay
# Receiver holds 5000.
REGISTRY_PORT := 5050
REGISTRY_NAME := k8s-labs-registry
ZOT_IMAGE     := ghcr.io/project-zot/zot:latest

# Docker network that the nodes of every lab cluster and the shared OCI
# registry attach to. Its subnet is fixed so LoadBalancer pools never collide
# with node IPs: Docker hands out NODE_RANGE (172.30.0.0/25), leaving
# 172.30.0.128/25 for up to 16 non-overlapping /29 Cilium LB pools.
NETWORK      := k8s-labs
SUBNET       := 172.30.0.0/24
NODE_RANGE   := 172.30.0.0/25
SUBNET_IPV6  := fd00:172:30::/64
# Default LB pool for the primary cluster. Peer clusters in `up-multi` receive
# auto-derived /29 pools starting at 172.30.0.128/29.
LB_POOL      := 172.30.0.240/29
# First LoadBalancer IP of the primary cluster's ingress Gateway, where peer
# clusters ship metrics (9090), logs (3100), and traces (4318).
PRIMARY_INGRESS_IP ?= 172.30.0.240

FLUX_OPERATOR_VERSION := 0.64.0
# Keep in step with the tag in apps/kube-system/cilium/app/release.yaml.
CILIUM_VERSION        := 1.20.5

# The repository name matches sync.url in bootstrap/flux-instance.yaml.
ARTIFACT := oci://localhost:$(REGISTRY_PORT)/k8s-labs:latest

# Host directory mounted into the node (bootstrap/kind.yaml). PersistentVolumes
# live here, so their data survives `make down`.
DATA_DIR := $(HOME)/.local/share/$(CLUSTER)

# Every command names the kind context explicitly, so the lab never touches
# whatever cluster the current kubeconfig context points at.
CONTEXT := kind-$(CLUSTER)
KUBECTL := kubectl --context $(CONTEXT)
HELM    := helm --kube-context $(CONTEXT)
FLUX    := flux --context $(CONTEXT)

.DEFAULT_GOAL := help

.PHONY: help
help: ## List the targets
	@awk -F ':.*## ' '/^[a-z-]+:.*## / {printf "  %-14s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

.PHONY: up
up: network registry cluster cilium ca push flux ## Create a single primary cluster and bootstrap Flux

.PHONY: up-multi
up-multi: network registry push ## Create N peer management clusters (CLUSTERS), wire Flux, Istio Ambient & peering
	@idx=0; \
	for c in $(CLUSTERS); do \
		if [ $$idx -eq 0 ]; then \
			path="k8s-labs"; \
			port=8080; \
			pool="$(LB_POOL)"; \
		else \
			path="peer"; \
			port=$$((8080 + idx)); \
			octet=$$((128 + (idx - 1) * 8)); \
			pool="172.30.0.$${octet}/29"; \
		fi; \
		echo "==> Bootstrapping peer cluster '$$c' (profile=$$path, port=$$port, lb_pool=$$pool)"; \
		$(MAKE) --no-print-directory cluster cilium ca flux \
			CLUSTER=$$c CLUSTER_PATH=$$path NETWORK_NAME=$$c \
			HTTP_PORT=$$port LB_POOL=$$pool PRIMARY_INGRESS_IP=$(PRIMARY_INGRESS_IP); \
		idx=$$((idx + 1)); \
	done
	@$(MAKE) --no-print-directory peer CLUSTERS="$(CLUSTERS)"

.PHONY: peer
peer: ## Exchange Istio remote secrets N-way between all clusters in CLUSTERS
	./bootstrap/peer.sh $(CLUSTERS)

.PHONY: sync
sync: push ## Push ./apps and ./clusters once and reconcile every running lab cluster
	@for c in $(CLUSTERS); do \
		if kind get clusters 2>/dev/null | grep -qx "$$c"; then \
			echo "==> Reconciling $$c"; \
			flux --context "kind-$$c" reconcile kustomization flux-system --with-source; \
		fi; \
	done

.PHONY: down
down: ## Delete the single cluster named by CLUSTER
	kind delete cluster --name $(CLUSTER)

.PHONY: down-multi
down-multi: ## Delete every cluster in CLUSTERS
	@for c in $(CLUSTERS); do \
		kind delete cluster --name "$$c" 2>/dev/null || true; \
	done

.PHONY: down-registry
down-registry: ## Stop and remove the shared OCI registry container
	docker rm -f $(REGISTRY_NAME) 2>/dev/null || true

.PHONY: network
network:
	@docker network inspect $(NETWORK) >/dev/null 2>&1 \
		|| docker network create $(NETWORK) \
			--subnet $(SUBNET) --ip-range $(NODE_RANGE) \
			--ipv6 --subnet $(SUBNET_IPV6) \
			--opt com.docker.network.bridge.enable_ip_masquerade=true

.PHONY: registry
registry: network
	@if docker container inspect $(REGISTRY_NAME) >/dev/null 2>&1; then \
		if [ "$$(docker container inspect -f '{{.Config.Image}}' $(REGISTRY_NAME))" != "$(ZOT_IMAGE)" ]; then \
			docker rm -f $(REGISTRY_NAME); \
		fi; \
	fi
	@if ! docker container inspect $(REGISTRY_NAME) >/dev/null 2>&1; then \
		docker run -d --restart=always \
			--name $(REGISTRY_NAME) \
			--network $(NETWORK) \
			-p 127.0.0.1:$(REGISTRY_PORT):5000 \
			-v $(CURDIR)/bootstrap/zot-config.json:/etc/zot/config.json:ro \
			-v $(REGISTRY_NAME)-zot:/var/lib/registry \
			$(ZOT_IMAGE); \
	elif [ "$$(docker container inspect -f '{{.State.Running}}' $(REGISTRY_NAME))" != "true" ]; then \
		docker start $(REGISTRY_NAME); \
	fi

.PHONY: cluster
cluster: network
	@mkdir -p $(DATA_DIR)/prometheus $(DATA_DIR)/loki $(DATA_DIR)/tempo
	@kind get clusters 2>/dev/null | grep -qx $(CLUSTER) \
		|| sed -e 's|DATA_DIR|$(DATA_DIR)|' \
			-e 's|HTTP_PORT|$(HTTP_PORT)|' \
			-e 's|CERTS_DIR|$(CURDIR)/bootstrap/certs.d|' bootstrap/kind.yaml \
		| KIND_EXPERIMENTAL_DOCKER_NETWORK=$(NETWORK) \
			kind create cluster --name $(CLUSTER) --config -

# The cluster is created with no CNI, so nothing runs until Cilium is in, Flux
# included. Flux takes the release over afterwards (apps/kube-system/cilium)
# and reads the same values file, so this only runs when there is no release.
.PHONY: cilium
cilium:
	@$(HELM) -n kube-system status cilium >/dev/null 2>&1 \
		|| $(HELM) install cilium oci://quay.io/cilium/charts/cilium \
			--version $(CILIUM_VERSION) --namespace kube-system \
			--values apps/kube-system/cilium/app/values.yaml --wait
	$(KUBECTL) wait node --all --for=condition=Ready --timeout=2m
	$(KUBECTL) wait crd/ciliumloadbalancerippools.cilium.io \
		--for=condition=Established --timeout=2m
	sed 's|LB_POOL|$(LB_POOL)|' bootstrap/lb-pool.yaml | $(KUBECTL) apply -f -

.PHONY: ca
ca: ## Bootstrap shared Root CA and per-cluster Istio cacerts Secret
	./bootstrap/ca.sh $(CLUSTER)

# Flux tracks the artifact digest, so uncommitted changes are picked up too;
# --revision only records which commit the working tree was based on.
# --reproducible keeps the digest stable while the manifests and HEAD are
# unchanged. Only ./apps and ./clusters go into the artifact.
.PHONY: push
push: registry
	flux push artifact $(ARTIFACT) \
		--path=. \
		--ignore-paths="/*,!/apps/,!/clusters/" \
		--source="$$(git config --get remote.origin.url)" \
		--revision="$$(git branch --show-current)@sha1:$$(git rev-parse HEAD)" \
		--reproducible \
		--insecure-registry

.PHONY: flux
flux:
	$(HELM) upgrade --install flux-operator \
		oci://ghcr.io/controlplaneio-fluxcd/charts/flux-operator \
		--version $(FLUX_OPERATOR_VERSION) \
		--namespace flux-system --create-namespace --wait
	@prom_url="http://kube-prometheus-stack-prometheus.observability:9090"; \
	prom_crds="true"; \
	if [ "$(CLUSTER_PATH)" = "peer" ]; then \
		prom_url="http://$(PRIMARY_INGRESS_IP):9090"; \
		prom_crds="false"; \
	fi; \
	$(KUBECTL) -n flux-system create configmap cluster-vars \
		--from-literal=CLUSTER_NAME=$(CLUSTER) \
		--from-literal=NETWORK_NAME=$(NETWORK_NAME) \
		--from-literal=PRIMARY_INGRESS_IP=$(PRIMARY_INGRESS_IP) \
		--from-literal=PROMETHEUS_URL="$$prom_url" \
		--from-literal=ENABLE_PROMETHEUS_CRDS="$$prom_crds" \
		--dry-run=client -o yaml | $(KUBECTL) apply -f -
	sed -e 's|REGISTRY_HOST|$(REGISTRY_NAME)|' \
		-e 's|CLUSTER_PATH|$(CLUSTER_PATH)|' \
		bootstrap/flux-instance.yaml | $(KUBECTL) apply -f -
	$(KUBECTL) -n flux-system wait fluxinstance/flux --for=condition=Ready --timeout=5m
	$(KUBECTL) -n flux-system wait kustomization/flux-system --for=condition=Ready --timeout=2m
	$(KUBECTL) wait kustomization --all --all-namespaces --for=condition=Ready --timeout=15m
