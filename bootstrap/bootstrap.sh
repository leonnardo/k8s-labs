#!/usr/bin/env bash
# Stage 1: Provider-agnostic cluster bootstrap.
#
# Reads a JSON array of cluster objects (matching Terraform/OpenTofu's
# `output "clusters"`) from stdin or from a file path given as $1, then
# bootstraps all clusters in parallel:
#   1. Cilium (CNI + kube-proxy replacement + L2 LoadBalancer IP pool)
#   2. Shared offline Root CA + per-cluster Istio `cacerts` Secret
#   3. Flux Operator + `cluster-vars` ConfigMap + `FluxInstance`
# Finally, if 2+ clusters are present, exchanges N-way Istio remote secrets.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ $# -ge 1 ]]; then
  CLUSTERS_JSON="$(cat "$1")"
else
  CLUSTERS_JSON="$(cat)"
fi

COUNT="$(jq 'length' <<<"${CLUSTERS_JSON}")"
if [[ "${COUNT}" -eq 0 ]]; then
  echo "No clusters found in input JSON." >&2
  exit 1
fi

bootstrap_cluster() {
  local c="$1"

  local name profile network_name context kubeconfig lb_pool peer_lb_cidr
  local primary_ingress_ip ingress_domain storage_class cilium_values_file
  local sync_kind sync_url sync_ref sync_insecure

  name="$(jq -r '.name' <<<"${c}")"
  profile="$(jq -r '.profile // "primary"' <<<"${c}")"
  network_name="$(jq -r '.network_name // .name' <<<"${c}")"
  context="$(jq -r '.context // ""' <<<"${c}")"
  kubeconfig="$(jq -r '.kubeconfig // ""' <<<"${c}")"
  lb_pool="$(jq -r '.lb_pool' <<<"${c}")"
  peer_lb_cidr="$(jq -r '.peer_lb_cidr // "172.30.0.128/25"' <<<"${c}")"
  primary_ingress_ip="$(jq -r '.primary_ingress_ip' <<<"${c}")"
  ingress_domain="$(jq -r '.ingress_domain // "localhost"' <<<"${c}")"
  storage_class="$(jq -r '.storage_class // "local-path"' <<<"${c}")"
  cilium_values_file="$(jq -r '.cilium_values_file // ""' <<<"${c}")"
  sync_kind="$(jq -r '.sync.kind // "OCIRepository"' <<<"${c}")"
  sync_url="$(jq -r '.sync.url' <<<"${c}")"
  sync_ref="$(jq -r '.sync.ref // "latest"' <<<"${c}")"
  if [[ "${sync_kind}" == "GitRepository" && "${sync_ref}" != refs/* ]]; then
    sync_ref="refs/heads/${sync_ref}"
  fi
  sync_insecure="$(jq -r '.sync.insecure // false' <<<"${c}")"

  local KUBECTL=(kubectl)
  local HELM=(helm)
  local HELMFILE=(helmfile -f "${REPO_ROOT}/bootstrap/helmfile/apps.yaml")
  _HELM_CACHE_DIR="$(mktemp -d)"
  trap 'rm -rf "${_HELM_CACHE_DIR:-}"' EXIT
  local helmfile_env=(
    "HELMFILE_CACHE_HOME=${_HELM_CACHE_DIR}/helmfile"
    "HELM_CACHE_HOME=${_HELM_CACHE_DIR}/helm"
  )
  if [[ -n "${kubeconfig}" ]]; then
    KUBECTL+=(--kubeconfig "${kubeconfig}")
    HELM+=(--kubeconfig "${kubeconfig}")
    helmfile_env+=("KUBECONFIG=${kubeconfig}")
  fi
  if [[ -n "${context}" ]]; then
    KUBECTL+=(--context "${context}")
    HELM+=(--kube-context "${context}")
    HELMFILE+=(--kube-context "${context}")
  fi

  echo "[${name}] Bootstrapping (profile=${profile}, lb_pool=${lb_pool}, sync=${sync_kind})"

  # Talos Stage 0 returns as soon as etcd bootstrap RPC succeeds; wait for kube-apiserver.
  local api_ready=false
  for _ in {1..60}; do
    if "${KUBECTL[@]}" get --raw=/readyz >/dev/null 2>&1; then
      api_ready=true
      break
    fi
    sleep 2
  done
  if [[ "${api_ready}" != "true" ]]; then
    echo "[${name}] Timed out waiting for Kubernetes API" >&2
    return 1
  fi

  local prom_url="http://kube-prometheus-stack-prometheus.observability:9090"
  local prom_crds="true"
  if [[ "${profile}" == "peer" ]]; then
    prom_url="http://${primary_ingress_ip}:9090"
    prom_crds="false"
  fi

  # Sub-lane 1A: Mint Istio cacerts + create flux-system/cluster-vars in parallel with Cilium.
  # Both only require the Kubernetes API server.
  (
    "${REPO_ROOT}/bootstrap/ca.sh" "${name}" "${context}" "${kubeconfig}"
    "${KUBECTL[@]}" create namespace flux-system --dry-run=client -o yaml \
      | "${KUBECTL[@]}" apply --validate=false -f -
    "${KUBECTL[@]}" -n flux-system create configmap cluster-vars \
      --from-literal=CLUSTER_NAME="${name}" \
      --from-literal=NETWORK_NAME="${network_name}" \
      --from-literal=PRIMARY_INGRESS_IP="${primary_ingress_ip}" \
      --from-literal=PROMETHEUS_URL="${prom_url}" \
      --from-literal=ENABLE_PROMETHEUS_CRDS="${prom_crds}" \
      --from-literal=INGRESS_DOMAIN="${ingress_domain}" \
      --from-literal=PEER_LB_CIDR="${peer_lb_cidr}" \
      --from-literal=STORAGE_CLASS="${storage_class}" \
      --from-literal=FLUX_SOURCE_KIND="${sync_kind}" \
      --dry-run=client -o yaml | "${KUBECTL[@]}" apply --validate=false -f -
  ) &
  local prep_pid="$!"

  # Sub-lane 1B: Cilium + provider overrides (non-blocking Helmfile wait) + Node Ready.
  local resolved_cilium=""
  if [[ -n "${cilium_values_file}" ]]; then
    resolved_cilium="${cilium_values_file}"
    if [[ "${resolved_cilium}" != /* ]]; then
      resolved_cilium="${REPO_ROOT}/${resolved_cilium}"
    fi
    "${KUBECTL[@]}" -n kube-system create configmap cilium-provider-values \
      --from-file=values.yaml="${resolved_cilium}" \
      --dry-run=client -o yaml | "${KUBECTL[@]}" apply --validate=false -f -
  fi

  if ! "${HELM[@]}" -n kube-system status cilium >/dev/null 2>&1; then
    env "${helmfile_env[@]}" \
      CILIUM_PROVIDER_VALUES_FILE="${resolved_cilium}" \
      "${HELMFILE[@]}" -l name=cilium sync
  fi

  # With wait: false on Cilium, kubelet may not have registered the Node yet.
  local node_registered=false
  for _ in {1..60}; do
    if [[ -n "$("${KUBECTL[@]}" get nodes -o name 2>/dev/null || true)" ]]; then
      node_registered=true
      break
    fi
    sleep 1
  done
  if [[ "${node_registered}" != "true" ]]; then
    echo "[${name}] Timed out waiting for Node registration" >&2
    return 1
  fi
  "${KUBECTL[@]}" wait node --all --for=condition=Ready --timeout=3m

  # Sub-lane 2A: Wait for Cilium LB pool CRD and apply pool in parallel with Flux Operator.
  (
    "${KUBECTL[@]}" wait crd/ciliumloadbalancerippools.cilium.io \
      --for=condition=Established --timeout=2m
    sed "s|LB_POOL|${lb_pool}|" "${REPO_ROOT}/bootstrap/lb-pool.yaml" \
      | "${KUBECTL[@]}" apply --validate=false -f -
  ) &
  local lb_pid="$!"

  # Sub-lane 2B: Ensure prep succeeded, then install Flux Operator.
  wait "${prep_pid}"
  if ! "${HELM[@]}" -n flux-system status flux-operator >/dev/null 2>&1; then
    env "${helmfile_env[@]}" \
      "${HELMFILE[@]}" -l name=flux-operator sync --skip-needs
  fi

  wait "${lb_pid}"

  local insecure_patch=""
  if [[ "${sync_kind}" == "OCIRepository" && "${sync_insecure}" == "true" ]]; then
    insecure_patch=$(cat <<'PATCH'
      - target:
          kind: OCIRepository
        patch: |
          - op: add
            path: /spec/insecure
            value: true
PATCH
)
  fi

  cat <<EOF | "${KUBECTL[@]}" apply --validate=false -f -
apiVersion: fluxcd.controlplane.io/v1
kind: FluxInstance
metadata:
  name: flux
  namespace: flux-system
spec:
  distribution:
    version: "2.10.x"
    registry: ghcr.io/fluxcd
  components:
    - source-controller
    - kustomize-controller
    - helm-controller
    - notification-controller
  sync:
    kind: ${sync_kind}
    url: ${sync_url}
    ref: ${sync_ref}
    path: ./clusters/${profile}
  kustomize:
    patches:
${insecure_patch}
      - target:
          group: kustomize.toolkit.fluxcd.io
          kind: Kustomization
          name: flux-system
        patch: |
          - op: add
            path: /spec/deletionPolicy
            value: WaitForTermination
          - op: add
            path: /spec/postBuild
            value:
              substituteFrom:
                - kind: ConfigMap
                  name: cluster-vars
          - op: add
            path: /spec/patches
            value:
              - target:
                  group: kustomize.toolkit.fluxcd.io
                  kind: Kustomization
                patch: |
                  - op: add
                    path: /spec/deletionPolicy
                    value: WaitForTermination
                  - op: add
                    path: /spec/retryInterval
                    value: 15s
                  - op: add
                    path: /spec/patches/0
                    value:
                      target:
                        group: helm.toolkit.fluxcd.io
                        kind: HelmRelease
                      patch: |
                        apiVersion: helm.toolkit.fluxcd.io/v2
                        kind: HelmRelease
                        metadata:
                          name: _
                        spec:
                          install:
                            crds: CreateReplace
                            strategy:
                              name: RetryOnFailure
                          rollback:
                            cleanupOnFail: true
                          upgrade:
                            cleanupOnFail: true
                            crds: CreateReplace
                            remediation:
                              retries: 2
      - target:
          kind: Deployment
          name: source-controller
        patch: |
          - op: add
            path: /spec/template/spec/containers/0/args/-
            value: --concurrent=10
          - op: add
            path: /spec/template/spec/containers/0/args/-
            value: --requeue-dependency=5s
      - target:
          kind: Deployment
          name: kustomize-controller
        patch: |
          - op: replace
            path: /spec/template/spec/volumes/0
            value:
              name: temp
              emptyDir:
                medium: Memory
          - op: add
            path: /spec/template/spec/containers/0/args/-
            value: --concurrent=16
          - op: add
            path: /spec/template/spec/containers/0/args/-
            value: --concurrent-ssa=8
          - op: add
            path: /spec/template/spec/containers/0/args/-
            value: --requeue-dependency=5s
      - target:
          kind: Deployment
          name: helm-controller
        patch: |
          - op: add
            path: /spec/template/spec/containers/0/args/-
            value: --feature-gates=OOMWatch=true
          - op: add
            path: /spec/template/spec/containers/0/args/-
            value: --oom-watch-memory-threshold=95
          - op: add
            path: /spec/template/spec/containers/0/args/-
            value: --oom-watch-interval=500ms
          - op: add
            path: /spec/template/spec/containers/0/args/-
            value: --concurrent=12
          - op: add
            path: /spec/template/spec/containers/0/args/-
            value: --requeue-dependency=5s
EOF

  "${KUBECTL[@]}" -n flux-system wait fluxinstance/flux --for=condition=Ready --timeout=5m
  "${KUBECTL[@]}" -n flux-system wait kustomization/flux-system --for=condition=Ready --timeout=2m
  "${KUBECTL[@]}" wait kustomization --all --all-namespaces --for=condition=Ready --timeout=15m
  echo "[${name}] Ready!"
}

# Pre-create the shared Root CA once sequentially before fanning out so parallel
# workers never race on root-cert.pem creation.
CA_DIR="${CA_DIR:-${HOME}/.local/share/k8s-labs-ca}"
mkdir -p "${CA_DIR}"
if [[ ! -f "${CA_DIR}/root-cert.pem" || ! -f "${CA_DIR}/root-key.pem" ]]; then
  openssl genrsa -out "${CA_DIR}/root-key.pem" 4096 2>/dev/null
  openssl req -new -x509 -sha256 -days 3650 \
    -key "${CA_DIR}/root-key.pem" \
    -out "${CA_DIR}/root-cert.pem" \
    -subj "/O=k8s-labs/CN=k8s-labs Root CA" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign"
fi

pids=()
for ((i = 0; i < COUNT; i++)); do
  c="$(jq -c --argjson i "${i}" '.[$i]' <<<"${CLUSTERS_JSON}")"
  bootstrap_cluster "${c}" &
  pids+=("$!")
done

failed=0
for pid in "${pids[@]}"; do
  if ! wait "${pid}"; then
    failed=1
  fi
done
if [[ "${failed}" -ne 0 ]]; then
  echo "One or more clusters failed to bootstrap." >&2
  exit 1
fi

# 4. N-way Istio Ambient peering when 2+ clusters exist
if [[ "${COUNT}" -ge 2 ]]; then
  "${REPO_ROOT}/bootstrap/peer.sh" <<<"${CLUSTERS_JSON}"
fi
