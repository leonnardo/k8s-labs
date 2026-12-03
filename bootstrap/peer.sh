#!/usr/bin/env bash
# Wire N-way Istio remote secrets between all given peer clusters using pure
# kubectl (no istioctl required). Each cluster's istiod uses these secrets to
# discover Services and endpoints in every other peer cluster over the shared
# Docker network.
set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "usage: peer.sh <cluster1> <cluster2> [cluster3 ...]" >&2
  exit 1
fi

CLUSTERS=("$@")

# Ensure every cluster has a token Secret for istio-reader-service-account.
for src in "${CLUSTERS[@]}"; do
  ctx="kind-${src}"
  kubectl --context "${ctx}" -n istio-system wait sa/istio-reader-service-account --for=create --timeout=2m >/dev/null 2>&1 || true

  cat <<'EOF' | kubectl --context "${ctx}" apply -f -
apiVersion: v1
kind: Secret
metadata:
  name: istio-reader-token
  namespace: istio-system
  annotations:
    kubernetes.io/service-account.name: istio-reader-service-account
type: kubernetes.io/service-account-token
EOF

  # Wait until Kubernetes populates the token and CA cert.
  for _ in $(seq 1 30); do
    token=$(kubectl --context "${ctx}" -n istio-system get secret istio-reader-token -o jsonpath='{.data.token}' 2>/dev/null || true)
    [[ -n "${token}" ]] && break
    sleep 1
  done
done

# Exchange remote kubeconfig secrets between every pair of distinct clusters.
for src in "${CLUSTERS[@]}"; do
  src_ctx="kind-${src}"
  ca_data=$(kubectl --context "${src_ctx}" -n istio-system get secret istio-reader-token -o jsonpath='{.data.ca\.crt}')
  token=$(kubectl --context "${src_ctx}" -n istio-system get secret istio-reader-token -o jsonpath='{.data.token}' | base64 --decode)
  # Inside the shared Docker network, the kind control-plane container is
  # reachable by its container name on port 6443.
  server="https://${src}-control-plane:6443"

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

  for dst in "${CLUSTERS[@]}"; do
    [[ "${src}" == "${dst}" ]] && continue
    dst_ctx="kind-${dst}"
    echo "Peering ${dst} -> ${src} (${server})"
    kubectl --context "${dst_ctx}" -n istio-system create secret generic "istio-remote-secret-${src}" \
      --from-literal="${src}=${kubeconfig}" \
      --dry-run=client -o yaml \
      | kubectl --context "${dst_ctx}" label --local -f - \
          istio/multiCluster=true \
          -o yaml \
      | kubectl --context "${dst_ctx}" annotate --local -f - \
          networking.istio.io/cluster="${src}" \
          -o yaml \
      | kubectl --context "${dst_ctx}" apply -f -
  done
done
