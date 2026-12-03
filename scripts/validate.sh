#!/usr/bin/env bash
set -euo pipefail

# Validate every Kustomize overlay under clusters/ and apps/ by building manifests,
# applying strict Flux post-build variable substitution with dummy cluster-vars,
# and checking the rendered YAML against Kubernetes and CRD schemas with kubeconform.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"

missing=()
for bin in flux kustomize kubeconform; do
  if ! command -v "${bin}" >/dev/null 2>&1; then
    missing+=("${bin}")
  fi
done

if ((${#missing[@]} > 0)); then
  printf 'ERROR: missing required tool(s): %s\n' "${missing[*]}" >&2
  printf 'Hint: run `mise install` to install the pinned toolchain.\n' >&2
  exit 1
fi

flux_bin="$(command -v flux)"
kustomize_bin="$(command -v kustomize)"
kubeconform_bin="$(command -v kubeconform)"

kubeconform_args=(
  -strict
  -ignore-missing-schemas
  -skip
  Secret
  -schema-location
  default
  -schema-location
  "https://k8s-schemas.home-operations.com/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
  -summary
)

cluster_vars=(
  CLUSTER_NAME="mgmt-01"
  NETWORK_NAME="mgmt-01"
  PRIMARY_INGRESS_IP="172.30.0.240"
  PROMETHEUS_URL="http://kube-prometheus-stack-prometheus.observability:9090"
  ENABLE_PROMETHEUS_CRDS="true"
  INGRESS_DOMAIN="localhost"
  PEER_LB_CIDR="172.30.0.128/25"
  STORAGE_CLASS="local-path"
  FLUX_SOURCE_KIND="OCIRepository"
)

failed=0
count=0

while IFS= read -r file; do
  dir="$(dirname "${file}")"
  count=$((count + 1))
  printf '==> Validating %s\n' "${dir}"

  if ! "${kustomize_bin}" build "${dir}" --load-restrictor=LoadRestrictionsNone \
    | env -i "${cluster_vars[@]}" "${flux_bin}" envsubst --strict \
    | "${kubeconform_bin}" "${kubeconform_args[@]}"; then
    printf 'ERROR: validation failed for %s\n' "${dir}" >&2
    failed=$((failed + 1))
  fi
done < <(find clusters apps -type f -name 'kustomization.yaml' | sort)

# Also validate raw-YAML Flux Kustomization paths that rely on Flux's
# auto-generated kustomization (i.e. directories without a kustomization.yaml).
while IFS= read -r rel_path; do
  dir="${rel_path#./}"
  if [[ ! -d "${dir}" || -f "${dir}/kustomization.yaml" ]]; then
    continue
  fi
  count=$((count + 1))
  printf '==> Validating %s (raw YAML)\n' "${dir}"

  if ! find "${dir}" -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' \) | sort \
    | while IFS= read -r yaml_file; do
      printf -- '---\n'
      cat "${yaml_file}"
      printf '\n'
    done \
    | env -i "${cluster_vars[@]}" "${flux_bin}" envsubst --strict \
    | "${kubeconform_bin}" "${kubeconform_args[@]}"; then
    printf 'ERROR: validation failed for %s\n' "${dir}" >&2
    failed=$((failed + 1))
  fi
done < <(grep -hE '^[[:space:]]+path:[[:space:]]+\./apps/' apps/*/*/ks.yaml apps/*/ks.yaml 2>/dev/null | awk '{print $2}' | sort -u)

if ((count == 0)); then
  printf 'ERROR: no kustomization.yaml files found under clusters/ or apps/\n' >&2
  exit 1
fi

if ((failed > 0)); then
  printf 'ERROR: %d of %d kustomizations failed validation\n' "${failed}" "${count}" >&2
  exit 1
fi

printf 'OK: validated %d kustomizations\n' "${count}"
