#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELM_VERSION="3.22.2"
KUBECONFORM_IMAGE="${KUBECONFORM_IMAGE:-ghcr.io/yannh/kubeconform:v0.8.0@sha256:faffaf43f95aa6425306e1ab8d6fcad72acb9049158f38e574c085ea1ec0f64e}"
CRD_CATALOG_SHA="6e41066928e40c53fca051e347546547ec96bb43"
# GitHub limits downloads per address, which CI machines share. These are copies. The
# server sometimes answers 403 for a file that does not exist, which kubeconform takes
# as an error. So the template asks the right source: the first one for what is part of
# Kubernetes, the second one for all other groups.
KUBERNETES_GROUPS='"v1" "apps" "batch" "autoscaling" "policy" "networking.k8s.io" "rbac.authorization.k8s.io" "storage.k8s.io" "node.k8s.io" "scheduling.k8s.io" "coordination.k8s.io" "admissionregistration.k8s.io" "apiregistration.k8s.io"'
KUBECONFORM_SCHEMA_URL="https://cdn.jsdelivr.net/gh/{{if eq .Group ${KUBERNETES_GROUPS}}}yannh/kubernetes-json-schema@master/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}{{else}}datreeio/CRDs-catalog@${CRD_CATALOG_SHA}/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}{{end}}.json"

if ! command -v helm >/dev/null 2>&1; then
  echo "error: helm ${HELM_VERSION} is required in PATH" >&2
  exit 1
fi

helm_version="$(helm version --short | sed -E 's/^v([^+]+).*/\1/')"
if [[ "${helm_version}" != "${HELM_VERSION}" ]]; then
  echo "error: helm ${HELM_VERSION} is required, found ${helm_version}" >&2
  exit 1
fi

if [[ -z "${KUBECONFORM_BIN:-}" ]] && ! command -v docker >/dev/null 2>&1; then
  echo "error: docker is required for the pinned kubeconform image (or set KUBECONFORM_BIN)" >&2
  exit 1
fi

WORK_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
WORK_DIR="$(mktemp -d "${WORK_ROOT}/validate-k8s.XXXXXX")"
CHARTS_DIR="${WORK_DIR}/charts"
RENDERED_DIR="${WORK_DIR}/rendered"
SCHEMAS_DIR="${WORK_DIR}/schemas" # each one is downloaded only once
mkdir -p "${CHARTS_DIR}" "${RENDERED_DIR}" "${SCHEMAS_DIR}"
chmod 755 "${WORK_DIR}" "${CHARTS_DIR}" "${RENDERED_DIR}"
chmod 777 "${SCHEMAS_DIR}"
trap 'rm -rf "${WORK_DIR}"' EXIT

echo "==> Helm ${helm_version}"

run_kubeconform() {
  if [[ -n "${KUBECONFORM_BIN:-}" ]]; then
    "${KUBECONFORM_BIN}" "$@"
  else
    docker run --rm \
      -v "${REPO_ROOT}:${REPO_ROOT}:ro" \
      -v "${WORK_DIR}:${WORK_DIR}:ro" \
      -v "${SCHEMAS_DIR}:${SCHEMAS_DIR}" \
      -w "${REPO_ROOT}" \
      "${KUBECONFORM_IMAGE}" "$@"
  fi
}

KC_ARGS=(
  -strict
  -summary
  -kubernetes-version 1.36.0
  -skip CustomResourceDefinition
  -cache "${SCHEMAS_DIR}"
  -schema-location "${KUBECONFORM_SCHEMA_URL}"
)

# The server sometimes refuses a file that it has, so failed downloads get two more
# tries. A manifest that is not valid fails at once.
validate() {
  local output attempt
  for attempt in 1 2 3; do
    if output="$(run_kubeconform "${KC_ARGS[@]}" "$@" 2>&1)"; then
      printf '%s\n' "${output}"
      return 0
    fi
    if (( attempt == 3 )) || [[ "${output}" != *"error while downloading schema"* || "${output}" != *"Invalid: 0,"* ]]; then
      printf '%s\n' "${output}" >&2
      return 1
    fi
    echo "    a schema did not load, trying again"
    sleep 15
  done
}

