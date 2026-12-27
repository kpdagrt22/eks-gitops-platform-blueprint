#!/usr/bin/env bash
# Starts the platform on this machine, without AWS. A kind cluster stands in for
# EKS, a PostgreSQL container for RDS, and generated values for Secrets Manager.
# As on EKS, Argo CD installs everything else from GitHub, also Cilium.
#
# Argo CD cannot see changes that are only on this machine: commit and push first.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
REPO="https://github.com/kpdagrt22/eks-gitops-platform-blueprint"
REF="${REF:-$(git rev-parse HEAD)}"
NAME="eks-local"
DB_IP="10.20.2.10" # in the private subnet that the gateway policy allows for RDS
# Docker Hub and ECR Public limit downloads per address, which CI machines share.
MIRROR="mirror.gcr.io"
DB_IMAGE="${MIRROR}/library/postgres:16-alpine"
export KUBECONFIG="${PWD}/.local/kubeconfig"

for tool in docker kind kubectl helm python3 curl; do
  if ! command -v "${tool}" >/dev/null; then
    echo "error: ${tool} is required" >&2
    exit 1
  fi
done
if ! curl -fsSL -o /dev/null "${REPO}/commit/${REF}"; then
  echo "error: commit ${REF} is not on GitHub; push it first" >&2
  exit 1
fi
if docker network inspect "${NAME}" >/dev/null 2>&1; then
  echo "error: the platform exists already; remove it with: make local-down" >&2
  exit 1
fi

random() { python3 -c 'import secrets; print(secrets.token_urlsafe(32))'; }
step() { echo; echo "==> $*"; }
mkdir -p .local

step "Start PostgreSQL and the cluster"
# The address range of the VPC, so that the network policies fit unchanged.
docker network create --subnet 10.20.0.0/16 --ip-range 10.20.1.0/24 "${NAME}" >/dev/null
db_password="$(random)"
docker run -d --name "${NAME}-db" --network "${NAME}" --ip "${DB_IP}" \
  -e POSTGRES_USER=gateway -e POSTGRES_PASSWORD="${db_password}" -e POSTGRES_DB=gateway \
  "${DB_IMAGE}" >/dev/null
KIND_EXPERIMENTAL_DOCKER_NETWORK="${NAME}" kind create cluster \
  --name "${NAME}" --config local/kind.yaml --wait 3m
# The cluster asks the mirror first, and Docker Hub for what the mirror lacks.
docker exec -i "${NAME}-control-plane" \
  sh -c 'mkdir -p "$0" && cat > "$0/hosts.toml"' /etc/containerd/certs.d/docker.io <<EOF
server = "https://registry-1.docker.io"
[host."https://${MIRROR}"]
  capabilities = ["pull", "resolve"]
EOF

step "Install Argo CD, which installs the rest"
root_application="$(mktemp)"
trap 'rm -f "${root_application}"' EXIT
# The Applications in Git follow main. Here they follow the chosen commit.
patch="$(python3 - "${REF}" <<'PY'
import json, sys

def revision(names, *paths, kind="Application"):
    return {"target": {"kind": kind, "name": names},
            "patch": json.dumps([{"op": "replace", "path": path, "value": sys.argv[1]} for path in paths])}

print(json.dumps({"spec": {"source": {
    "path": "clusters/local",
    "targetRevision": sys.argv[1],
    "kustomize": {"patches": [
        revision("cilium|metrics-server|external-secrets|kyverno|workload-policies|falco|mcp-oauth21-security-gateway|observability",
                 "/spec/sources/1/targetRevision"),
        revision("namespaces|network-policies-.*|mcp-upstream|observability-.*", "/spec/source/targetRevision"),
        revision("mcp-servers", "/spec/generators/0/git/revision", "/spec/template/spec/sources/0/targetRevision",
                 "/spec/template/spec/sources/2/targetRevision", kind="ApplicationSet"),
    ]},
}}}))
PY
)"
kubectl patch --local -f clusters/dev/bootstrap/root-application.yaml \
  --type merge -p "${patch}" -o yaml > "${root_application}"
