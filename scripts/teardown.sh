#!/usr/bin/env bash
# Guarded one-command teardown for the disposable eks-gitops-dev lab stack.
#
# Order matters:
#   1. Freeze Argo CD auto-sync and delete workload/observability Applications
#      while controllers are still running.
#   2. Delete Karpenter NodePools/NodeClaims while the Karpenter controller is
#      still alive so it terminates the EC2 instances it launched.
#   3. Clean up any remaining LoadBalancer Services/Ingresses/ALBs.
#   4. Delete the remaining platform Applications (Cilium, LBC, ESO, Argo
#      resources, namespaces) and then run `terraform destroy`.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="${REPO_ROOT}/terraform"
ARGO_NAMESPACE="${ARGO_NAMESPACE:-argocd}"
EXPECTED_CONFIRM="destroy-eks-gitops-platform"
WAIT_TIMEOUT_SECONDS="${WAIT_TIMEOUT_SECONDS:-600}"

refuse() {
  echo "error: $*" >&2
  exit 1
}

if [[ "${CONFIRM_TEARDOWN:-}" != "${EXPECTED_CONFIRM}" ]]; then
  cat >&2 <<EOF
Refusing to run teardown without explicit confirmation.

This script destroys the eks-gitops-dev lab cluster, Karpenter nodes, RDS
database, Secrets Manager secrets, and supporting AWS resources managed by
terraform/.

Re-run with:
  CONFIRM_TEARDOWN=${EXPECTED_CONFIRM} bash scripts/teardown.sh
EOF
  exit 1
fi

for command_name in kubectl terraform; do
  if ! command -v "${command_name}" >/dev/null 2>&1; then
    refuse "required command not found: ${command_name}"
  fi
done

if ! cluster_name="$(terraform -chdir="${TF_DIR}" output -raw cluster_name 2>/dev/null)"; then
  refuse "cannot read terraform output cluster_name; run terraform init with valid lab state first"
fi
if ! cluster_arn="$(terraform -chdir="${TF_DIR}" output -raw cluster_arn 2>/dev/null)"; then
  refuse "cannot read terraform output cluster_arn; run terraform init with valid lab state first"
fi
if [[ -z "${cluster_name}" || -z "${cluster_arn}" ]]; then
  refuse "terraform outputs cluster_name/cluster_arn are empty"
fi
region="$(printf '%s' "${cluster_arn}" | cut -d: -f4)"

current_context="$(kubectl config current-context 2>/dev/null || true)"
if [[ -z "${current_context}" ]]; then
  refuse "no current kubeconfig context; select the ${cluster_name} context first"
fi
if [[ "${current_context}" != *"${cluster_name}"* ]]; then
  refuse "current kubeconfig context '${current_context}' does not match cluster '${cluster_name}'"
fi
if ! kubectl get --raw=/version >/dev/null 2>&1; then
  refuse "cannot reach the Kubernetes API for context '${current_context}'"
fi

echo "==> Teardown target"
echo "    cluster: ${cluster_name} (${region})"
echo "    context: ${current_context}"
echo "    terraform dir: ${TF_DIR}"
echo "    This is irreversible for the lab environment (RDS is configured without a final snapshot in the example tfvars)."

aws_usable=0
if command -v aws >/dev/null 2>&1 && aws sts get-caller-identity >/dev/null 2>&1; then
  aws_usable=1
else
  echo "warning: aws CLI is unavailable or not authenticated; skipping AWS-side LB/EC2 verification" >&2
fi

count_lines() {
  { "$@" 2>/dev/null || true; } | sed '/^[[:space:]]*$/d' | wc -l | tr -d ' '
}

delete_application() {
  local name="$1"
  if kubectl -n "${ARGO_NAMESPACE}" get application.argoproj.io "${name}" >/dev/null 2>&1; then
    echo "==> Deleting Application/${name} (foreground cascade)"
    kubectl -n "${ARGO_NAMESPACE}" delete application.argoproj.io "${name}" \
      --cascade=foreground --ignore-not-found --timeout=300s
  fi
}

wait_for_karpenter_cleanup() {
  local deadline=$((SECONDS + WAIT_TIMEOUT_SECONDS))
  echo "==> Waiting up to ${WAIT_TIMEOUT_SECONDS}s for Karpenter NodeClaims/NodePools/nodes to disappear"
  while (( SECONDS < deadline )); do
    local nodeclaims nodepools nodes instances
    nodeclaims="$(count_lines kubectl get nodeclaims.karpenter.sh --no-headers)"
    nodepools="$(count_lines kubectl get nodepools.karpenter.sh --no-headers)"
    nodes="$(count_lines kubectl get nodes -l karpenter.sh/nodepool --no-headers)"
    instances=0
    if [[ "${aws_usable}" -eq 1 && -n "${region}" ]]; then
      instances="$( { aws ec2 describe-instances --region "${region}" \
        --filters "Name=instance-state-name,Values=pending,running,stopping,stopped" \
          "Name=tag-key,Values=karpenter.sh/nodepool" \
          "Name=tag:kubernetes.io/cluster/${cluster_name},Values=owned" \
        --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null || true; } \
        | tr '\t' '\n' | sed '/^None$/d;/^[[:space:]]*$/d' | wc -l | tr -d ' ')"
    fi
    if [[ "${nodeclaims}" == "0" && "${nodepools}" == "0" && "${nodes}" == "0" && "${instances}" == "0" ]]; then
      echo "    Karpenter capacity is gone"
      return 0
    fi
    echo "    remaining: nodeclaims=${nodeclaims} nodepools=${nodepools} karpenter-nodes=${nodes} ec2-instances=${instances}"
    sleep 10
  done
  refuse "timed out waiting for Karpenter cleanup; inspect NodeClaims and EC2 instances before retrying"
}

