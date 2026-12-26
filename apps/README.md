# Applications

Everything here runs in the namespace `apps`.

| Folder | What it is |
| --- | --- |
| [`gateway/`](gateway/) | Settings and policy of the [MCP gateway](https://github.com/kpdagrt22/mcp-oauth21-security-gateway). Argo CD installs its [published chart](https://github.com/kpdagrt22/mcp-oauth21-security-gateway/tree/main/deploy/helm/mcp-oauth21-security-gateway); the version is in [`55-gateway.yaml`](../clusters/dev/applications/55-gateway.yaml). |
| [`mcp-upstream/`](mcp-upstream/) | A stand-in for an MCP server. It answers, but does nothing. |

## Use your own MCP server

1. Run it in the namespace `apps`, with a NetworkPolicy like [the one of the stand-in](mcp-upstream/networkpolicy.yaml). Otherwise agents can go around the gateway.
2. In [`gateway/values.yaml`](gateway/values.yaml), change `upstreamUrl` and the rule for the MCP server under `networkPolicy.egress`.
3. In [`gateway/policy.json`](gateway/policy.json), list its tools and who may use them. If the policy is invalid, the new pods do not start and the old ones keep running.
4. Remove `mcp-upstream/` and [`50-mcp-upstream.yaml`](../clusters/dev/applications/50-mcp-upstream.yaml).

## Update the gateway

Change `targetRevision` in [`55-gateway.yaml`](../clusters/dev/applications/55-gateway.yaml) and the version in [`validate-k8s.sh`](../scripts/validate-k8s.sh), after reading the [changelog](https://github.com/kpdagrt22/mcp-oauth21-security-gateway/blob/main/CHANGELOG.md). The chart names the image of its release by digest.

If the nodes cannot reach GHCR, [copy the image](../README.md#2-copy-the-images-to-a-registry-that-the-cluster-can-reach) first.

## Secrets

Nothing secret is in Git. Terraform stores these in AWS Secrets Manager, and External Secrets writes them to the Secret `gateway-runtime-secrets`:

| Name in the Secret | Name in Secrets Manager |
| --- | --- |
| `GATEWAY_DATABASE_URL` | `eks-gitops-dev/gateway/database-url` |
| `GATEWAY_JWT_PRIVATE_KEY` | `eks-gitops-dev/gateway/jwt-private-key` |
| `GATEWAY_TRACE_KEK` | `eks-gitops-dev/gateway/trace-kek` |
| `GATEWAY_APPROVERS` (password hashes) | `eks-gitops-dev/gateway/approvers` |

After a change, restart the gateway: `kubectl -n apps rollout restart deployment/mcp-oauth21-security-gateway`.
