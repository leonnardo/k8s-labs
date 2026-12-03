#!/usr/bin/env bash
# Wire N-way Istio remote secrets between peer clusters using pure kubectl (no
# istioctl required). Reads either a JSON cluster array from stdin (matching
# Terraform's `output "clusters"`) or legacy kind cluster names as arguments.
set -euo pipefail

if [[ $# -eq 0 ]]; then
  CLUSTERS_JSON="$(cat)"
elif [[ "$1" == "--json" && $# -eq 2 ]]; then
  CLUSTERS_JSON="$(cat "$2")"
else
  # Backward-compatible kind invocation: peer.sh mgmt-01 mgmt-02 ...
  CLUSTERS_JSON="$(printf '%s\n' "$@" | jq -R . | jq -s 'map({
    name: .,
    context: ("kind-" + .),
    kubeconfig: "",
    api_server: ("https://" + . + "-control-plane:6443")
  })')"
fi

COUNT="$(jq 'length' <<<"${CLUSTERS_JSON}")"
if [[ "${COUNT}" -lt 2 ]]; then
  echo "Skipping Istio peering (need at least 2 clusters, got ${COUNT})."
  exit 0
fi

kctl() {
  local ctx="$1" kc="$2"
  shift 2
  local args=()
  if [[ -n "${kc}" ]]; then
    args+=(--kubeconfig "${kc}")
  fi
  if [[ -n "${ctx}" ]]; then
    args+=(--context "${ctx}")
  fi
  kubectl "${args[@]}" "$@"
}

ensure_reader_token() {
  local ctx="$1" kc="$2"

  kctl "${ctx}" "${kc}" -n istio-system wait sa/istio-reader-service-account --for=create --timeout=2m >/dev/null 2>&1 || true

  cat <<'EOF' | kctl "${ctx}" "${kc}" apply --validate=false -f -
apiVersion: v1
kind: Secret
metadata:
  name: istio-reader-token
  namespace: istio-system
  annotations:
    kubernetes.io/service-account.name: istio-reader-service-account
type: kubernetes.io/service-account-token
EOF

  for _ in {1..30}; do
    local token
    token="$(kctl "${ctx}" "${kc}" -n istio-system get secret istio-reader-token -o jsonpath='{.data.token}' 2>/dev/null || true)"
    if [[ -n "${token}" ]]; then
      return 0
    fi
    sleep 1
  done
  echo "Timed out waiting for istio-reader-token in context '${ctx}'" >&2
  return 1
}

# Ensure every cluster has a token Secret for istio-reader-service-account in parallel.
token_pids=()
for ((i = 0; i < COUNT; i++)); do
  ctx="$(jq -r --argjson i "${i}" '.[$i].context // ""' <<<"${CLUSTERS_JSON}")"
  kc="$(jq -r --argjson i "${i}" '.[$i].kubeconfig // ""' <<<"${CLUSTERS_JSON}")"
  ensure_reader_token "${ctx}" "${kc}" &
  token_pids+=("$!")
done

failed=0
for pid in "${token_pids[@]}"; do
  if ! wait "${pid}"; then
    failed=1
  fi
done
if [[ "${failed}" -ne 0 ]]; then
  exit 1
fi

# Exchange remote kubeconfig secrets between every pair of distinct clusters in parallel.
peer_pids=()
for ((i = 0; i < COUNT; i++)); do
  src="$(jq -r --argjson i "${i}" '.[$i].name' <<<"${CLUSTERS_JSON}")"
  src_ctx="$(jq -r --argjson i "${i}" '.[$i].context // ""' <<<"${CLUSTERS_JSON}")"
  src_kc="$(jq -r --argjson i "${i}" '.[$i].kubeconfig // ""' <<<"${CLUSTERS_JSON}")"
  server="$(jq -r --argjson i "${i}" '.[$i].api_server' <<<"${CLUSTERS_JSON}")"

  ca_data="$(kctl "${src_ctx}" "${src_kc}" -n istio-system get secret istio-reader-token -o jsonpath='{.data.ca\.crt}')"
  token="$(kctl "${src_ctx}" "${src_kc}" -n istio-system get secret istio-reader-token -o jsonpath='{.data.token}' | base64 -d)"

  kubeconfig=$(cat <<EOF
apiVersion: v1
kind: Config
clusters:
- name: ${src}
  cluster:
    certificate-authority-data: ${ca_data}
    server: ${server}
contexts:
- name: ${src}
  context:
    cluster: ${src}
    user: ${src}
current-context: ${src}
users:
- name: ${src}
  user:
    token: ${token}
EOF
)

  for ((j = 0; j < COUNT; j++)); do
    if [[ "${i}" -eq "${j}" ]]; then
      continue
    fi
    dst="$(jq -r --argjson j "${j}" '.[$j].name' <<<"${CLUSTERS_JSON}")"
    dst_ctx="$(jq -r --argjson j "${j}" '.[$j].context // ""' <<<"${CLUSTERS_JSON}")"
    dst_kc="$(jq -r --argjson j "${j}" '.[$j].kubeconfig // ""' <<<"${CLUSTERS_JSON}")"

    (
      echo "Peering ${dst} -> ${src} (${server})"
      kctl "${dst_ctx}" "${dst_kc}" -n istio-system create secret generic "istio-remote-secret-${src}" \
        --from-literal="${src}=${kubeconfig}" \
        --dry-run=client -o yaml \
        | kctl "${dst_ctx}" "${dst_kc}" label --local -f - \
            istio/multiCluster=true \
            -o yaml \
        | kctl "${dst_ctx}" "${dst_kc}" annotate --local -f - \
            networking.istio.io/cluster="${src}" \
            -o yaml \
        | kctl "${dst_ctx}" "${dst_kc}" apply --validate=false -f -
    ) &
    peer_pids+=("$!")
  done
done

for pid in "${peer_pids[@]}"; do
  if ! wait "${pid}"; then
    failed=1
  fi
done
if [[ "${failed}" -ne 0 ]]; then
  exit 1
fi
