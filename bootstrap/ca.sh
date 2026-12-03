#!/usr/bin/env bash
# Generate a shared offline Root CA once and mint an intermediate `cacerts`
# Secret in istio-system for a given cluster. Must run before istiod starts so
# every peer cluster shares the same trust domain.
set -euo pipefail

CLUSTER="${1:?usage: ca.sh <cluster-name> [context] [kubeconfig]}"
CONTEXT="${2-kind-${CLUSTER}}"
KUBECONFIG_PATH="${3:-}"
CA_DIR="${CA_DIR:-${HOME}/.local/share/k8s-labs-ca}"
CLUSTER_DIR="${CA_DIR}/${CLUSTER}"

KUBECTL=(kubectl)
if [[ -n "${KUBECONFIG_PATH}" ]]; then
  KUBECTL+=(--kubeconfig "${KUBECONFIG_PATH}")
fi
if [[ -n "${CONTEXT}" ]]; then
  KUBECTL+=(--context "${CONTEXT}")
fi

mkdir -p "${CA_DIR}" "${CLUSTER_DIR}"

if [[ ! -f "${CA_DIR}/root-cert.pem" || ! -f "${CA_DIR}/root-key.pem" ]]; then
  openssl genrsa -out "${CA_DIR}/root-key.pem" 4096 2>/dev/null
  openssl req -new -x509 -sha256 -days 3650 \
    -key "${CA_DIR}/root-key.pem" \
    -out "${CA_DIR}/root-cert.pem" \
    -subj "/O=k8s-labs/CN=k8s-labs Root CA" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign"
fi

if [[ ! -f "${CLUSTER_DIR}/ca-cert.pem" || ! -f "${CLUSTER_DIR}/ca-key.pem" ]]; then
  openssl genrsa -out "${CLUSTER_DIR}/ca-key.pem" 4096 2>/dev/null
  openssl req -new -sha256 \
    -key "${CLUSTER_DIR}/ca-key.pem" \
    -out "${CLUSTER_DIR}/ca-cert.csr" \
    -subj "/O=k8s-labs/L=${CLUSTER}/CN=Intermediate CA (${CLUSTER})"

  cat > "${CLUSTER_DIR}/ext.cnf" <<'EOF'
basicConstraints = critical, CA:TRUE, pathlen:0
keyUsage = critical, digitalSignature, keyCertSign, cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always,issuer
EOF

  openssl x509 -req -sha256 -days 1825 \
    -in "${CLUSTER_DIR}/ca-cert.csr" \
    -CA "${CA_DIR}/root-cert.pem" \
    -CAkey "${CA_DIR}/root-key.pem" \
    -CAcreateserial \
    -out "${CLUSTER_DIR}/ca-cert.pem" \
    -extfile "${CLUSTER_DIR}/ext.cnf" 2>/dev/null

  cat "${CLUSTER_DIR}/ca-cert.pem" "${CA_DIR}/root-cert.pem" > "${CLUSTER_DIR}/cert-chain.pem"
fi

"${KUBECTL[@]}" create namespace istio-system --dry-run=client -o yaml \
  | "${KUBECTL[@]}" apply --validate=false -f -

"${KUBECTL[@]}" -n istio-system create secret generic cacerts \
  --from-file=ca-cert.pem="${CLUSTER_DIR}/ca-cert.pem" \
  --from-file=ca-key.pem="${CLUSTER_DIR}/ca-key.pem" \
  --from-file=root-cert.pem="${CA_DIR}/root-cert.pem" \
  --from-file=cert-chain.pem="${CLUSTER_DIR}/cert-chain.pem" \
  --dry-run=client -o yaml \
  | "${KUBECTL[@]}" apply --validate=false -f -
