#!/usr/bin/env bash
# Installs Argo CD and hands the cluster over to it. local/up.sh sets
# CLUSTER_ENDPOINT and ROOT_APPLICATION, and passes more arguments for Helm.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
BOOTSTRAP_DIR="${REPO_ROOT}/clusters/dev/bootstrap"
PROJECTS_DIR="${REPO_ROOT}/clusters/dev/projects"
TF_DIR="${REPO_ROOT}/terraform"
ARGO_NAMESPACE="${ARGO_NAMESPACE:-argocd}"
ARGO_CHART_VERSION="10.20.12"
ARGO_CHART_REPO="https://argoproj.github.io/argo-helm"

for command_name in helm kubectl; do
  if ! command -v "${command_name}" >/dev/null 2>&1; then
    echo "error: required command not found: ${command_name}" >&2
    exit 1
  fi
done

cluster_endpoint="${CLUSTER_ENDPOINT:-$(terraform -chdir="${TF_DIR}" output -raw cluster_endpoint)}"
if [[ -z "${cluster_endpoint}" ]]; then
  echo "error: terraform output cluster_endpoint is empty" >&2
  exit 1
fi

api_host="${cluster_endpoint#https://}"
api_host="${api_host%/}"
if [[ -z "${api_host}" || "${api_host}" == "${cluster_endpoint}" && "${cluster_endpoint}" != https://* ]]; then
  echo "error: cluster_endpoint did not use https://" >&2
  exit 1
fi

echo "==> Publishing kube-system/cilium-k8s-service for Cilium k8sServiceHostRef"
kubectl -n kube-system create configmap cilium-k8s-service \
  --from-literal="host=${api_host}" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "==> Installing/updating Argo CD chart ${ARGO_CHART_VERSION} in namespace ${ARGO_NAMESPACE}"
helm repo add argo "${ARGO_CHART_REPO}" --force-update >/dev/null
helm repo update argo >/dev/null
helm upgrade --install argocd argo/argo-cd \
  --version "${ARGO_CHART_VERSION}" \
  --namespace "${ARGO_NAMESPACE}" \
  --create-namespace \
  --values "${BOOTSTRAP_DIR}/argocd-values.yaml" \
  --wait \
  --timeout 10m \
  "$@"

echo "==> Applying AppProject boundaries"
kubectl apply -f "${PROJECTS_DIR}/root.yaml"
kubectl apply -f "${PROJECTS_DIR}/platform.yaml"
kubectl apply -f "${PROJECTS_DIR}/apps.yaml"
kubectl apply -f "${PROJECTS_DIR}/mcp-servers.yaml"
kubectl apply -f "${PROJECTS_DIR}/observability.yaml"

echo "==> Applying root App-of-Apps"
kubectl apply -f "${ROOT_APPLICATION:-${BOOTSTRAP_DIR}/root-application.yaml}"

echo "Argo CD bootstrap complete. Argo CD server is ClusterIP-only."
echo "Port-forward with: kubectl -n ${ARGO_NAMESPACE} port-forward svc/argocd-server 8080:443"
echo "Do not print or commit the initial admin password or API tokens."