echo "==> kubeconform $(run_kubeconform -v)"

pull_chart() {
  local description="$1"
  shift
  local attempt=1
  local max_attempts=6
  local output
  while true; do
    if output="$("$@" 2>&1)"; then
      return 0
    fi
    if (( attempt >= max_attempts )); then
      echo "error: helm pull failed after ${max_attempts} attempts for ${description}:" >&2
      printf '%s\n' "${output}" >&2
      return 1
    fi
    echo "warning: helm pull failed (attempt ${attempt}/${max_attempts}) for ${description}; retrying in $((attempt * 10))s" >&2
    sleep $((attempt * 10))
    attempt=$((attempt + 1))
  done
}

# The policies and the Falco rules come from another repository.
HARDENING="${WORK_DIR}/hardening"
hardening_url="https://github.com/kpdagrt22/k8s-runtime-supplychain-hardening.git"
mapfile -t hardening_commits < <(grep -hA1 "repoURL: ${hardening_url}" "${REPO_ROOT}"/clusters/dev/applications/*.yaml |
  sed -n 's/^ *targetRevision: //p' | tr -d '\r' | sort -u)
if (( ${#hardening_commits[@]} != 1 )); then
  echo "error: the Applications use different commits of ${hardening_url}: ${hardening_commits[*]}" >&2
  exit 1
fi
git init --quiet "${HARDENING}"
pull_chart "${hardening_url}" git -C "${HARDENING}" fetch --quiet --depth 1 "${hardening_url}" "${hardening_commits[0]}"
git -C "${HARDENING}" checkout --quiet FETCH_HEAD
helm package "${HARDENING}/charts/workload-policies" --destination "${CHARTS_DIR}" >/dev/null

# label|release|chart|repo|version|namespace|values-file|value=file
CHARTS=(
  "cilium|cilium|cilium|https://helm.cilium.io|1.20.6|kube-system|platform/cilium/values.yaml"
  "aws-load-balancer-controller|aws-load-balancer-controller|aws-load-balancer-controller|https://aws.github.io/eks-charts|3.8.0|kube-system|platform/aws-load-balancer-controller/values.yaml"
  "metrics-server|metrics-server|metrics-server|https://kubernetes-sigs.github.io/metrics-server|3.14.0|platform|platform/metrics-server/values.yaml"
  "karpenter|karpenter|karpenter|oci://public.ecr.aws/karpenter/karpenter|1.15.5|kube-system|platform/karpenter/values.yaml"
  "external-secrets|external-secrets|external-secrets|https://charts.external-secrets.io|2.15.0|external-secrets|platform/external-secrets/values.yaml"
  "kyverno|kyverno|kyverno|https://kyverno.github.io/kyverno|3.10.0|security|platform/kyverno/values.yaml"
  "falco|falco|falco|https://falcosecurity.github.io/charts|9.2.2|security|platform/falco/values.yaml|customRules.rules\\.yaml=${HARDENING}/falco-rules/rules.yaml"
  "workload-policies|workload-policies|workload-policies|local|0.1.0|security|platform/workload-policies/values.yaml"
  "argocd|argocd|argo-cd|https://argoproj.github.io/argo-helm|10.20.12|argocd|clusters/dev/bootstrap/argocd-values.yaml"
  "mcp-oauth21-security-gateway|mcp-oauth21-security-gateway|mcp-oauth21-security-gateway|oci://ghcr.io/kpdagrt22/charts/mcp-oauth21-security-gateway|0.5.0|apps|apps/gateway/values.yaml|policy=${REPO_ROOT}/apps/gateway/policy.json,approvedTools=${REPO_ROOT}/apps/gateway/tools.json"
  "kube-prometheus-stack|kube-prometheus-stack|kube-prometheus-stack|https://prometheus-community.github.io/helm-charts|96.9.1|observability|platform/observability/kube-prometheus-stack/values.yaml"
  "loki|loki|loki|https://grafana.github.io/helm-charts|7.7.0|observability|platform/observability/loki/values.yaml"
  "alloy|alloy|alloy|https://grafana.github.io/helm-charts|1.17.0|observability|platform/observability/alloy/values.yaml"
)

for spec in "${CHARTS[@]}"; do
  IFS='|' read -r label release chart repo version namespace values_file set_file <<< "${spec}"
  chart_tgz="${CHARTS_DIR}/${chart}-${version}.tgz"

  values=(--values "${REPO_ROOT}/${values_file}")
  if [[ -n "${set_file}" ]]; then
    values+=(--set-file "${set_file}")
  fi

  # A chart of a fixed version does not change. CI keeps the files between runs,
  # because public.ecr.aws refuses too many downloads.
  cached="${CHART_CACHE_DIR:+${CHART_CACHE_DIR}/${chart}-${version}.tgz}"

  if [[ "${repo}" == "local" ]]; then
    cached="" # packaged above
  elif [[ -n "${cached}" && -f "${cached}" ]]; then
    cp "${cached}" "${chart_tgz}"
  elif [[ "${repo}" == oci://* ]]; then
    pull_chart "${repo} ${chart}:${version}" helm pull "${repo}" --version "${version}" --destination "${CHARTS_DIR}"
  else
    pull_chart "${repo}/${chart} ${version}" helm pull "${chart}" --repo "${repo}" --version "${version}" --destination "${CHARTS_DIR}"
  fi
  if [[ ! -f "${chart_tgz}" ]]; then
    echo "error: expected chart archive not found: ${chart_tgz}" >&2
    exit 1
  fi
  if [[ -n "${cached}" && ! -f "${cached}" ]]; then
    mkdir -p "${CHART_CACHE_DIR}"
    cp "${chart_tgz}" "${cached}"
  fi

  echo "==> Helm lint: ${label} ${version}"
  helm lint "${chart_tgz}" "${values[@]}"

  echo "==> Helm template: ${label} ${version} -> ${release} (${namespace})"
  rendered_file="${RENDERED_DIR}/${label}.yaml"
  helm template "${release}" "${chart_tgz}" \
    --namespace "${namespace}" \
    "${values[@]}" \
    --include-crds \
    --skip-tests > "${rendered_file}"
  document_count="$(grep -c '^kind:' "${rendered_file}" || true)"
  echo "    rendered ${document_count} top-level resources"
done

# EKS pods need VPC-routable addresses for EKS webhooks and load balancers.
# The Terraform tests cover the pod subnets and IAM role; this locks the Cilium
# chart values that select them.
echo "==> Cilium ENI IPAM for EKS"
for expected in 'ipam: "eni"' 'routing-mode: "native"' 'eni-subnet-tags: "cilium.io/pod-subnet=true"'; do
  if ! grep -Fq "${expected}" "${RENDERED_DIR}/cilium.yaml"; then
    echo "error: rendered Cilium configuration is missing ${expected}" >&2
    exit 1
  fi
done

# Each file in mcp-servers/, as the ApplicationSet in 57-mcp-servers.yaml does it.
gateway_chart="$(ls "${CHARTS_DIR}"/mcp-oauth21-security-gateway-*.tgz)"
if ! grep -q "targetRevision: $(helm show chart "${gateway_chart}" | sed -n 's/^version: //p')$" "${REPO_ROOT}/clusters/dev/applications/57-mcp-servers.yaml"; then
  echo "error: 55-gateway.yaml and 57-mcp-servers.yaml install different versions of the gateway" >&2
  exit 1
fi
mcp_servers=()
for file in "${REPO_ROOT}"/mcp-servers/*.yaml; do
  name="mcp-$(basename "${file}" .yaml)"
  mcp_servers+=("${RENDERED_DIR}/${name}.yaml")
  echo "==> MCP server: ${name}"
  if (( ${#name} > 53 )) || [[ ! "${name}" =~ ^[a-z0-9-]+$ ]]; then
    echo "error: the name of ${file} becomes a namespace: at most 49 lowercase letters, digits and hyphens" >&2
    exit 1
  fi
  python3 - "${file}" "${WORK_DIR}" <<'PY'
import json, sys, yaml
config = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
for key in ("policy", "approvedTools"):
    with open(f"{sys.argv[2]}/{key}.json", "w", encoding="utf-8") as out:
        json.dump(config[key], out)
PY
  helm lint "${REPO_ROOT}/platform/mcp-server" --namespace "${name}" --values "${file}"
  {
    helm template mcp-server "${REPO_ROOT}/platform/mcp-server" --namespace "${name}" --values "${file}"
    helm template mcp-oauth21-security-gateway "${gateway_chart}" --namespace "${name}" \
      --values "${REPO_ROOT}/apps/gateway/values.yaml" \
      --set externalSecret.enabled=false \
      --set-file "policy=${WORK_DIR}/policy.json,approvedTools=${WORK_DIR}/approvedTools.json"
  } > "${RENDERED_DIR}/${name}.yaml"
done

if [[ -n "${RENDER_GATEWAY_DIR:-}" ]]; then
  mkdir -p "${RENDER_GATEWAY_DIR}"
  cp "${RENDERED_DIR}/mcp-oauth21-security-gateway.yaml" "${RENDER_GATEWAY_DIR}/gateway.yaml"
  cp "${mcp_servers[@]}" "${RENDER_GATEWAY_DIR}/"
  echo "==> copied rendered gateway manifest to ${RENDER_GATEWAY_DIR}/gateway.yaml"
fi

for spec in "${CHARTS[@]}"; do
  IFS='|' read -r label _ <<< "${spec}"
  echo "==> kubeconform: ${label}"
  validate "${RENDERED_DIR}/${label}.yaml"
done
echo "==> kubeconform: MCP servers"
validate "${mcp_servers[@]}"

echo "==> Argo CD projects permit what the Applications install"
python3 "${REPO_ROOT}/scripts/check-projects.py" "${RENDERED_DIR}"

RAW_MANIFESTS=()
RAW_ROOTS=(
  "${REPO_ROOT}/clusters/dev/applications"
  "${REPO_ROOT}/clusters/dev/projects"
  "${REPO_ROOT}/platform/namespaces"
  "${REPO_ROOT}/platform/network-policies"
  "${REPO_ROOT}/platform/karpenter/nodepools"
  "${REPO_ROOT}/platform/external-secrets/config"
  "${REPO_ROOT}/platform/observability/config"
  "${REPO_ROOT}/platform/observability/secrets"
  "${REPO_ROOT}/apps/mcp-upstream"
)
while IFS= read -r manifest; do
  RAW_MANIFESTS+=("${manifest}")
done < <(find "${RAW_ROOTS[@]}" -type f \( -name '*.yaml' -o -name '*.yml' \) | sort)
RAW_MANIFESTS+=(
  "${REPO_ROOT}/clusters/dev/bootstrap/root-application.yaml"
  "${REPO_ROOT}/clusters/local/network-policies.yaml"
  "${REPO_ROOT}/clusters/local/network-policies/platform/allow-apiserver.yaml"
  "${REPO_ROOT}/clusters/local/network-policies/observability/allow-apiserver.yaml"
)

echo "==> kubeconform: raw repository manifests (${#RAW_MANIFESTS[@]} files)"
validate "${RAW_MANIFESTS[@]}"
