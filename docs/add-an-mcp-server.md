# Add an MCP server

One file in [`mcp-servers/`](../mcp-servers) is enough. From it, Argo CD makes a namespace with your server, a gateway in front of it, and network rules that leave no way around the gateway. You need no rights in the cluster, only a pull request.

## For the team with the server

1. **Copy a file.** Its name becomes the namespace: `mcp-servers/tickets.yaml` runs in `mcp-tickets`.

   ```bash
   cp mcp-servers/terraform.yaml mcp-servers/tickets.yaml
   ```

2. **Describe your server** under `server`. It has to speak MCP over HTTP, and run without root and with a read-only disk (`/tmp` is writable).

   | Setting | What it is |
   | --- | --- |
   | `image` | With its digest: `name:tag@sha256:...` |
   | `port`, `path` | Where it listens. Default: 8080 and `/mcp` |
   | `env` | Settings that are not secret |
   | `secrets` | Names of variables, for example `[API_TOKEN]`. The value is in AWS Secrets Manager under `eks-gitops-dev/mcp-servers/tickets/API_TOKEN`. |
   | `mayReach` | Host names that it may connect to, on port 443. It cannot even look up others. |
   | `resources`, `user` | If the defaults do not fit |

3. **Say who may use which tool** under `policy`: the agents, their roles, and a rule for each tool. A tool that is not in there is refused. [All rules](https://github.com/kpdagrt22/mcp-oauth21-security-gateway/blob/main/docs/reference.md).
4. **Fetch the descriptions of the tools and the instructions of the server,** and read them. A model follows what is in there. You need Docker and Python with PyYAML:

   ```bash
   make mcp-tools SERVER=tickets
   git diff mcp-servers/tickets.yaml
   ```

5. **Open a pull request.** CI checks the file, and that the tools are the ones of the image. After the merge, the gateway runs in `mcp-tickets`.

For a new version, change `image` and do steps 4 and 5 again. If a tool changed and nobody approved it, agents cannot use it. If the instructions changed, agents get none.

## For the platform team

Look at these in the pull request:

- **The image.** Do you trust who makes it? Then add its registry to [the image policy](../platform/workload-policies/values.yaml). Before that, its pods do not start.
- **`mayReach`.** Data can leave through each of these hosts.
- **`policy`.** Does each agent only get what it needs?
- **The approver.** Somebody has to approve each client before it gets a token. Add the agent to `mcp_server_approver_agents` in [Terraform](../terraform/variables.tf).

Then [register the client](https://github.com/kpdagrt22/mcp-oauth21-security-gateway/blob/main/docs/connect-a-client.md#clients-without-such-a-document) of the agent, for the address of this server. Without a change it is `https://tickets.mcp.example.invalid/mcp`, which you can only use with a port-forward. For a real one, change the domain in [`57-mcp-servers.yaml`](../clusters/dev/applications/57-mcp-servers.yaml) and add an ingress there.

## Good to know

- **All gateways share one database and its keys.** A token for one does not work at another, but who breaks into one gateway can read the audit trail of all.
- **Deleting the file removes the server.** The empty namespace stays, and so does the audit trail.
- **A server that needs more,** such as a volume, a database or another port, does not fit into this file. [Install it yourself](../apps/README.md#use-your-own-mcp-server).
