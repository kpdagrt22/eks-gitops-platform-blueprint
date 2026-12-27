# Applications

Everything here runs in the namespace `apps`.

| Folder | What it is |
| --- | --- |
| [`gateway/`](gateway/) | Settings, policy and approved tools of the [MCP gateway](https://github.com/kpdagrt22/mcp-oauth21-security-gateway). Argo CD installs its [published chart](https://github.com/kpdagrt22/mcp-oauth21-security-gateway/tree/main/deploy/helm/mcp-oauth21-security-gateway); the version is in [`55-gateway.yaml`](../clusters/dev/applications/55-gateway.yaml). |
| [`mcp-upstream/`](mcp-upstream/) | A stand-in for the MCP server of a support system, with two tickets. One of them tries to trick the agent, see [the attack](../docs/attack.md). |

## Use your own MCP server

Most servers only need [one file](../docs/add-an-mcp-server.md), and get a namespace and a gateway of their own. Do the following if yours needs more than that file offers, or if you want to replace the stand-in:

1. Run it in the namespace `apps`, with a NetworkPolicy like [the one of the stand-in](mcp-upstream/networkpolicy.yaml). Otherwise agents can go around the gateway. If the server needs other systems, allow them there, and [their names](../platform/network-policies/apps/10-allow-dns.yaml).
2. In [`gateway/values.yaml`](gateway/values.yaml), change `upstreamUrl` and the rule for the MCP server under `networkPolicy.egress`.
3. In [`gateway/policy.json`](gateway/policy.json), list its tools and who may use them. If the policy is invalid, the new pods do not start and the old ones keep running.
4. In [`platform/workload-policies/values.yaml`](../platform/workload-policies/values.yaml), allow the registry of its image. Otherwise its pods do not start.
5. Write its tools into [`gateway/tools.json`](gateway/tools.json), read them, and commit the file. From then on, agents cannot use a tool that changed, and get no instructions that nobody approved:

   ```bash
   kubectl -n apps port-forward service/my-mcp-server 8080:8080 &
   docker run --rm --network host --user "$(id -u)" --volume "$PWD/apps/gateway:/files" \
     ghcr.io/kpdagrt22/mcp-oauth21-security-gateway:0.5.0 \
     tools -url http://127.0.0.1:8080/mcp -policy /files/policy.json -file /files/tools.json -write
   ```

6. Remove `mcp-upstream/` and [`50-mcp-upstream.yaml`](../clusters/dev/applications/50-mcp-upstream.yaml).

## Update the gateway

Change `targetRevision` in [`55-gateway.yaml`](../clusters/dev/applications/55-gateway.yaml) and [`57-mcp-servers.yaml`](../clusters/dev/applications/57-mcp-servers.yaml), and the version in [`validate-k8s.sh`](../scripts/validate-k8s.sh), after reading the [changelog](https://github.com/kpdagrt22/mcp-oauth21-security-gateway/blob/main/CHANGELOG.md). The chart names the image of its release by digest.

If the nodes cannot reach GHCR, [copy the image](../docs/aws.md#2-copy-the-images-to-a-registry-that-the-cluster-can-reach) first.

## Secrets

Nothing secret is in Git. Terraform stores these in AWS Secrets Manager, and External Secrets writes them to the Secret `gateway-runtime-secrets`:

| Name in the Secret | Name in Secrets Manager |
| --- | --- |
| `GATEWAY_DATABASE_URL` | `eks-gitops-dev/gateway/database-url` |
| `GATEWAY_JWT_PRIVATE_KEY` | `eks-gitops-dev/gateway/jwt-private-key` |
| `GATEWAY_TRACE_KEK` | `eks-gitops-dev/gateway/trace-kek` |
| `GATEWAY_APPROVERS` (password hashes) | `eks-gitops-dev/gateway/approvers` |

The gateways of [`mcp-servers/`](../mcp-servers) use the same ones, except for the approvers: theirs are in `eks-gitops-dev/mcp-servers/approvers`, and each gateway only gets those of its own agents.

After a change, restart the gateway: `kubectl -n apps rollout restart deployment/mcp-oauth21-security-gateway`.
