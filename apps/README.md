# Applications (`apps/`)

`apps/` is the namespace-level application area for the `apps` namespace. The
Project 2 `mcp-oauth21-security-gateway` workload is not stored as raw manifests
here; it is packaged as a Helm chart in
[`charts/mcp-oauth21-security-gateway/`](../charts/mcp-oauth21-security-gateway/README.md)
and reconciled by the Argo CD Application
[`clusters/dev/applications/55-gateway.yaml`](../clusters/dev/applications/55-gateway.yaml)
(sync wave `15`).

## What lives where

| Concern | Location |
| --- | --- |
| Gateway Deployment, Service, ServiceAccount, ConfigMap policy, PDB, HPA, ServiceMonitor, NetworkPolicy, optional ALB Ingress, optional upstream stub | `charts/mcp-oauth21-security-gateway/` |
| Gateway `ExternalSecret` (`gateway-runtime-secrets`) mapping the four Secrets Manager keys | `charts/mcp-oauth21-security-gateway/templates/externalsecret.yaml` (replaces the PR #2 standalone manifest) |
| Namespace `apps` (Pod Security `restricted`) | `platform/namespaces/namespaces.yaml` |
| Baseline default-deny, DNS, and kube-apiserver NetworkPolicies for `apps` | `platform/network-policies/apps/` |
| Gateway-specific ingress/egress NetworkPolicies (ALB 8080, Prometheus 9090, DNS, RDS 5432, upstream stub) | Rendered by the gateway chart so they version with the workload |

The former `apps/gateway/external-secret.yaml` was removed in favour of
chart-owned `ExternalSecret` generation, preserving a single Argo CD owner for
the gateway runtime Secret (no plaintext `Secret` manifest exists in Git).

## Runtime secret contract (ESO-managed)

Kubernetes Secret `apps/gateway-runtime-secrets` is created by External Secrets
Operator from `ClusterSecretStore/aws-secretsmanager` and contains:

- `GATEWAY_DATABASE_URL` ← `eks-gitops-dev/gateway/database-url`
- `GATEWAY_JWT_PRIVATE_KEY` ← `eks-gitops-dev/gateway/jwt-private-key`
- `GATEWAY_TRACE_KEK` ← `eks-gitops-dev/gateway/trace-kek`
- `GATEWAY_APPROVERS` ← `eks-gitops-dev/gateway/approvers` (password hashes only)

The gateway consumes these as environment variables via `envFrom.secretRef`
(Project 2's distroless binary reads them from the environment). Never commit
Secret values or create plaintext Kubernetes `Secret` manifests in this
directory.

## Workload contract

- Published distroless image of the Project 2 release `v0.2.0`, pinned by digest.
  Set `image.repository` to your copy if the nodes cannot reach GHCR.
- User/group `65532:65532`, non-root, read-only root filesystem, dropped
  capabilities, RuntimeDefault seccomp, no privilege escalation (satisfies
  `restricted` PSA).
- Ports `8080` (public HTTP `/healthz`, `/readyz`, OAuth/MCP) and `9090`
  (metrics only).
- Tolerates Karpenter workload taint `dedicated=workloads:NoSchedule`; runs two
  replicas with PDB/HPA and soft anti-affinity for a single-node lab bootstrap.
- Upstream MCP defaults to the in-cluster `mcp-upstream` stub
  (`http://mcp-upstream.apps.svc.cluster.local:8080/mcp`) so the NAT-less VPC
  needs no external egress. See the chart README to switch to a real in-cluster
  upstream Service.

See [`apps/gateway/README.md`](gateway/README.md) for the point-of-entry notes.
