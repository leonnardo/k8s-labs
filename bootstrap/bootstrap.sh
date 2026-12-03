#!/usr/bin/env bash
# Stage 1: Provider-agnostic cluster bootstrap.
#
# Reads a JSON array of cluster objects (matching Terraform/OpenTofu's
# `output "clusters"`) from stdin or from a file path given as $1, then for
# each cluster installs:
#   1. Cilium (CNI + kube-proxy replacement + L2 LoadBalancer IP pool)
#   2. Shared offline Root CA + per-cluster Istio `cacerts` Secret
#   3. Flux Operator + `cluster-vars` ConfigMap + `FluxInstance`
# Finally, if 2+ clusters are present, exchanges N-way Istio remote secrets.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CILIUM_VERSION="${CILIUM_VERSION:-1.20.5}"
FLUX_OPERATOR_VERSION="${FLUX_OPERATOR_VERSION:-0.64.0}"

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

for i in $(seq 0 $((COUNT - 1))); do
  c="$(jq -c ".[$i]" <<<"${CLUSTERS_JSON}")"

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

  KUBECTL=(kubectl)
  HELM=(helm)
  if [[ -n "${kubeconfig}" ]]; then
    KUBECTL+=(--kubeconfig "${kubeconfig}")
    HELM+=(--kubeconfig "${kubeconfig}")
  fi
  if [[ -n "${context}" ]]; then
    KUBECTL+=(--context "${context}")
    HELM+=(--kube-context "${context}")
  fi

  echo "==> Bootstrapping cluster '${name}' (profile=${profile}, lb_pool=${lb_pool}, sync=${sync_kind})"

  # 1. Cilium + provider overrides + LB IP pool
  cilium_helm_args=(--values "${REPO_ROOT}/apps/kube-system/cilium/app/values.yaml")
  if [[ -n "${cilium_values_file}" ]]; then
    resolved_cilium="${cilium_values_file}"
    [[ "${resolved_cilium}" != /* ]] && resolved_cilium="${REPO_ROOT}/${resolved_cilium}"
    cilium_helm_args+=(--values "${resolved_cilium}")
    "${KUBECTL[@]}" -n kube-system create configmap cilium-provider-values \
      --from-file=values.yaml="${resolved_cilium}" \
      --dry-run=client -o yaml | "${KUBECTL[@]}" apply --validate=false -f -
  fi

  if ! "${HELM[@]}" -n kube-system status cilium >/dev/null 2>&1; then
    "${HELM[@]}" install cilium oci://quay.io/cilium/charts/cilium \
      --version "${CILIUM_VERSION}" --namespace kube-system \
      "${cilium_helm_args[@]}" --disable-openapi-validation --wait
  fi
  "${KUBECTL[@]}" wait node --all --for=condition=Ready --timeout=3m
  "${KUBECTL[@]}" wait crd/ciliumloadbalancerippools.cilium.io \
    --for=condition=Established --timeout=2m
  sed "s|LB_POOL|${lb_pool}|" "${REPO_ROOT}/bootstrap/lb-pool.yaml" \
    | "${KUBECTL[@]}" apply --validate=false -f -

  # 2. Shared Root CA + per-cluster Istio cacerts Secret
  "${REPO_ROOT}/bootstrap/ca.sh" "${name}" "${context}" "${kubeconfig}"

  # 3. Flux Operator + cluster-vars + FluxInstance
  "${HELM[@]}" upgrade --install flux-operator \
    oci://ghcr.io/controlplaneio-fluxcd/charts/flux-operator \
    --version "${FLUX_OPERATOR_VERSION}" \
    --namespace flux-system --create-namespace --disable-openapi-validation --wait

  prom_url="http://kube-prometheus-stack-prometheus.observability:9090"
  prom_crds="true"
  if [[ "${profile}" == "peer" ]]; then
    prom_url="http://${primary_ingress_ip}:9090"
    prom_crds="false"
  fi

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

  insecure_patch=""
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
          kind: Kustomization
          name: flux-system
        patch: |
          - op: add
            path: /spec/postBuild
            value:
              substituteFrom:
                - kind: ConfigMap
                  name: cluster-vars
EOF

  "${KUBECTL[@]}" -n flux-system wait fluxinstance/flux --for=condition=Ready --timeout=5m
  "${KUBECTL[@]}" -n flux-system wait kustomization/flux-system --for=condition=Ready --timeout=2m
  "${KUBECTL[@]}" wait kustomization --all --all-namespaces --for=condition=Ready --timeout=15m
done

# 4. N-way Istio Ambient peering when 2+ clusters exist
if [[ "${COUNT}" -ge 2 ]]; then
  "${REPO_ROOT}/bootstrap/peer.sh" <<<"${CLUSTERS_JSON}"
fi