CLUSTER_ENDPOINT="https://${NAME}-control-plane" ROOT_APPLICATION="${root_application}" \
  bash clusters/dev/bootstrap/bootstrap.sh \
  --set-string redis.image.repository=docker.io/library/redis \
  --set-string 'configs.cm.kustomize\.buildOptions=--load-restrictor LoadRestrictionsNone'

step "Let Cilium take over the network"
# The last steps of the migration in ADR-002. On EKS, Terraform removes the VPC
# CNI and kube-proxy. The CNI of kind has to go because it enforces network
# policies too, without knowing the ones that only Cilium understands.
kubectl -n kube-system wait daemonset/cilium --for=create --timeout=5m
kubectl -n kube-system rollout status daemonset/cilium --timeout=5m
kubectl -n kube-system delete daemonset kindnet kube-proxy
kubectl -n argocd rollout restart deployment,statefulset

step "Create the secrets of the gateway"
# The gateway hashes the password itself, in the version that Argo CD installs.
chart_version="$(sed -n 's/^ *targetRevision: \([0-9.]*\)$/\1/p' clusters/dev/applications/55-gateway.yaml)"
image="$(helm show values oci://ghcr.io/kpdagrt22/charts/mcp-oauth21-security-gateway --version "${chart_version}" |
  python3 -c '
import re, sys
text = sys.stdin.read()
print("@".join(re.search(rf"^  {key}: \"?([^\"\s]+)", text, re.M).group(1) for key in ("repository", "digest")))')"
approver_password="$(random)"
approver_hash="$(docker run --rm -i "${image}" -hash-password <<< "${approver_password}")"
kubectl -n default create secret generic gateway-approver \
  --from-literal=username=platform-admin --from-literal=password="${approver_password}"
store() {
  kubectl apply -f - <<EOF
apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata:
  name: aws-secretsmanager
spec:
  provider:
    fake:
      data:
        - key: eks-gitops-dev/gateway/database-url
          value: "postgres://gateway:${db_password}@${DB_IP}:5432/gateway?sslmode=disable"
        - key: eks-gitops-dev/gateway/jwt-private-key
          value: "$(random)"
        - key: eks-gitops-dev/gateway/trace-kek
          value: "$(random)"
        - key: eks-gitops-dev/gateway/approvers
          value: '[{"username":"platform-admin","password_hash":"${approver_hash}","agents":["support-triage"]}]'
        - key: eks-gitops-dev/mcp-servers/approvers
          value: '[{"username":"platform-admin","password_hash":"${approver_hash}","agents":["platform-helper","somebody-else"]}]'
        - key: eks-gitops-dev/grafana/admin
          value: '{"admin-user":"admin","admin-password":"$(random)"}'
EOF
}
stored=""
for _ in $(seq 1 90); do # until Argo CD has installed External Secrets
  if output="$(store 2>&1)"; then
    stored=yes
    break
  fi
  sleep 5
done
echo "${output}"
[[ -n "${stored}" ]]

step "Wait for the platform"
healthy() {
  # Each file in mcp-servers/ becomes an Application, but not at once.
  kubectl -n argocd get applications -o json | python3 -c '
import json, pathlib, sys
apps = json.load(sys.stdin)["items"]
state = {a["metadata"]["name"]: (a.get("status", {}).get("sync", {}).get("status"),
                                 a.get("status", {}).get("health", {}).get("status")) for a in apps}
for name, (sync, health) in sorted(state.items()):
    print(f"{name:32} {sync} {health}")
expected = {"platform-root", *("mcp-" + pathlib.Path(file).stem for file in sys.argv[1:])}
sys.exit(not expected <= set(state) or any(s != ("Synced", "Healthy") for s in state.values()))' mcp-servers/*.yaml
}
for _ in $(seq 1 60); do
  if healthy >/dev/null; then
    break
  fi
  sleep 10
done
healthy

step "Check the platform"
python3 local/check.py

cat <<EOF

The platform is running. To use it:
  export KUBECONFIG=${KUBECONFIG}
Remove it with: make local-down
EOF
