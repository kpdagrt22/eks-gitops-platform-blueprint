# Project 2 Gateway App (`apps/gateway`)

The `apps/gateway/` directory is a documentation pointer only. The actual
`mcp-oauth21-security-gateway` workload is delivered by the Helm chart in
[`charts/mcp-oauth21-security-gateway/`](../../charts/mcp-oauth21-security-gateway/README.md)
through Argo CD Application
[`clusters/dev/applications/55-gateway.yaml`](../../clusters/dev/applications/55-gateway.yaml).

## Contract

| Item | Value |
| --- | --- |
| Chart | `charts/mcp-oauth21-security-gateway` (`0.1.0`, app `1.0.0`) |
| Namespace | `apps` (Pod Security `restricted`) |
| Image | Operator-built Project 2 distroless image; override `image.repository`, `image.tag`, and preferably `image.digest` (no registry image is published by Project 2 CI) |
| Container user | `65532:65532` (non-root) |
| Ports | `8080` public HTTP, `9090` metrics-only listener |
| Probes | `GET /healthz` liveness/startup, `GET /readyz` readiness on `8080` |
| Metrics | `GET /metrics` on `9090`; public `/metrics` remains `404` |
| Secret keys | `GATEWAY_DATABASE_URL`, `GATEWAY_JWT_PRIVATE_KEY`, `GATEWAY_TRACE_KEK` via ESO `ExternalSecret` `gateway-runtime-secrets` |
| Policy | ConfigMap mounted read-only at `/app/configs/policy.json` (default copied from Project 2 `configs/policy.example.json`) |
| Upstream | `GATEWAY_UPSTREAM_MCP_URL=http://mcp-upstream.apps.svc.cluster.local:8080/mcp` with optional hardened in-chart `upstreamStub` enabled by default |
| Tolerations | `dedicated=workloads:NoSchedule` for Karpenter workload NodePools |
| Observability | `ServiceMonitor` scrapes `:9090/metrics`; dashboard and alerts in `platform/observability/config/` |
| NetworkPolicy | Rendered by the chart (default-deny + explicit ALB/observability/DNS/RDS/upstream allows) |

No plaintext Kubernetes `Secret` manifest, token, database password, signing key,
or KEK is committed in Git. External Secrets Operator syncs runtime values from
AWS Secrets Manager through the `aws-secretsmanager` `ClusterSecretStore`.

For operator procedures see [`README.md`](../../README.md) and the
[gateway chart README](../../charts/mcp-oauth21-security-gateway/README.md).
