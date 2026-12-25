# MCP OAuth 2.1 Security Gateway Helm Chart

Deploys the Project 2 `mcp-oauth21-security-gateway` workload into the `apps`
namespace from a hardened distroless image, with:

- Non-root `65532:65532`, read-only root filesystem, dropped capabilities,
  RuntimeDefault seccomp, explicit resources, `/healthz` + `/readyz` probes,
  topology spread, soft pod anti-affinity, and Karpenter workload toleration.
- ConfigMap policy mounted read-only at `/app/configs` with checksum rollout annotation.
- External Secrets Operator `ExternalSecret` for `GATEWAY_DATABASE_URL`,
  `GATEWAY_JWT_PRIVATE_KEY`, `GATEWAY_TRACE_KEK`, and `GATEWAY_APPROVERS`; no
  plaintext `Secret` manifest.
- Service ports `8080` and `9090`, ServiceMonitor scraping `:9090/metrics`,
  PDB, HPA, NetworkPolicy default-deny + explicit allows, and optional ALB Ingress.
- Optional hardened in-cluster JSON-RPC upstream stub (enabled by default for the
  NAT-less lab) so `GATEWAY_UPSTREAM_MCP_URL` never needs internet egress.

## Image

The default is the published image of the Project 2 release `v0.2.0`, pinned by
digest. If the nodes cannot reach GHCR, copy it and change the repository. The
digest stays the same:

```bash
docker buildx imagetools create --tag <registry>/mcp-oauth21-security-gateway:0.2.0 \
  ghcr.io/kpdagrt22/mcp-oauth21-security-gateway@sha256:86c62deb42aeba749971d50a928d3d18c17d9df8b4d2b6c27a4fcde1ac70d399
helm upgrade --install mcp-oauth21-security-gateway charts/mcp-oauth21-security-gateway \
  --namespace apps --set image.repository=<registry>/mcp-oauth21-security-gateway
```

## Approvers

A person has to sign in and approve each client before it gets a token. The
gateway reads the list from `GATEWAY_APPROVERS` and does not start in production
without it. The Terraform in this repository creates one approver; for others,
see the [gateway reference](https://github.com/kpdagrt22/mcp-oauth21-security-gateway/blob/main/docs/reference.md#approvers).
Every agent in the list must exist in the policy.

## Upstream MCP

- `upstreamStub.enabled=true` (default): chart deploys `mcp-upstream` Service on
  port 8080 and sets `config.upstreamMcpUrl` to
  `http://mcp-upstream.apps.svc.cluster.local:8080/mcp`; no NAT Gateway is used.
- For a real in-cluster MCP server, set `upstreamStub.enabled=false`, point
  `config.upstreamMcpUrl` at its in-cluster Service URL, and align
  `networkPolicy.upstreamNamespace`, `upstreamPodLabels`, and `upstreamPort`.

## Public ingress

`ingress.enabled=false` by default. Enable with an ALB-compatible namespace and
set `ingress.certificateArn` (ACM ARN), `ingress.host`, and optionally additional
ALB annotations. The ALB target type defaults to `ip`; the chart NetworkPolicy
allows VPC CIDR ingress on 8080. Set `config.oauthIssuer` and `config.audience`
to the public HTTPS URL before enabling ingress.

## Validation

The repository `scripts/validate-k8s.sh` runs `helm lint`, `helm template`, and
strict kubeconform; CI also runs Checkov against the rendered gateway manifests.
Two narrow inline Checkov skips are documented in the Deployment template:
`CKV_K8S_35` (Project 2 requires secret env vars; distroless has no file-loading
wrapper) and `CKV_K8S_43` (only if you empty `image.digest`).
