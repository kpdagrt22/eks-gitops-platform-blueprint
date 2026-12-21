# Applications (`apps/`)

This directory is the Argo CD application layer. Mega-PR #2 creates the namespace,
the ESO `ExternalSecret` contract, and the app-scoped NetworkPolicies. Mega-PR #3
adds the Project 2 `mcp-oauth21-security-gateway` Helm chart/deployment here (or
as a pinned chart Application) using the pre-created runtime Secret.

Runtime secret contract (created by External Secrets Operator, never committed):

- Kubernetes Secret `apps/gateway-runtime-secrets` with keys:
  - `GATEWAY_DATABASE_URL`
  - `GATEWAY_JWT_PRIVATE_KEY`
  - `GATEWAY_TRACE_KEK`

Workload requirements for PR #3:

- Container user `65532:65532`, read-only root filesystem, no shell, non-root
  and restricted Pod Security context; ports `8080` (public HTTP) and `9090`
  (internal Prometheus metrics only).
- Labels `app.kubernetes.io/name: mcp-oauth21-security-gateway` on gateway pods
  to match the NetworkPolicies and allow ALB ingress on 8080 and Prometheus
  scraping on 9090.
- Toleration for Karpenter's workload taint `dedicated=workloads:NoSchedule`,
  and no toleration for bootstrap system placement unless explicitly intended.
- ServiceMonitor and Grafana dashboard are added in PR #3 after
  `kube-prometheus-stack` installs the `monitoring.coreos.com` CRDs.