wait_for_load_balancers() {
  local deadline=$((SECONDS + WAIT_TIMEOUT_SECONDS))
  echo "==> Waiting up to ${WAIT_TIMEOUT_SECONDS}s for LoadBalancer Services/Ingresses/ALBs to disappear"
  while (( SECONDS < deadline )); do
    local lb_services ingresses alb_arns
    lb_services="$(count_lines kubectl get services --all-namespaces -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}')"
    ingresses="$(count_lines kubectl get ingress --all-namespaces --no-headers)"
    alb_arns=""
    if [[ "${aws_usable}" -eq 1 && -n "${region}" ]]; then
      alb_arns="$(aws resourcegroupstaggingapi get-resources --region "${region}" \
        --resource-type-filters elasticloadbalancing:loadbalancer \
        --tag-filters "Key=elbv2.k8s.aws/cluster,Values=${cluster_name}" \
        --query 'ResourceTagMappingList[].ResourceARN' --output text 2>/dev/null || true)"
      alb_arns="$(printf '%s' "${alb_arns}" | tr '\t' '\n' | sed '/^None$/d;/^[[:space:]]*$/d')"
    fi
    if [[ "${lb_services}" == "0" && "${ingresses}" == "0" && -z "${alb_arns}" ]]; then
      echo "    no LoadBalancer resources remain"
      return 0
    fi
    echo "    remaining: lb-services=${lb_services} ingresses=${ingresses} alb-arns=${alb_arns:-none}"
    sleep 15
  done
  refuse "timed out waiting for load balancers to be removed; delete leftover Services/Ingresses or ALBs and retry"
}

echo "==> Freezing Argo CD auto-sync on platform-root"
if kubectl -n "${ARGO_NAMESPACE}" get application.argoproj.io platform-root >/dev/null 2>&1; then
  kubectl -n "${ARGO_NAMESPACE}" patch application.argoproj.io platform-root \
    --type=merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null
fi

# First what creates the Applications of mcp-servers/, or it would create them again.
if kubectl get crd applicationsets.argoproj.io >/dev/null 2>&1; then
  kubectl -n "${ARGO_NAMESPACE}" delete applicationset.argoproj.io mcp-servers \
    --ignore-not-found --cascade=orphan --timeout=60s
fi
mapfile -t mcp_servers < <(kubectl -n "${ARGO_NAMESPACE}" get applications.argoproj.io \
  -o jsonpath='{range .items[?(@.spec.project=="mcp-servers")]}{.metadata.name}{"\n"}{end}')

# Delete workloads before observability CRDs/controllers go away.
for app in "${mcp_servers[@]}" \
  mcp-oauth21-security-gateway \
  mcp-upstream \
  observability-config \
  alloy \
  loki \
  observability \
  observability-secrets; do
  delete_application "${app}"
done

# Remove NodePools while the Karpenter controller is still running so NodeClaims
# are finalized and Karpenter-launched instances terminate.
delete_application "karpenter-nodepools"
wait_for_karpenter_cleanup

# The AWS Load Balancer Controller is still running at this point; remove any
# remaining Ingress/LoadBalancer Service and wait for AWS cleanup.
while IFS= read -r ingress; do
  [[ -z "${ingress}" ]] && continue
  namespace="${ingress%%/*}"
  name="${ingress#*/}"
  kubectl -n "${namespace}" delete ingress "${name}" --ignore-not-found --wait=true
done < <(kubectl get ingress --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
while IFS= read -r svc; do
  [[ -z "${svc}" ]] && continue
  namespace="${svc%%/*}"
  name="${svc#*/}"
  kubectl -n "${namespace}" delete service "${name}" --ignore-not-found --wait=true
done < <(kubectl get services --all-namespaces -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
wait_for_load_balancers

echo "==> Deleting remaining Argo CD Applications (foreground cascade)"
# Delete controllers/workloads before CNI and the namespaces Application so
# pods can terminate cleanly and namespaces do not get stuck Terminating.
for app in \
  network-policies-apps \
  network-policies-observability \
  network-policies-platform \
  karpenter-controller \
  metrics-server \
  external-secrets-config \
  external-secrets \
  workload-policies \
  kyverno \
  falco \
  aws-load-balancer-controller \
  cilium; do
  delete_application "${app}"
done

# Delete any unexpected/remaining Applications except namespaces, then
# namespaces last.
while IFS= read -r app; do
  [[ -z "${app}" ]] && continue
  name="${app##*/}"
  if [[ "${name}" == "namespaces" ]]; then
    continue
  fi
  echo "    deleting Application/${name}"
  kubectl -n "${ARGO_NAMESPACE}" delete "${app}" --cascade=foreground --ignore-not-found --timeout=300s
done < <(kubectl -n "${ARGO_NAMESPACE}" get applications.argoproj.io -o name 2>/dev/null || true)
delete_application "namespaces"

if [[ "$(count_lines kubectl get namespace "${ARGO_NAMESPACE}" --no-headers)" != "0" ]]; then
  # Argo CD itself is managed by Helm/bootstrap, not Terraform; leave it to the
  # cluster deletion unless the Helm release is explicitly removed by operator.
  echo "note: argocd namespace remains; EKS cluster deletion removes it with the control plane"
fi

echo "==> Running terraform destroy"
terraform -chdir="${TF_DIR}" destroy -auto-approve -input=false

echo "Teardown complete. Verify the AWS console for any lingering EKS/RDS/ELB resources before closing the lab."
