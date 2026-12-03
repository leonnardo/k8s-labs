#!/usr/bin/env bash
# Prepare persistent provisioning accelerators on an Incus host (survives `make down`):
#   1. Persistent Zot pull-through OCI mirror container (`k8s-labs-registry`) backed
#      by a dedicated Incus storage volume (`k8s-labs-zot-cache`).
#   2. Pre-baked Talos VM disk image (`talos-v1-14-7-vm`) imported from Talos Image
#      Factory (`metal-amd64.raw.xz`) so VMs skip ISO boot, install, and reboot.
#
# Usage:
#   ./scripts/incus-prep.sh [--skip-registry] [--skip-image]
#   SSH_HOST=beach ./scripts/incus-prep.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ZOT_CONFIG="${REPO_ROOT}/bootstrap/zot-config.json"

INCUS_POOL="${INCUS_POOL:-default}"
INCUS_NETWORK="${INCUS_NETWORK:-incusbr0}"
TALOS_VERSION="${TALOS_VERSION:-v1.14.7}"
TALOS_SCHEMATIC="${TALOS_SCHEMATIC:-376567988ad370138ad8b2698212367b8edcb69b5fd68c80be1f2ec7d603b4ba}"
TALOS_VM_IMAGE="${TALOS_VM_IMAGE:-talos-${TALOS_VERSION//./-}-vm}"
REGISTRY_NAME="${REGISTRY_NAME:-k8s-labs-registry}"
REGISTRY_VOLUME="${REGISTRY_VOLUME:-k8s-labs-zot-cache}"
REGISTRY_IP="${REGISTRY_IP:-10.20.0.10}"
ZOT_IMAGE="${ZOT_IMAGE:-ghcr:project-zot/zot:latest}"
SSH_HOST="${SSH_HOST:-}"

SKIP_REGISTRY=false
SKIP_IMAGE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-registry)
      SKIP_REGISTRY=true
      shift
      ;;
    --skip-image)
      SKIP_IMAGE=true
      shift
      ;;
    -h|--help)
      sed -n '2,11p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

run_host() {
  if [[ -n "${SSH_HOST}" ]]; then
    ssh -o BatchMode=yes "${SSH_HOST}" bash -s <<<"$1"
  else
    bash -c "$1"
  fi
}

push_zot_config() {
  if [[ -n "${SSH_HOST}" ]]; then
    ssh -o BatchMode=yes "${SSH_HOST}" \
      "incus file push -p --mode=0644 - '${REGISTRY_NAME}/etc/zot/config.json'" < "${ZOT_CONFIG}"
  else
    incus file push -p --mode=0644 "${ZOT_CONFIG}" "${REGISTRY_NAME}/etc/zot/config.json"
  fi
}

prepare_registry() {
  echo "==> [registry] Ensuring persistent Zot pull-through cache (${REGISTRY_NAME} @ ${REGISTRY_IP}:5000)"

  run_host "set -euo pipefail
    if ! incus remote list --format csv | grep -q '^ghcr,'; then
      incus remote add ghcr https://ghcr.io --protocol=oci
    fi
    if ! incus storage volume show '${INCUS_POOL}' '${REGISTRY_VOLUME}' >/dev/null 2>&1; then
      incus storage volume create '${INCUS_POOL}' '${REGISTRY_VOLUME}'
    fi
  "

  if ! run_host "incus info '${REGISTRY_NAME}' >/dev/null 2>&1"; then
    run_host "set -euo pipefail
      incus init '${ZOT_IMAGE}' '${REGISTRY_NAME}' -c boot.autostart=true </dev/null
      incus config device add '${REGISTRY_NAME}' eth0 nic network='${INCUS_NETWORK}' ipv4.address='${REGISTRY_IP}'
      incus config device add '${REGISTRY_NAME}' cache disk pool='${INCUS_POOL}' source='${REGISTRY_VOLUME}' path=/var/lib/registry
    "
    push_zot_config
    run_host "incus start '${REGISTRY_NAME}'"
  else
    local status
    status="$(run_host "incus list '^${REGISTRY_NAME}\$' -c s --format csv")"
    if [[ "${status}" != "RUNNING" ]]; then
      push_zot_config
      run_host "incus start '${REGISTRY_NAME}'"
    fi
  fi
  run_host "set -euo pipefail
    for _ in \$(seq 1 15); do
      if curl -fsS 'http://${REGISTRY_IP}:5000/v2/' >/dev/null 2>&1; then
        exit 0
      fi
      sleep 1
    done
    echo 'Timed out waiting for Zot registry at http://${REGISTRY_IP}:5000/v2/' >&2
    exit 1
  "
  echo "==> [registry] Ready at http://${REGISTRY_IP}:5000"
}

prepare_talos_image() {
  echo "==> [image] Checking Talos VM image '${TALOS_VM_IMAGE}' (${TALOS_VERSION})"
  if run_host "incus image info '${TALOS_VM_IMAGE}' >/dev/null 2>&1"; then
    echo "==> [image] '${TALOS_VM_IMAGE}' already imported; skipping"
    return 0
  fi

  local url="https://factory.talos.dev/image/${TALOS_SCHEMATIC}/${TALOS_VERSION}/metal-amd64.raw.xz"
  echo "==> [image] Downloading & importing ${url}"
  run_host "set -euo pipefail
    tmpdir=\$(mktemp -d)
    trap 'rm -rf \"\${tmpdir}\"' EXIT
    curl -fsSL -o \"\${tmpdir}/metal-amd64.raw.xz\" '${url}'
    xz -d \"\${tmpdir}/metal-amd64.raw.xz\"
    qemu-img convert -f raw -O qcow2 \"\${tmpdir}/metal-amd64.raw\" \"\${tmpdir}/metal-amd64.qcow2\"
    cat > \"\${tmpdir}/metadata.yaml\" <<EOF
architecture: x86_64
creation_date: \$(date +%s)
type: virtual-machine
properties:
  os: talos
  release: ${TALOS_VERSION}
  description: Talos Linux ${TALOS_VERSION} (metal-amd64)
EOF
    tar -C \"\${tmpdir}\" -czf \"\${tmpdir}/metadata.tar.gz\" metadata.yaml
    incus image import \"\${tmpdir}/metadata.tar.gz\" \"\${tmpdir}/metal-amd64.qcow2\" --alias '${TALOS_VM_IMAGE}'
  "
  echo "==> [image] Imported '${TALOS_VM_IMAGE}'"
}

pids=()
if [[ "${SKIP_REGISTRY}" == "false" ]]; then
  prepare_registry &
  pids+=("$!")
fi
if [[ "${SKIP_IMAGE}" == "false" ]]; then
  prepare_talos_image &
  pids+=("$!")
fi

failed=0
for pid in "${pids[@]}"; do
  if ! wait "${pid}"; then
    failed=1
  fi
done
if [[ "${failed}" -ne 0 ]]; then
  exit 1
fi

echo ""
echo "Add to infra/incus/terraform.tfvars:"
if [[ "${SKIP_IMAGE}" == "false" ]]; then
  echo "  talos_vm_image      = \"${TALOS_VM_IMAGE}\""
fi
if [[ "${SKIP_REGISTRY}" == "false" ]]; then
  echo "  registry_mirror_url = \"http://${REGISTRY_IP}:5000\""
fi
