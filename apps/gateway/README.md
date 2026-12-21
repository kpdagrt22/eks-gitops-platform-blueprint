# Project 2 Gateway App Scaffold

This directory is reserved for the `mcp-oauth21-security-gateway` Helm chart and
workload manifests in Mega-PR #3. The chart consumes the ESO-managed Secret
`gateway-runtime-secrets` created by `external-secret.yaml`.

## Contract

| Item | Value |
| --- | --- |
| Image | `mcp-oauth21-security-gateway` image built by Project 2 / pushed to ECR |
| Container user | `65532:65532` |
| Ports | `8080` public HTTP, `9090` metrics-only listener |
| Probes | `GET /healthz`, `GET /readyz` on `8080` |
| Metrics | `GET /metrics` on `9090`; public `/metrics` must remain `404` |
| Secret keys | `GATEWAY_DATABASE_URL`, `GATEWAY_JWT_PRIVATE_KEY`, `GATEWAY_TRACE_KEK` |
| Pod labels | `app.kubernetes.io/name: mcp-oauth21-security-gateway` |
| Tolerations | `dedicated=workloads:NoSchedule` for Karpenter workload NodePools |

No plaintext Kubernetes `Secret` manifest, token, database password, signing key,
or KEK is committed in Git. External Secrets Operator syncs the three values from
AWS Secrets Manager through the `aws-secretsmanager` `ClusterSecretStore`.
